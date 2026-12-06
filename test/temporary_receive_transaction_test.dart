import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_receive_transaction.dart';

void main() {
  late Map<String, String> disk;
  late TemporaryReceiveTransaction tx;
  var fail = false;
  var uncertain = false;
  TemporaryReceiveTransaction open(String scope) => TemporaryReceiveTransaction(
    scope: scope, read: (k) async => disk[k], write: (k, v) async {
      if (fail) throw StateError('write failed');
      disk[k] = v;
      if (uncertain) throw StateError('lost write response');
    });
  setUp(() { disk = {}; fail = false; uncertain = false; tx = open('account/session/owner'); });
  test('revocation deletes state and blocks stale transaction writes', () async {
    await tx.receive('msg001', (s) async {s['ratchet'] = 'key'; return 'hello';});
    await tx.revoke((key) async {disk.remove(key);});
    expect(disk, isEmpty);
    await expectLater(tx.receive('msg002', (_) async => 'late'), throwsStateError);
    expect(disk, isEmpty);
  });
  test('commit retains receipt and staged state across reopen', () async {
    expect(await tx.receive('msg001', (s) async {s['ratchet'] = 'next'; return 'hello';}), 'hello');
    tx = open('account/session/owner');
    expect(await tx.receive('msg001', (_) async => throw StateError('duplicate decrypt')), 'hello');
    await tx.receive('msg002', (s) async {expect(s['ratchet'], 'next'); return 'second';});
  });
  test('processing failure leaves persistent state unchanged', () async {
    await expectLater(tx.receive('msg001', (s) async {s['ratchet'] = 'bad'; throw StateError('decrypt');}), throwsStateError);
    expect(disk, isEmpty);
  });
  test('failed write does not return receipt', () async {
    fail = true;
    await expectLater(tx.receive('msg001', (_) async => 'hello'), throwsStateError);
    expect(disk, isEmpty);
  });
  test('lost commit response can recover without decrypting twice', () async {
    uncertain = true;
    await expectLater(tx.receive('msg001', (_) async => 'hello'), throwsStateError);
    uncertain = false;
    expect(await open('account/session/owner').receive('msg001', (_) async => throw StateError('duplicate decrypt')), 'hello');
  });
  test('different scopes do not share receipts or state', () async {
    await tx.receive('msg001', (s) async {s['ratchet'] = 'a'; return 'one';});
    expect(await open('account/session/guest').receive('msg001', (s) async {expect(s, isEmpty); return 'two';}), 'two');
  });
  test('concurrent duplicates processed only once', () async {
    var calls = 0;
    Future<String> run(Map<String,String> s) async {calls++; return 'hello';}
    expect(await Future.wait([tx.receive('msg001', run), tx.receive('msg001', run)]), ['hello','hello']);
    expect(calls, 1);
  });
  test('corrupt record fails closed', () async {
    await tx.receive('msg001', (_) async => 'hello');
    disk[disk.keys.single] = '{}';
    await expectLater(tx.receive('msg002', (_) async => 'bad'), throwsFormatException);
  });
  test('retire frees capacity without replay or ratchet rollback', () async {
    for (var i = 0; i < 512; i++) {
      await tx.receive('msg${i.toString().padLeft(4, '0')}', (s) async {
        s['ratchet'] = '$i'; return 'hello';
      });
    }
    await expectLater(tx.receive('extra001', (_) async => 'extra'), throwsStateError);
    expect(await tx.retireConfirmed('msg0000', outgoing: false), isTrue);
    tx = open('account/session/owner');
    await expectLater(tx.receive('msg0000', (_) async => failTest('replay')), throwsStateError);
    expect(await tx.receive('extra001', (s) async {
      expect(s['ratchet'], '511'); return 'extra';
    }), 'extra');
    expect(await tx.retireConfirmed('msg0000', outgoing: false), isTrue);
  });
  test('outgoing recovery preserves order and excludes incoming and retired', () async {
    await tx.send('msg002', (_) async => 'second-id-first');
    await tx.receive('msg002', (_) async => 'incoming');
    await tx.send('msg001', (_) async => 'first-id-second');
    await tx.send('msg003', (_) async => 'confirmed');
    await tx.retireConfirmed('msg003', outgoing: true);
    final reopened = open('account/session/owner');
    final pending = await reopened.pendingOutgoingReceipts();
    expect(pending.keys.toList(), ['msg002', 'msg001']);
    expect(pending.values.toList(), ['second-id-first', 'first-id-second']);
    expect(await open('account/session/guest').pendingOutgoingReceipts(), isEmpty);
    expect(await reopened.pendingOutgoing('msg002'), 'second-id-first');
  });
  test('retirement separates directions and scopes', () async {
    await tx.receive('msg001', (_) async => 'incoming');
    await tx.send('msg001', (_) async => 'ciphertext');
    expect(await tx.retireConfirmed('msg001', outgoing: true), isTrue);
    expect(await tx.receive('msg001', (_) async => failTest('duplicate')), 'incoming');
    await expectLater(tx.send('msg001', (_) async => failTest('replay')), throwsStateError);
    expect(await open('account/session/guest').retireConfirmed('msg001', outgoing: true), isFalse);
  });
  test('retirement write failure retains receipt', () async {
    await tx.receive('msg001', (_) async => 'hello');
    fail = true;
    await expectLater(tx.retireConfirmed('msg001', outgoing: false), throwsStateError);
    fail = false;
    expect(await tx.receive('msg001', (_) async => failTest('duplicate')), 'hello');
  });
  test('lost retirement response is idempotent after reopen', () async {
    await tx.receive('msg001', (_) async => 'hello');
    uncertain = true;
    await expectLater(tx.retireConfirmed('msg001', outgoing: false), throwsStateError);
    uncertain = false;
    tx = open('account/session/owner');
    expect(await tx.retireConfirmed('msg001', outgoing: false), isTrue);
    await expectLater(tx.receive('msg001', (_) async => failTest('replay')), throwsStateError);
  });
  test('pending incoming survives reopen and excludes outgoing and retired', () async {
    await tx.receive('msg001', (_) async => 'one');
    await tx.receive('msg002', (_) async => 'two');
    await tx.send('msg003', (_) async => 'out');
    await tx.retireConfirmed('msg001', outgoing: false);
    expect(await open('account/session/owner').pendingIncoming(), {'msg002': 'two'});
    expect(await open('account/session/guest').pendingIncoming(), isEmpty);
  });
}
Never failTest(String message) => throw TestFailure(message);
