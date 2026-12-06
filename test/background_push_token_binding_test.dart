import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../lib/services/background_push_account_binding.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accountA = '12345678-1234-4234-8234-123456789abc';
  const accountB = '12345678-1234-4234-8234-123456789abd';

  const tokenA = 'test-fcm-token-a';
  const tokenB = 'test-fcm-token-b';

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<BackgroundPushAccountBinding> save({
    String account = accountA,
    String? token = tokenA,
  }) async {
    final binding = BackgroundPushAccountBinding.create(account, token: token);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    return binding;
  }

  Future<BackgroundPushAccountBinding?> restore({
    String account = accountA,
    String token = tokenA,
  }) => BackgroundPushAccountStore().restoreForAccount(
    accountId: account,
    token: token,
    isCurrent: () => true,
  );

  test('token fingerprint survives secure storage recreation', () async {
    final original = await save();
    final restored = await restore();

    expect(restored?.registrationId, original.registrationId);
    expect(restored?.matchesToken(tokenA), isTrue);
  });

  test('changed token cannot restore previous registration', () async {
    await save();

    expect(await restore(token: tokenB), isNull);
  });

  test('another account cannot restore same token registration', () async {
    await save();

    expect(await restore(account: accountB), isNull);
  });

  test(
    'legacy binding without fingerprint requires new registration',
    () async {
      await save(token: null);

      expect(await restore(), isNull);
    },
  );

  test('raw Firebase token is not written to secure binding', () async {
    await save();

    final raw = await const FlutterSecureStorage().read(
      key: BackgroundPushAccountStore.storageKey,
    );

    expect(raw, isNotNull);
    expect(raw, isNot(contains(tokenA)));

    final decoded = jsonDecode(raw!) as Map;

    expect(decoded['version'], 2);
    expect(
      decoded['tokenFingerprint'],
      BackgroundPushAccountBinding.fingerprint(tokenA),
    );
  });

  test('rotated registration rejects old notification identity', () async {
    final old = await save();

    expect(await restore(token: tokenB), isNull);

    final replacement = await save(token: tokenB);

    expect(replacement.registrationId, isNot(old.registrationId));

    expect(
      await BackgroundPushAccountStore().resolve(old.registrationId),
      isNull,
    );

    expect(
      (await restore(token: tokenB))?.registrationId,
      replacement.registrationId,
    );
  });

  test('logout clears token-bound registration', () async {
    await save();
    await BackgroundPushAccountStore().clear();

    expect(await restore(), isNull);
  });

  test('invalid fingerprint fails closed', () {
    final binding = BackgroundPushAccountBinding.create(
      accountA,
      token: tokenA,
    );

    final data = jsonDecode(binding.encode()) as Map;
    data['tokenFingerprint'] = 'invalid';

    expect(BackgroundPushAccountBinding.decode(jsonEncode(data)), isNull);
  });

  test('empty token is rejected', () {
    expect(
      () => BackgroundPushAccountBinding.create(accountA, token: ''),
      throwsArgumentError,
    );
  });

  test('different tokens produce different fingerprints', () {
    expect(
      BackgroundPushAccountBinding.fingerprint(tokenA),
      isNot(BackgroundPushAccountBinding.fingerprint(tokenB)),
    );
  });
}
