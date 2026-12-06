import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import '../lib/services/crypto/signal_secure_store.dart';
import '../lib/services/temporary_receive_transaction.dart';

void main() {
  final scope = 'temp-account:YQ==:temp:${'a' * 48}:owner';
  final prefix = 'spartan_signal_v2.${base64Url.encode(utf8.encode(scope))}.';
  test('staged registration writes only to transaction map', () async {
    final state = <String, String>{};
    final store = SignalSecureStore.stagedTemporary(scope, state);
    final id = await store.ensureRegistrationId();
    expect(id, greaterThan(0));
    expect(state['${prefix}identity.registration'], '$id');
    expect(await SignalSecureStore.stagedTemporary(scope, state).ensureRegistrationId(), id);
  });
  test('staged prekey deletion includes index', () async {
    final state = {'${prefix}prekey.1': 'AQ==', '${prefix}prekey_index.all': '[1,2]'};
    final store = SignalSecureStore.stagedTemporary(scope, state);
    expect(await store.containsPreKey(1), isTrue);
    await store.removePreKey(1);
    expect(await store.containsPreKey(1), isFalse);
    expect(await store.getAllPreKeyIds(), [2]);
  });
  test('foreign scope and ordinary identity rejected', () {
    expect(() => SignalSecureStore.stagedTemporary('ordinary', {}), throwsFormatException);
    expect(() => SignalSecureStore.stagedTemporary(scope, {'foreign': 'x'}), throwsFormatException);
  });
  test('transaction commits staged store and receipt together', () async {
    final disk = <String, String>{};
    final tx = TemporaryReceiveTransaction(scope: scope,
      read: (key) async => disk[key], write: (key, value) async { disk[key] = value; });
    final receipt = await tx.receive('message01', (state) async {
      final id = await SignalSecureStore.stagedTemporary(scope, state).ensureRegistrationId();
      return '$id';
    });
    expect(await tx.receive('message01', (_) async => throw StateError('duplicate')), receipt);
    final data = jsonDecode(disk.values.single) as Map;
    expect(data['state']['${prefix}identity.registration'], receipt);
  });
  test('aborted transaction never commits staged store', () async {
    final disk = <String, String>{};
    final tx = TemporaryReceiveTransaction(scope: scope,
      read: (key) async => disk[key], write: (key, value) async { disk[key] = value; });
    await expectLater(tx.receive('message02', (state) async {
      await SignalSecureStore.stagedTemporary(scope, state).ensureRegistrationId();
      throw StateError('aborted');
    }), throwsStateError);
    expect(disk, isEmpty);
  });
}
