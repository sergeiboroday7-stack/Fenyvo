import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../lib/services/temporary_recovery_store.dart';
import '../lib/services/temporary_receive_transaction.dart';
import '../lib/services/crypto/temporary_signal_e2ee_service.dart';
import '../lib/services/temporary_chat_hub.dart';

import 'dart:typed_data';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = FlutterSecureStorage();
  final id = List.filled(48, 'a').join();
  final other = List.filled(48, 'b').join();
  TemporaryRecoveryStore store() => TemporaryRecoveryStore(storage: storage);
  TemporaryRecoveryEntry entry(String session) => TemporaryRecoveryEntry(
    sessionId: session,
    role: 'owner',
    expiresAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    deliveryVersion: 1,
    deliveryProtocolVersion: 2,
    unlimited: true,
  );
  TemporaryReceiveTransaction tx(String account, String session) {
    final identity = TemporarySignalE2eeService.identityForSession(
      session,
      'owner',
    );
    final scope = TemporarySignalE2eeService.storageIdentityForLocalIdentity(
      account,
      identity,
    );
    return TemporaryReceiveTransaction(
      scope: scope,
      read: (k) => storage.read(key: k),
      write: (k, v) => storage.write(key: k, value: v),
    );
  }

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('revocation survives store recreation and blocks recovery', () async {
    await store().upsert('cleanup-a', entry(id));
    await store().rememberConfirmedRevocation('cleanup-a', id);
    expect(
      await store().pendingConfirmedRevocations('cleanup-a'),
      contains(id),
    );
    expect(await store().read('cleanup-a'), isEmpty);
    await expectLater(store().upsert('cleanup-a', entry(id)), throwsStateError);
  });

  test(
    'successful purge removes transaction but keeps pending acknowledgement',
    () async {
      const account = 'cleanup-b';
      await store().upsert(account, entry(id));
      await tx(account, id).updateState((state) async {
        state['test-secret'] = 'secret';
        return 'ok';
      });
      await store().rememberConfirmedRevocation(account, id);
      expect(await store().retryConfirmedRevocation(account, id), isTrue);
      expect(
        await tx(
          account,
          id,
        ).inspectState((state) async => state['test-secret']),
        isNull,
      );
      expect(await store().pendingConfirmedRevocations(account), contains(id));
      expect(await store().read(account), isEmpty);
    },
  );

  test('lost acknowledgement retries after metadata removal', () async {
    const account = 'cleanup-c';
    await store().upsert(account, entry(id));
    await store().rememberConfirmedRevocation(account, id);
    expect(await store().retryConfirmedRevocation(account, id), isTrue);
    expect(await store().retryConfirmedRevocation(account, id), isTrue);
    expect(await store().pendingConfirmedRevocations(account), contains(id));
    await store().confirmCleanupAcknowledged(account, id);
    expect(await store().pendingConfirmedRevocations(account), isEmpty);
    expect(await store().retryConfirmedRevocation(account, id), isFalse);
  });

  test('premature acknowledgement cannot remove pending cleanup', () async {
    const account = 'cleanup-d';
    await store().upsert(account, entry(id));
    await store().rememberConfirmedRevocation(account, id);
    await store().confirmCleanupAcknowledged(account, id);
    expect(await store().pendingConfirmedRevocations(account), contains(id));
  });

  test('cleanup preserves unrelated session and account', () async {
    const account = 'cleanup-e';
    const second = 'cleanup-f';
    await store().upsert(account, entry(id));
    await store().upsert(account, entry(other));
    await store().upsert(second, entry(id));
    await tx(account, other).updateState((state) async {
      state['keep'] = 'other session';
      return 'ok';
    });
    await tx(second, id).updateState((state) async {
      state['keep'] = 'other account';
      return 'ok';
    });
    await store().rememberConfirmedRevocation(account, id);
    expect(await store().retryConfirmedRevocation(account, id), isTrue);
    await store().confirmCleanupAcknowledged(account, id);
    expect((await store().read(account)).single.sessionId, other);
    expect((await store().read(second)).single.sessionId, id);
    expect(
      await tx(account, other).inspectState((state) async => state['keep']),
      'other session',
    );
    expect(
      await tx(second, id).inspectState((state) async => state['keep']),
      'other account',
    );
    expect(await store().pendingConfirmedRevocations(second), isEmpty);
  });

  test(
    'unknown session cannot be purged without confirmed revocation',
    () async {
      expect(await store().retryConfirmedRevocation('cleanup-g', id), isFalse);
    },
  );

  test('ended unlimited record clears profile avatar and messages', () {
    final record = TemporaryChatRecord(
      id,
      'owner',
      DateTime.now(),
      deliveryProtocolVersion: 2,
      unlimited: true,
    );
    final avatar = Uint8List.fromList([1, 2, 3, 4]);
    record.peerAvatarBytes = avatar;
    record.peerUsername = 'temporary-user';
    record.serverConfirmedRegularPeer = 'temporary-peer';
    record.messages.add(
      const TemporaryChatLine(text: 'secret', outgoing: false),
    );
    record.seenMessageIds.add('message-id');
    record.clearSensitiveState();
    expect(record.activeAt(DateTime.now()), isFalse);
    expect(record.messages, isEmpty);
    expect(record.seenMessageIds, isEmpty);
    expect(record.peerUsername, isNull);
    expect(record.serverConfirmedRegularPeer, isNull);
    expect(record.peerAvatarBytes, isNull);
    expect(avatar, everyElement(0));
  });
}
