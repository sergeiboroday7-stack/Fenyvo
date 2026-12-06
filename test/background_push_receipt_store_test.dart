import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../lib/services/background_push_account_binding.dart';
import '../lib/services/background_push_receipt_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accountA = '12345678-1234-4234-8234-123456789abc';
  const accountB = '12345678-1234-4234-8234-123456789abd';

  final now = DateTime.utc(2026, 12, 5);

  late BackgroundPushAccountBinding binding;

  Future<BackgroundPushAccountBinding> bind(String account) async {
    final value = BackgroundPushAccountBinding.create(
      account,
      token: 'test-token',
    );

    await BackgroundPushAccountStore().bind(value, isCurrent: () => true);

    return value;
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    binding = await bind(accountA);
  });

  Future<bool> claim({
    String event = 'event-a',
    String type = 'enigma_message',
    String? registration,
    DateTime? time,
  }) => BackgroundPushReceiptStore().claim(
    registrationId: registration ?? binding.registrationId,
    eventId: event,
    type: type,
    now: time ?? now,
  );

  test('first notification is accepted', () async {
    expect(await claim(), isTrue);
  });

  test('receipt survives store recreation', () async {
    expect(await claim(), isTrue);
    expect(await claim(), isFalse);
  });

  test('different messages remain independent', () async {
    expect(await claim(event: 'one'), isTrue);
    expect(await claim(event: 'two'), isTrue);
  });

  test('different event types remain independent', () async {
    expect(await claim(type: 'message'), isTrue);
    expect(await claim(type: 'reaction'), isTrue);
  });

  test('parallel claims accept only one event', () async {
    final results = await Future.wait(List.generate(20, (_) => claim()));

    expect(results.where((value) => value).length, 1);
  });

  test('expired receipt permits new claim', () async {
    expect(await claim(), isTrue);

    expect(await claim(time: now.add(const Duration(minutes: 9))), isFalse);

    expect(await claim(time: now.add(const Duration(minutes: 10))), isTrue);
  });

  test('unknown registration is rejected', () async {
    final unknown = BackgroundPushAccountBinding.create(accountA);

    expect(await claim(registration: unknown.registrationId), isFalse);
  });

  test('logout rejects notification claims', () async {
    await BackgroundPushAccountStore().clear();

    expect(await claim(), isFalse);
  });

  test('new account rejects old registration', () async {
    final old = binding.registrationId;

    binding = await bind(accountB);

    expect(await claim(registration: old), isFalse);
    expect(await claim(), isTrue);
  });

  test('receipt storage contains no raw identifiers', () async {
    expect(await claim(event: 'private-event-secret'), isTrue);

    final raw = await const FlutterSecureStorage().read(
      key: BackgroundPushReceiptStore.storageKey,
    );

    expect(raw, isNotNull);
    expect(raw, isNot(contains(accountA)));
    expect(raw, isNot(contains(binding.registrationId)));
    expect(raw, isNot(contains('private-event-secret')));
    expect(raw, isNot(contains('enigma_message')));

    expect((jsonDecode(raw!) as Map).length, 1);
  });

  test('calls and updates cannot create receipts', () async {
    for (final type in [
      'call_invite',
      'call_cancel',
      'group_call_started',
      'app_update',
    ]) {
      expect(await claim(type: type), isFalse);
    }

    expect(
      await const FlutterSecureStorage().read(
        key: BackgroundPushReceiptStore.storageKey,
      ),
      isNull,
    );
  });

  test('missing event identity is rejected', () async {
    expect(await claim(event: ''), isFalse);
  });

  test('expired receipts can be pruned', () async {
    expect(await claim(), isTrue);

    await BackgroundPushReceiptStore().prune(
      now.add(const Duration(minutes: 10)),
    );

    final raw = await const FlutterSecureStorage().read(
      key: BackgroundPushReceiptStore.storageKey,
    );

    expect(jsonDecode(raw!), isEmpty);
  });

  test('clear removes persistent receipts', () async {
    expect(await claim(), isTrue);

    await BackgroundPushReceiptStore().clear();

    expect(
      await const FlutterSecureStorage().read(
        key: BackgroundPushReceiptStore.storageKey,
      ),
      isNull,
    );

    expect(await claim(), isTrue);
  });

  test('corrupt receipt storage fails closed', () async {
    await const FlutterSecureStorage().write(
      key: BackgroundPushReceiptStore.storageKey,
      value: 'invalid-json',
    );

    await expectLater(claim(), throwsA(isA<FormatException>()));
  });

  test('storage capacity preserves existing receipts', () async {
    final records = <String, int>{};

    for (var i = 0; i < BackgroundPushReceiptStore.capacity; i++) {
      records[i.toRadixString(16).padLeft(64, '0')] = now
          .add(const Duration(minutes: 10))
          .millisecondsSinceEpoch;
    }

    final encoded = jsonEncode(records);

    await const FlutterSecureStorage().write(
      key: BackgroundPushReceiptStore.storageKey,
      value: encoded,
    );

    expect(await claim(), isFalse);

    expect(
      await const FlutterSecureStorage().read(
        key: BackgroundPushReceiptStore.storageKey,
      ),
      encoded,
    );
  });
}
