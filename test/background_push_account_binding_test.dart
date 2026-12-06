import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../lib/services/background_push_account_binding.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accountA = '12345678-1234-4234-8234-123456789abc';
  const accountB = '12345678-1234-4234-8234-123456789abd';

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('registration identity is random and valid', () {
    final first = BackgroundPushAccountBinding.create(accountA);
    final second = BackgroundPushAccountBinding.create(accountA);

    expect(first.registrationId.length, 64);
    expect(first.registrationId, isNot(second.registrationId));

    expect(
      BackgroundPushAccountBinding.validRegistration(first.registrationId),
      isTrue,
    );
  });

  test('invalid account identity rejected', () {
    expect(
      () => BackgroundPushAccountBinding.create('invalid'),
      throwsArgumentError,
    );
  });

  test('binding codec preserves account and registration', () {
    final original = BackgroundPushAccountBinding.create(accountA);

    final parsed = BackgroundPushAccountBinding.decode(original.encode());

    expect(parsed, isNotNull);
    expect(parsed!.accountId, accountA);
    expect(parsed.registrationId, original.registrationId);
  });

  test('malformed stored binding fails closed', () {
    for (final value in [
      '',
      '{}',
      'invalid json',
      '{"version":2}',
      '{"version":1,"accountId":"invalid","registrationId":"bad"}',
    ]) {
      expect(BackgroundPushAccountBinding.decode(value), isNull);
    }
  });

  test('valid binding survives store recreation', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    final restored = await BackgroundPushAccountStore().resolve(
      binding.registrationId,
    );

    expect(restored?.accountId, accountA);
  });

  test('unrelated registration is rejected', () async {
    final first = BackgroundPushAccountBinding.create(accountA);

    final second = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(first, isCurrent: () => true);

    expect(
      await BackgroundPushAccountStore().resolve(second.registrationId),
      isNull,
    );
  });

  test('logout removes local binding', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    await BackgroundPushAccountStore().clear();

    expect(
      await BackgroundPushAccountStore().resolve(binding.registrationId),
      isNull,
    );
  });

  test('account switch rejects previous registration', () async {
    final first = BackgroundPushAccountBinding.create(accountA);

    final second = BackgroundPushAccountBinding.create(accountB);

    await BackgroundPushAccountStore().bind(first, isCurrent: () => true);

    await BackgroundPushAccountStore().bind(second, isCurrent: () => true);

    expect(
      await BackgroundPushAccountStore().resolve(first.registrationId),
      isNull,
    );

    expect(
      (await BackgroundPushAccountStore().resolve(second.registrationId))
          ?.accountId,
      accountB,
    );
  });

  test('inactive account cannot establish binding', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await expectLater(
      BackgroundPushAccountStore().bind(binding, isCurrent: () => false),
      throwsStateError,
    );

    expect(
      await BackgroundPushAccountStore().resolve(binding.registrationId),
      isNull,
    );
  });

  test('concurrent logout follows pending registration', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await Future.wait([
      BackgroundPushAccountStore().bind(binding, isCurrent: () => true),
      BackgroundPushAccountStore().clear(),
    ]);

    expect(
      await BackgroundPushAccountStore().resolve(binding.registrationId),
      isNull,
    );
  });

  test('failed registration does not poison queue', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await expectLater(
      BackgroundPushAccountStore().bind(binding, isCurrent: () => false),
      throwsStateError,
    );

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    expect(
      (await BackgroundPushAccountStore().resolve(binding.registrationId))
          ?.accountId,
      accountA,
    );
  });

  test('account change during persistence clears stale binding', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    var checks = 0;

    await expectLater(
      BackgroundPushAccountStore().bind(
        binding,
        isCurrent: () => ++checks == 1,
      ),
      throwsStateError,
    );

    expect(
      await BackgroundPushAccountStore().resolve(binding.registrationId),
      isNull,
    );
  });

  test('same account restores original registration after restart', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    final restored = await BackgroundPushAccountStore().restoreForAccount(
      accountId: accountA,
      isCurrent: () => true,
    );

    expect(restored?.accountId, accountA);
    expect(restored?.registrationId, binding.registrationId);
  });

  test('another account cannot restore saved registration', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    expect(
      await BackgroundPushAccountStore().restoreForAccount(
        accountId: accountB,
        isCurrent: () => true,
      ),
      isNull,
    );
  });

  test('explicit logout prevents registration restoration', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    await BackgroundPushAccountStore().clear();

    expect(
      await BackgroundPushAccountStore().restoreForAccount(
        accountId: accountA,
        isCurrent: () => true,
      ),
      isNull,
    );
  });

  test('inactive account cannot restore registration', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    expect(
      await BackgroundPushAccountStore().restoreForAccount(
        accountId: accountA,
        isCurrent: () => false,
      ),
      isNull,
    );
  });

  test('account change during restoration rejects binding', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    var checks = 0;

    expect(
      await BackgroundPushAccountStore().restoreForAccount(
        accountId: accountA,
        isCurrent: () => ++checks <= 2,
      ),
      isNull,
    );
  });

  test('pending logout takes precedence over restoration', () async {
    final binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);

    final cleanup = BackgroundPushAccountStore().clear();

    final restored = await BackgroundPushAccountStore().restoreForAccount(
      accountId: accountA,
      isCurrent: () => true,
    );

    await cleanup;

    expect(restored, isNull);
  });

  test('corrupt persisted registration cannot be restored', () async {
    await const FlutterSecureStorage().write(
      key: BackgroundPushAccountStore.storageKey,
      value: '{"version":1,"accountId":"invalid"}',
    );

    expect(
      await BackgroundPushAccountStore().restoreForAccount(
        accountId: accountA,
        isCurrent: () => true,
      ),
      isNull,
    );
  });

  test('missing registration is never silently created', () async {
    expect(
      await BackgroundPushAccountStore().restoreForAccount(
        accountId: accountA,
        isCurrent: () => true,
      ),
      isNull,
    );

    expect(
      await const FlutterSecureStorage().read(
        key: BackgroundPushAccountStore.storageKey,
      ),
      isNull,
    );
  });
}
