import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/chat_mute_policy.dart';
import '../lib/services/chat_mute_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime.utc(2026, 12, 5, 12);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('successful mute publishes a change', () async {
    final revision = ChatMuteStore.changes.value;

    await ChatMuteStore().mute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'contact-a',
      duration: ChatMuteDuration.oneHour,
      now: now,
    );

    expect(ChatMuteStore.changes.value, revision + 1);
  });

  test('exact deadline is available after recreation', () async {
    await ChatMuteStore().mute(
      accountId: 'account-a',
      scope: ChatMuteScope.groupChat,
      chatId: 'group-a',
      duration: ChatMuteDuration.fifteenMinutes,
      now: now,
    );

    expect(
      await ChatMuteStore().mutedUntil(
        accountId: 'account-a',
        scope: ChatMuteScope.groupChat,
        chatId: 'group-a',
      ),
      now.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
    );
  });

  test('indefinite mute preserves the sentinel', () async {
    await ChatMuteStore().mute(
      accountId: 'account-a',
      scope: ChatMuteScope.enigma,
      chatId: 'session-a',
      duration: ChatMuteDuration.forever,
      now: now,
    );

    expect(
      await ChatMuteStore().mutedUntil(
        accountId: 'account-a',
        scope: ChatMuteScope.enigma,
        chatId: 'session-a',
      ),
      ChatMutePolicy.forever,
    );
  });

  test('unmute publishes change and removes deadline', () async {
    final store = ChatMuteStore();

    await store.mute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'contact-a',
      duration: ChatMuteDuration.oneHour,
      now: now,
    );

    final revision = ChatMuteStore.changes.value;

    await store.unmute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'contact-a',
    );

    expect(ChatMuteStore.changes.value, revision + 1);

    expect(
      await store.mutedUntil(
        accountId: 'account-a',
        scope: ChatMuteScope.privateChat,
        chatId: 'contact-a',
      ),
      isNull,
    );
  });

  test('global switch publishes change', () async {
    final revision = ChatMuteStore.changes.value;

    await ChatMuteStore().setGlobalSilent(
      accountId: 'account-a',
      enigma: true,
      silent: true,
    );

    expect(ChatMuteStore.changes.value, revision + 1);

    expect(
      await ChatMuteStore().globalSilent(accountId: 'account-a', enigma: true),
      isTrue,
    );
  });

  test('deadline does not cross account boundaries', () async {
    final store = ChatMuteStore();

    await store.mute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'contact-a',
      duration: ChatMuteDuration.forever,
      now: now,
    );

    expect(
      await store.mutedUntil(
        accountId: 'account-b',
        scope: ChatMuteScope.privateChat,
        chatId: 'contact-a',
      ),
      isNull,
    );
  });

  test('deadline does not cross chat scope boundaries', () async {
    final store = ChatMuteStore();

    await store.mute(
      accountId: 'account-a',
      scope: ChatMuteScope.enigma,
      chatId: 'same-id',
      duration: ChatMuteDuration.forever,
      now: now,
    );

    expect(
      await store.mutedUntil(
        accountId: 'account-a',
        scope: ChatMuteScope.privateChat,
        chatId: 'same-id',
      ),
      isNull,
    );
  });

  test('invalid account does not publish a change', () async {
    final revision = ChatMuteStore.changes.value;

    await expectLater(
      ChatMuteStore().mute(
        accountId: '',
        scope: ChatMuteScope.privateChat,
        chatId: 'contact-a',
        duration: ChatMuteDuration.oneHour,
        now: now,
      ),
      throwsArgumentError,
    );

    expect(ChatMuteStore.changes.value, revision);
  });

  test('ended ENIGMA cleanup publishes removal', () async {
    final store = ChatMuteStore();

    await store.mute(
      accountId: 'account-a',
      scope: ChatMuteScope.enigma,
      chatId: 'session-a',
      duration: ChatMuteDuration.forever,
      now: now,
    );

    final revision = ChatMuteStore.changes.value;

    await store.clearEndedEnigmaSession(
      accountId: 'account-a',
      sessionId: 'session-a',
    );

    expect(ChatMuteStore.changes.value, revision + 1);

    expect(
      await store.mutedUntil(
        accountId: 'account-a',
        scope: ChatMuteScope.enigma,
        chatId: 'session-a',
      ),
      isNull,
    );
  });
}
