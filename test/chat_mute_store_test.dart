import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fenyvo/services/chat_mute_policy.dart';
import 'package:fenyvo/services/chat_mute_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime.utc(2026, 12, 5, 12);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> mute({
    String account = 'account-a',
    String chat = 'chat-a',
    ChatMuteScope scope = ChatMuteScope.privateChat,
    ChatMuteDuration duration = ChatMuteDuration.forever,
  }) => ChatMuteStore().mute(
    accountId: account,
    scope: scope,
    chatId: chat,
    duration: duration,
    now: now,
  );

  Future<bool> allowed({
    String account = 'account-a',
    String chat = 'chat-a',
    ChatMuteScope scope = ChatMuteScope.privateChat,
    DateTime? time,
  }) => ChatMuteStore().allowsSound(
    accountId: account,
    scope: scope,
    chatId: chat,
    now: time ?? now,
  );

  test('sound allowed without preferences', () async {
    expect(await allowed(), isTrue);
  });

  test('mute survives store recreation', () async {
    await mute();
    expect(await allowed(), isFalse);
  });

  test('other contact remains audible', () async {
    await mute();
    expect(await allowed(chat: 'chat-b'), isTrue);
  });

  test('other account remains audible', () async {
    await mute();
    expect(await allowed(account: 'account-b'), isTrue);
  });

  test('private group and ENIGMA keys are independent', () async {
    await mute();

    expect(await allowed(scope: ChatMuteScope.groupChat), isTrue);

    expect(await allowed(scope: ChatMuteScope.enigma), isTrue);
  });

  test('timed mute expires exactly on schedule', () async {
    await mute(duration: ChatMuteDuration.fifteenMinutes);

    expect(await allowed(), isFalse);

    expect(await allowed(time: now.add(const Duration(minutes: 15))), isTrue);
  });

  test('manual unmute removes only selected preference', () async {
    await mute();
    await mute(chat: 'chat-b');

    await ChatMuteStore().unmute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'chat-a',
    );

    expect(await allowed(), isTrue);
    expect(await allowed(chat: 'chat-b'), isFalse);
  });

  test('global ENIGMA silence leaves regular chats audible', () async {
    await ChatMuteStore().setGlobalSilent(
      accountId: 'account-a',
      enigma: true,
      silent: true,
    );

    expect(await allowed(), isTrue);

    expect(await allowed(scope: ChatMuteScope.enigma), isFalse);

    expect(
      await allowed(scope: ChatMuteScope.enigma, account: 'account-b'),
      isTrue,
    );
  });

  test('global regular silence covers personal and group chats', () async {
    await ChatMuteStore().setGlobalSilent(
      accountId: 'account-a',
      enigma: false,
      silent: true,
    );

    expect(await allowed(), isFalse);

    expect(await allowed(scope: ChatMuteScope.groupChat), isFalse);

    expect(await allowed(scope: ChatMuteScope.enigma), isTrue);
  });

  test('global unmute does not override individual mute', () async {
    await mute(scope: ChatMuteScope.enigma);

    final store = ChatMuteStore();

    await store.setGlobalSilent(
      accountId: 'account-a',
      enigma: true,
      silent: true,
    );

    await store.setGlobalSilent(
      accountId: 'account-a',
      enigma: true,
      silent: false,
    );

    expect(await allowed(scope: ChatMuteScope.enigma), isFalse);

    expect(await allowed(scope: ChatMuteScope.enigma, chat: 'chat-b'), isTrue);
  });

  test('ended ENIGMA cleanup preserves other chats', () async {
    await mute(scope: ChatMuteScope.enigma);
    await mute(scope: ChatMuteScope.enigma, chat: 'chat-b');
    await mute();

    await ChatMuteStore().clearEndedEnigmaSession(
      accountId: 'account-a',
      sessionId: 'chat-a',
    );

    expect(await allowed(scope: ChatMuteScope.enigma), isTrue);

    expect(await allowed(scope: ChatMuteScope.enigma, chat: 'chat-b'), isFalse);

    expect(await allowed(), isFalse);
  });

  test('empty identifiers are rejected', () async {
    await expectLater(mute(account: ''), throwsArgumentError);

    await expectLater(mute(chat: ' '), throwsArgumentError);
  });

  test('separators cannot cause key collision', () async {
    await mute(account: 'a.b', chat: 'c');

    expect(await allowed(account: 'a', chat: 'b.c'), isTrue);
  });

  test('system silence cannot be overridden', () async {
    expect(
      await ChatMuteStore().allowsSound(
        accountId: 'account-a',
        scope: ChatMuteScope.privateChat,
        chatId: 'chat-a',
        now: now,
        systemAllowsSound: false,
      ),
      isFalse,
    );
  });

  test('global preference can be read after recreation', () async {
    await ChatMuteStore().setGlobalSilent(
      accountId: 'account-a',
      enigma: true,
      silent: true,
    );

    expect(
      await ChatMuteStore().globalSilent(accountId: 'account-a', enigma: true),
      isTrue,
    );
  });
}
