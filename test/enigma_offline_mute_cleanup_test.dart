import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/chat_mute_policy.dart';
import '../lib/services/chat_mute_store.dart';
import '../lib/services/temporary_recovery_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const account = 'offline-mute-test';
  const secondAccount = 'offline-mute-other';

  final expiredId = List.filled(48, 'a').join();
  final activeId = List.filled(48, 'b').join();
  final unlimitedId = List.filled(48, 'c').join();

  late DateTime now;

  setUp(() {
    now = DateTime.now().toUtc();
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> mute(String owner, String id) => ChatMuteStore().mute(
    accountId: owner,
    scope: ChatMuteScope.enigma,
    chatId: id,
    duration: ChatMuteDuration.forever,
    now: now,
  );

  Future<int?> deadline(String owner, String id) => ChatMuteStore().mutedUntil(
    accountId: owner,
    scope: ChatMuteScope.enigma,
    chatId: id,
  );

  Map<String, dynamic> row(
    String id,
    DateTime expiry, {
    bool unlimited = false,
  }) => {
    'id': id,
    'role': 'owner',
    'exp': unlimited ? '' : expiry.toUtc().toIso8601String(),
    'deliveryVersion': 1,
    'deliveryProtocolVersion': 2,
    'unlimited': unlimited,
  };

  Future<void> persist(String owner, List<Map<String, dynamic>> rows) async {
    await const FlutterSecureStorage().write(
      key: TemporaryRecoveryStore.keyForAccount(owner),
      value: jsonEncode({'version': 1, 'entries': rows}),
    );
  }

  test('offline expired session removes stored mute', () async {
    await mute(account, expiredId);

    final expired = row(expiredId, now.subtract(const Duration(minutes: 10)));

    final encoded = jsonEncode({
      'version': 1,
      'entries': [expired],
    });

    expect(
      TemporaryRecoveryCodec.expiredQueued(
        encoded,
        now,
      ).map((entry) => entry.sessionId),
      contains(expiredId),
    );

    await persist(account, [expired]);

    expect(await deadline(account, expiredId), ChatMutePolicy.forever);

    await TemporaryRecoveryStore().read(account);

    expect(await deadline(account, expiredId), isNull);
  });

  test('active session retains individual mute', () async {
    await mute(account, activeId);

    await persist(account, [row(activeId, now.add(const Duration(hours: 1)))]);

    final restored = await TemporaryRecoveryStore().read(account);

    expect(restored.map((entry) => entry.sessionId), contains(activeId));

    expect(await deadline(account, activeId), ChatMutePolicy.forever);
  });

  test('unlimited session retains individual mute', () async {
    await mute(account, unlimitedId);

    final unlimited = row(
      unlimitedId,
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      unlimited: true,
    );

    final parsed = TemporaryRecoveryEntry.fromJson(unlimited, now);

    expect(parsed, isNotNull);
    expect(parsed!.unlimited, isTrue);
    expect(parsed.validAt(now), isTrue);
    expect(parsed.toJson()['exp'], '');

    final encoded = jsonEncode({
      'version': 1,
      'entries': [unlimited],
    });

    expect(TemporaryRecoveryCodec.expiredQueued(encoded, now), isEmpty);

    await persist(account, [unlimited]);

    final restored = await TemporaryRecoveryStore().read(account);

    expect(
      restored.any(
        (entry) => entry.sessionId == unlimitedId && entry.unlimited,
      ),
      isTrue,
    );

    expect(await deadline(account, unlimitedId), ChatMutePolicy.forever);
  });

  test('offline cleanup preserves unrelated mute settings', () async {
    await mute(account, expiredId);
    await mute(account, activeId);
    await mute(secondAccount, expiredId);

    await ChatMuteStore().setGlobalSilent(
      accountId: account,
      enigma: true,
      silent: true,
    );

    await persist(account, [
      row(expiredId, now.subtract(const Duration(minutes: 10))),
      row(activeId, now.add(const Duration(hours: 1))),
    ]);

    await TemporaryRecoveryStore().read(account);

    expect(await deadline(account, expiredId), isNull);

    expect(await deadline(account, activeId), ChatMutePolicy.forever);

    expect(await deadline(secondAccount, expiredId), ChatMutePolicy.forever);

    expect(
      await ChatMuteStore().globalSilent(accountId: account, enigma: true),
      isTrue,
    );
  });
}
