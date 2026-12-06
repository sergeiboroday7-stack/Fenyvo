import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/chat_mute_policy.dart';
import '../lib/services/chat_mute_store.dart';
import '../lib/services/temporary_recovery_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final id = List.filled(48, 'a').join();
  final other = List.filled(48, 'b').join();
  final now = DateTime.now().toUtc();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> mute(String account, String session) => ChatMuteStore().mute(
    accountId: account,
    scope: ChatMuteScope.enigma,
    chatId: session,
    duration: ChatMuteDuration.forever,
    now: now,
  );

  Future<bool> muted(String account, String session) => ChatMuteStore().isMuted(
    accountId: account,
    scope: ChatMuteScope.enigma,
    chatId: session,
    now: now,
  );

  test('confirmed cleanup survives recovery store recreation', () async {
    const account = 'mute-cleanup-a';

    await mute(account, id);

    await TemporaryRecoveryStore().rememberConfirmedRevocation(account, id);

    expect(
      await TemporaryRecoveryStore().pendingConfirmedRevocations(account),
      contains(id),
    );

    expect(
      await TemporaryRecoveryStore().retryConfirmedRevocation(account, id),
      isTrue,
    );

    expect(await muted(account, id), isFalse);

    expect(
      await TemporaryRecoveryStore().retryConfirmedRevocation(account, id),
      isTrue,
    );

    expect(await muted(account, id), isFalse);

    await TemporaryRecoveryStore().confirmCleanupAcknowledged(account, id);

    expect(
      await TemporaryRecoveryStore().pendingConfirmedRevocations(account),
      isEmpty,
    );
  });

  test('durable cleanup preserves other sessions and accounts', () async {
    const account = 'mute-cleanup-b';
    const second = 'mute-cleanup-c';

    await mute(account, id);
    await mute(account, other);
    await mute(second, id);

    await ChatMuteStore().setGlobalSilent(
      accountId: account,
      enigma: true,
      silent: true,
    );

    await TemporaryRecoveryStore().rememberConfirmedRevocation(account, id);

    expect(
      await TemporaryRecoveryStore().retryConfirmedRevocation(account, id),
      isTrue,
    );

    expect(await muted(account, id), isFalse);
    expect(await muted(account, other), isTrue);
    expect(await muted(second, id), isTrue);

    expect(
      await ChatMuteStore().globalSilent(accountId: account, enigma: true),
      isTrue,
    );
  });

  test('unconfirmed session cannot lose its mute preference', () async {
    const account = 'mute-cleanup-d';

    await mute(account, id);

    expect(
      await TemporaryRecoveryStore().retryConfirmedRevocation(account, id),
      isFalse,
    );

    expect(await muted(account, id), isTrue);
  });
}
