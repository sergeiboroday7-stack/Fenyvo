import '../lib/services/enigma_hd_avatar_protocol.dart';
import '../lib/services/enigma_hd_avatar_receipt.dart';

import 'package:fenyvo/services/temporary_delivery_receiver.dart';
import 'package:fenyvo/services/temporary_chat_history_store.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal/libsignal.dart';
import 'package:fenyvo/services/crypto/signal_secure_store.dart';
import 'package:fenyvo/services/crypto/temporary_signal_e2ee_service.dart';
import 'package:fenyvo/services/temporary_receive_transaction.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
    await LibSignal.init();
  });

  test('real Signal staged receive commits ratchet and receipt', () async {
    final session = 'a' * 48;
    final owner = TemporarySignalE2eeService.identityForSession(
      session,
      'owner',
    );
    final guest = TemporarySignalE2eeService.identityForSession(
      session,
      'guest',
    );
    final scope = TemporarySignalE2eeService.storageIdentityForLocalIdentity(
      'bob',
      guest,
    );
    final state = <String, String>{};
    final alice = SignalSecureStore('alice-test');
    final bob = SignalSecureStore.stagedTemporary(scope, state);
    await alice.ensureIdentity();
    final bobIdentity = await bob.ensureIdentity();

    const preKeyId = 1;
    final preKeyPrivate = PrivateKey.generate();
    final preKey = PreKeyRecord(
      id: preKeyId,
      publicKey: preKeyPrivate.getPublicKey(),
      privateKey: preKeyPrivate,
    );
    await bob.storePreKey(preKeyId, preKey);

    const signedPreKeyId = 1;
    final signedPrivate = PrivateKey.generate();
    final signedPublic = signedPrivate.getPublicKey();
    final signedSignature = bobIdentity.sign(message: signedPublic.serialize());
    final signedPreKey = SignedPreKeyRecord(
      id: signedPreKeyId,
      timestamp: BigInt.from(DateTime.now().toUtc().millisecondsSinceEpoch),
      publicKey: signedPublic,
      privateKey: signedPrivate,
      signature: signedSignature,
    );
    await bob.storeSignedPreKey(signedPreKeyId, signedPreKey);

    const kyberPreKeyId = 1;
    final kyberPair = KyberKeyPair.generate();
    final kyberPublic = kyberPair.getPublicKey();
    final kyberSignature = bobIdentity.sign(message: kyberPublic.serialize());
    final kyberPreKey = KyberPreKeyRecord.create(
      id: kyberPreKeyId,
      timestamp: BigInt.from(DateTime.now().toUtc().millisecondsSinceEpoch),
      keyPair: kyberPair,
      signature: kyberSignature,
    );
    await bob.storeKyberPreKey(kyberPreKeyId, kyberPreKey);

    final aliceAddress = ProtocolAddress(name: owner, deviceId: 1);
    final bobAddress = ProtocolAddress(name: guest, deviceId: 1);
    final bundle = PreKeyBundle(
      registrationId: await bob.ensureRegistrationId(),
      deviceId: 1,
      preKeyId: preKeyId,
      preKeyPublic: Uint8List.fromList(preKey.publicKey()),
      signedPreKeyId: signedPreKeyId,
      signedPreKeyPublic: signedPreKey.publicKey(),
      signedPreKeySignature: signedPreKey.signature(),
      identityKey: bobIdentity.publicKey,
      kyberPreKeyId: kyberPreKeyId,
      kyberPreKeyPublic: kyberPublic.serialize(),
      kyberPreKeySignature: kyberSignature,
    );
    await SessionBuilder(
      localAddress: aliceAddress,
      sessionStore: alice,
      identityKeyStore: alice,
    ).processPreKeyBundle(bobAddress, bundle);

    final aliceCipher = SessionCipher(
      localAddress: aliceAddress,
      sessionStore: alice,
      identityKeyStore: alice,
      preKeyStore: alice,
      signedPreKeyStore: alice,
      kyberPreKeyStore: alice,
    );
    final disk = <String, String>{};
    final tx = TemporaryReceiveTransaction(
      scope: scope,
      read: (key) async => disk[key],
      write: (key, value) async {
        disk[key] = value;
      },
    );
    await tx.receive('bootstrap01', (staged) async {
      staged.addAll(state);
      return 'initialized';
    });
    const time = '2026-12-01T12:00:00Z';
    final payload = {
      'text': 'private',
      'sessionId': session,
      'messageId': 'message01',
      'time': time,
    };
    final encrypted = await aliceCipher.encrypt(
      bobAddress,
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
    );
    final envelope = <String, dynamic>{
      'sessionId': session,
      'role': 'guest',
      'messageId': 'message01',
      'time': time,
      'e2ee': true,
      'e2eeVersion': 2,
      'e2eeProtocol': 'signal',
      'cipherType': encrypted.type.value,
      'ciphertext': base64Encode(encrypted.ciphertext),
    };
    final receiver = TemporarySignalE2eeService(accountId: 'bob');
    Future<Map<String, dynamic>> receive() => receiver.receiveStaged(
      sessionId: session,
      role: 'guest',
      messageId: 'message01',
      envelope: envelope,
      transaction: tx,
    );
    final before = disk.values.single;
    final wrongTime = {...envelope, 'time': '2026-12-01T12:01:00Z'};
    await expectLater(
      receiver.receiveStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'message01',
        envelope: wrongTime,
        transaction: tx,
      ),
      throwsFormatException,
    );
    expect(disk.values.single, before);
    expect(await receive(), payload);
    final after = disk.values.single;
    expect(after, isNot(before));
    expect(await receive(), payload);
    expect(disk.values.single, after);
    await expectLater(
      receiver.receiveStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'message01',
        envelope: wrongTime,
        transaction: tx,
      ),
      throwsFormatException,
    );
    final wrongCipher = {...envelope, 'ciphertext': 'AAAA'};
    await expectLater(
      receiver.receiveStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'message01',
        envelope: wrongCipher,
        transaction: tx,
      ),
      throwsFormatException,
    );
    expect(disk.values.single, after);
    final record = jsonDecode(after) as Map;
    final restored = SignalSecureStore.stagedTemporary(
      scope,
      Map<String, String>.from(record['state'] as Map),
    );
    expect(await restored.containsSession(aliceAddress), isTrue);
    // Use the SAME message ID in both directions to check namespace isolation.
    Future<Map<String, dynamic>> reply({String text = 'reply'}) =>
        receiver.sendStaged(
          sessionId: session,
          role: 'guest',
          messageId: 'message01',
          time: time,
          text: text,
          transaction: tx,
        );
    final outgoing = await reply();
    final afterSend = disk.values.single;
    expect(afterSend, isNot(after));
    expect(await reply(), outgoing);
    expect(disk.values.single, afterSend);
    await expectLater(reply(text: 'changed'), throwsFormatException);
    expect(disk.values.single, afterSend);
    final replyBytes = await aliceCipher.decrypt(
      bobAddress,
      CiphertextMessage(
        type: CiphertextMessageType.fromValue(outgoing['cipherType'] as int),
        ciphertext: base64Decode(outgoing['ciphertext'] as String),
      ),
    );
    expect((jsonDecode(utf8.decode(replyBytes)) as Map)['text'], 'reply');
    final nextPayload = {...payload, 'messageId': 'message02', 'text': 'next'};
    final next = await aliceCipher.encrypt(
      bobAddress,
      Uint8List.fromList(utf8.encode(jsonEncode(nextPayload))),
    );
    expect(
      await receiver.receiveStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'message02',
        transaction: tx,
        envelope: {
          ...envelope,
          'messageId': 'message02',
          'cipherType': next.type.value,
          'ciphertext': base64Encode(next.ciphertext),
        },
      ),
      nextPayload,
    );
    expect(await receive(), payload);
    await expectLater(
      TemporarySignalE2eeService(accountId: 'other').receiveStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'message01',
        envelope: envelope,
        transaction: tx,
      ),
      throwsFormatException,
    );
  });
  test(
    'fresh staged identities bootstrap and exchange without legacy keys',
    () async {
      final session = 'b' * 48;
      final disk = <String, String>{};
      TemporaryReceiveTransaction tx(String account, String role) =>
          TemporaryReceiveTransaction(
            scope: TemporarySignalE2eeService.storageIdentityForLocalIdentity(
              account,
              TemporarySignalE2eeService.identityForSession(session, role),
            ),
            read: (key) async => disk[key],
            write: (key, value) async {
              disk[key] = value;
            },
          );
      final a = TemporarySignalE2eeService(accountId: 'new-alice');
      final b = TemporarySignalE2eeService(accountId: 'new-bob');
      final ta = tx('new-alice', 'owner');
      final tb = tx('new-bob', 'guest');
      expect(
        await a.hasExistingStagedRecoveryState(
          sessionId: session,
          role: 'owner',
          transaction: ta,
        ),
        isFalse,
      );
      expect(disk, isEmpty);
      await a.createStagedPublicBundle(
        sessionId: session,
        role: 'owner',
        transaction: ta,
      );
      final identityOnly = Map<String, String>.from(disk);
      expect(
        await a.hasExistingStagedRecoveryState(
          sessionId: session,
          role: 'owner',
          transaction: ta,
        ),
        isFalse,
      );
      expect(disk, identityOnly);
      final bundle = await b.createStagedPublicBundle(
        sessionId: session,
        role: 'guest',
        transaction: tb,
      );
      final wire = {
        ...bundle,
        'preKey': (bundle['preKeys'] as List).first,
        'kyberPreKey': (bundle['kyberPreKeys'] as List).first,
      };
      await a.processStagedRemoteBundle(
        sessionId: session,
        role: 'owner',
        data: wire,
        transaction: ta,
      );
      const time = '2026-12-01T12:00:00Z';
      final sent = await a.sendStaged(
        sessionId: session,
        role: 'owner',
        messageId: 'first001',
        time: time,
        text: 'hello',
        transaction: ta,
      );
      final received = await b.receiveStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'first001',
        envelope: {...sent, 'role': 'guest'},
        transaction: tb,
      );
      expect(received['text'], 'hello');
      final reply = await b.sendStaged(
        sessionId: session,
        role: 'guest',
        messageId: 'reply001',
        time: time,
        text: 'world',
        transaction: tb,
      );
      expect(
        (await a.receiveStaged(
          sessionId: session,
          role: 'owner',
          messageId: 'reply001',
          envelope: {...reply, 'role': 'owner'},
          transaction: ta,
        ))['text'],
        'world',
      );
      await expectLater(
        a.createStagedPublicBundle(
          sessionId: session,
          role: 'owner',
          transaction: tb,
        ),
        throwsFormatException,
      );
      final before = Map<String, String>.from(disk);
      await a.processStagedRemoteBundle(
        sessionId: session,
        role: 'owner',
        data: wire,
        transaction: ta,
      );
      expect(disk, before);
      expect(
        await a.hasExistingStagedRecoveryState(
          sessionId: session,
          role: 'owner',
          transaction: ta,
        ),
        isTrue,
      );
      expect(
        await b.hasExistingStagedRecoveryState(
          sessionId: session,
          role: 'guest',
          transaction: tb,
        ),
        isTrue,
      );
      expect(
        await a.hasExistingStagedRecoveryState(
          sessionId: session,
          role: 'owner',
          transaction: tb,
        ),
        isFalse,
      );
      expect(disk, before);
    },
  );

  test(
    'staged receiver persists real Signal history and resumes lost ACK',
    () async {
      final session = 'c' * 48;
      final disk = <String, String>{};
      TemporaryReceiveTransaction tx(String account, String role) =>
          TemporaryReceiveTransaction(
            scope: TemporarySignalE2eeService.storageIdentityForLocalIdentity(
              account,
              TemporarySignalE2eeService.identityForSession(session, role),
            ),
            read: (key) async => disk[key],
            write: (key, value) async {
              disk[key] = value;
            },
          );
      final a = TemporarySignalE2eeService(accountId: 'adapter-alice');
      final b = TemporarySignalE2eeService(accountId: 'adapter-bob');
      final ta = tx('adapter-alice', 'owner');
      final tb = tx('adapter-bob', 'guest');
      await a.createStagedPublicBundle(
        sessionId: session,
        role: 'owner',
        transaction: ta,
      );
      final bundle = await b.createStagedPublicBundle(
        sessionId: session,
        role: 'guest',
        transaction: tb,
      );
      await a.processStagedRemoteBundle(
        sessionId: session,
        role: 'owner',
        transaction: ta,
        data: {
          ...bundle,
          'preKey': (bundle['preKeys'] as List).first,
          'kyberPreKey': (bundle['kyberPreKeys'] as List).first,
        },
      );
      final time = DateTime.now().toUtc().toIso8601String();
      final sent = await a.sendStaged(
        sessionId: session,
        role: 'owner',
        messageId: 'adapter001',
        time: time,
        text: 'hello adapter',
        transaction: ta,
      );
      final expiry = DateTime.now().toUtc().add(const Duration(hours: 1));
      final history = TemporaryChatHistoryStore();
      final events = <String>[];
      TemporaryDeliveryReceiver receiver() => TemporaryDeliveryReceiver.staged(
        accountId: 'adapter-bob',
        sessionId: session,
        role: 'guest',
        expiresAt: expiry,
        isCurrent: () => true,
        transaction: tx('adapter-bob', 'guest'),
        history: history,
        sendAck: (id) async {
          final rows = await history.readDelivery(
            accountId: 'adapter-bob',
            sessionId: session,
            role: 'guest',
            expiresAt: expiry,
          );
          expect(rows.single['text'], 'hello adapter');
          events.add(id);
        },
        pull: () async {
          events.add('pull');
        },
      );
      expect(
        await receiver().accept({
          ...sent,
          'role': 'guest',
          'deliveryVersion': 1,
        }),
        isTrue,
      );
      final reopened = receiver();
      await reopened.resume();
      expect(events, ['adapter001', 'adapter001']);
      expect(
        await reopened.acknowledge({
          'sessionId': session,
          'messageId': 'adapter001',
          'ok': true,
        }),
        isTrue,
      );
      expect(await tb.pendingIncoming(), isEmpty);
      expect(events, ['adapter001', 'adapter001', 'pull']);
    },
  );
  test('HD real Signal capability request response and restart', () async {
    final session = 'd' * 48;
    final disk = <String, String>{};
    TemporaryReceiveTransaction open(String account, String role) =>
        TemporaryReceiveTransaction(
          scope: TemporarySignalE2eeService.storageIdentityForLocalIdentity(
            account,
            TemporarySignalE2eeService.identityForSession(session, role),
          ),
          read: (k) async => disk[k],
          write: (k, v) async {
            disk[k] = v;
          },
        );
    final a = TemporarySignalE2eeService(accountId: 'v2-alice');
    final b = TemporarySignalE2eeService(accountId: 'v2-bob');
    var ta = open('v2-alice', 'owner');
    var tb = open('v2-bob', 'guest');
    await a.createStagedPublicBundle(
      sessionId: session,
      role: 'owner',
      transaction: ta,
    );
    final bundle = await b.createStagedPublicBundle(
      sessionId: session,
      role: 'guest',
      transaction: tb,
    );
    await a.processStagedRemoteBundle(
      sessionId: session,
      role: 'owner',
      transaction: ta,
      data: {
        ...bundle,
        'preKey': (bundle['preKeys'] as List).first,
        'kyberPreKey': (bundle['kyberPreKeys'] as List).first,
      },
    );
    Future<void> exchange(
      TemporarySignalE2eeService sender,
      TemporarySignalE2eeService receiver,
      TemporaryReceiveTransaction st,
      TemporaryReceiveTransaction rt,
      String sr,
      String rr,
      int seq,
    ) async {
      final id = 'message_' + seq.toString();
      final bytes = Uint8List(512 * 1024);
      bytes.setAll(0, [137, 80, 78, 71, 13, 10, 26, 10]);
      final header = ByteData.sublistView(bytes);
      header.setUint32(8, 13);
      header.setUint32(12, 0x49484452);
      header.setUint32(16, 2048);
      header.setUint32(20, 2048);
      bytes[bytes.length - 1] = seq;

      final text = seq == 1
          ? EnigmaHdAvatarProtocol.capability
          : seq == 2
          ? EnigmaHdAvatarProtocol.request('0123456789abcdef0123456789abcdef')!
          : seq == 3 || seq == 7
          ? EnigmaHdAvatarProtocol.response(
              '0123456789abcdef0123456789abcdef',
              bytes,
            )!
          : 'payload_' + seq.toString();
      final envelope = await sender.sendStaged(
        sessionId: session,
        role: sr,
        messageId: id,
        time: DateTime.now().toUtc().toIso8601String(),
        text: text,
        transaction: st,
        sequence: seq,
      );
      expect(
        (envelope['ciphertext'] as String).length,
        lessThanOrEqualTo(1024 * 1024),
      );

      final received = await receiver.receiveStaged(
        sessionId: session,
        role: rr,
        messageId: id,
        envelope: {...envelope, 'role': rr},
        transaction: rt,
        sequence: seq,
      );

      if (seq == 3 || seq == 7) {
        expect(
          EnigmaHdAvatarReceipt.matches(
            EnigmaHdAvatarReceipt.compact(text)!,
            received['text'] as String,
          ),
          isTrue,
        );

        final parsed = EnigmaHdAvatarProtocol.parseResponse(
          received['text'] as String,
        );

        expect(parsed?.bytes.length, 512 * 1024);
        expect(parsed?.bytes.last, seq);
      }
      expect(received['text'], text);
      expect(await st.retireDeliveryV2(sequence: seq, outgoing: true), isTrue);
      expect(await rt.retireDeliveryV2(sequence: seq, outgoing: false), isTrue);
    }

    for (var seq = 1; seq <= 10; seq++) {
      await exchange(a, b, ta, tb, 'owner', 'guest', seq);
      await exchange(b, a, tb, ta, 'guest', 'owner', seq);
      ta = open('v2-alice', 'owner');
      tb = open('v2-bob', 'guest');
    }
    for (final tr in [ta, tb]) {
      expect(await tr.deliveryWatermarkV2(outgoing: true), 10);
      expect(await tr.deliveryWatermarkV2(outgoing: false), 10);
      expect(await tr.pendingIncoming(), isEmpty);
      expect(await tr.pendingOutgoingReceipts(), isEmpty);
      expect(
        () => SignalSecureStore.stagedTemporary(tr.scope, {'foreign_key': '1'}),
        throwsFormatException,
      );
      expect(
        () => SignalSecureStore.stagedTemporary(tr.scope, {
          'enigma_v2_outgoing_watermark': 'bad',
        }),
        throwsFormatException,
      );
    }
    expect(
      await a.hasExistingStagedRecoveryState(
        sessionId: session,
        role: 'owner',
        transaction: ta,
      ),
      isTrue,
    );
    expect(
      await b.hasExistingStagedRecoveryState(
        sessionId: session,
        role: 'guest',
        transaction: tb,
      ),
      isTrue,
    );
  });
}
