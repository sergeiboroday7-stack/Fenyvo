import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/background_push_account_binding.dart';
import '../lib/services/background_push_resolver.dart';
import '../lib/services/chat_mute_policy.dart';
import '../lib/services/chat_mute_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accountA = '12345678-1234-4234-8234-123456789abc';

  const accountB = '12345678-1234-4234-8234-123456789abd';

  final now = DateTime.utc(2026, 12, 5, 12);

  late BackgroundPushAccountBinding binding;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});

    binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);
  });

  Future<BackgroundPushRoute> resolve(
    String type, {
    String? registration,
    String? sender = 'alice',
    String? groupId = 'group-a',
    bool local = true,
    bool system = true,
  }) => BackgroundPushResolver().resolve(
    {
      'type': type,
      if (local) 'localPushVersion': '1',
      'registrationId': registration ?? binding.registrationId,
      if (sender != null) 'sender': sender,
      if (groupId != null) 'groupId': groupId,
    },
    systemAllowsSound: system,
    now: now,
  );

  Future<void> mute(
    ChatMuteScope scope,
    String id, {
    String owner = accountA,
  }) => ChatMuteStore().mute(
    accountId: owner,
    scope: scope,
    chatId: id,
    duration: ChatMuteDuration.forever,
    now: now,
  );

  test('valid registration allows normal message sound', () async {
    expect(await resolve('message'), BackgroundPushRoute.audible);
  });

  test('legacy notification remains unchanged', () async {
    expect(await resolve('message', local: false), BackgroundPushRoute.legacy);
  });

  test('calls remain outside the new handler', () async {
    for (final type in ['call_invite', 'call_cancel', 'group_call_started']) {
      expect(await resolve(type), BackgroundPushRoute.legacy);
    }
  });

  test('unknown registration rejects notification', () async {
    final unknown = BackgroundPushAccountBinding.create(accountA);

    expect(
      await resolve('message', registration: unknown.registrationId),
      BackgroundPushRoute.reject,
    );
  });

  test('malformed registration rejects notification', () async {
    expect(
      await resolve('message', registration: 'invalid'),
      BackgroundPushRoute.reject,
    );
  });

  test('private mute applies to messages and reactions', () async {
    await mute(ChatMuteScope.privateChat, 'alice');

    expect(await resolve('message'), BackgroundPushRoute.silent);

    expect(await resolve('reaction'), BackgroundPushRoute.silent);

    expect(
      await resolve('message', sender: 'bob'),
      BackgroundPushRoute.audible,
    );
  });

  test('group mute is independent of personal chats', () async {
    await mute(ChatMuteScope.groupChat, 'group-a');

    expect(await resolve('group_message'), BackgroundPushRoute.silent);

    expect(await resolve('message'), BackgroundPushRoute.audible);
  });

  test('invalid ordinary target cannot authorize audio', () async {
    expect(await resolve('message', sender: null), BackgroundPushRoute.silent);

    expect(
      await resolve('group_message', groupId: ''),
      BackgroundPushRoute.silent,
    );
  });

  test('ENIGMA global mute covers all protected events', () async {
    await ChatMuteStore().setGlobalSilent(
      accountId: accountA,
      enigma: true,
      silent: true,
    );

    for (final type in [
      'enigma_message',
      'enigma_direct_invite',
      'enigma_join_approval',
      'enigma_join_ready',
    ]) {
      expect(await resolve(type), BackgroundPushRoute.silent);
    }

    expect(await resolve('message'), BackgroundPushRoute.audible);
  });

  test('anonymous wakeup does not guess session identity', () async {
    await mute(ChatMuteScope.enigma, 'session-a');

    expect(await resolve('enigma_message'), BackgroundPushRoute.silent);

    expect(await resolve('enigma_direct_invite'), BackgroundPushRoute.audible);
  });

  test('other account mute does not affect current owner', () async {
    await mute(ChatMuteScope.privateChat, 'alice', owner: accountB);

    expect(await resolve('message'), BackgroundPushRoute.audible);
  });

  test('logout rejects old notifications', () async {
    await BackgroundPushAccountStore().clear();

    expect(await resolve('enigma_message'), BackgroundPushRoute.reject);
  });

  test('account switch rejects old registration', () async {
    final second = BackgroundPushAccountBinding.create(accountB);

    await BackgroundPushAccountStore().bind(second, isCurrent: () => true);

    expect(await resolve('message'), BackgroundPushRoute.reject);

    expect(
      await resolve('message', registration: second.registrationId),
      BackgroundPushRoute.audible,
    );
  });

  test('system sound restriction wins', () async {
    expect(await resolve('message', system: false), BackgroundPushRoute.silent);
  });

  test('regular global mute preserves ENIGMA audio', () async {
    await ChatMuteStore().setGlobalSilent(
      accountId: accountA,
      enigma: false,
      silent: true,
    );

    expect(await resolve('message'), BackgroundPushRoute.silent);

    expect(await resolve('enigma_message'), BackgroundPushRoute.audible);
  });
}
