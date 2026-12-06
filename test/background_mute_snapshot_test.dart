import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/chat_mute_policy.dart';
import '../lib/services/chat_mute_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime.utc(2026, 12, 5, 12);
  const account = 'background-account';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> mute(
    String id, {
    String owner = account,
    ChatMuteScope scope = ChatMuteScope.enigma,
    ChatMuteDuration duration = ChatMuteDuration.forever,
  }) => ChatMuteStore().mute(
    accountId: owner,
    scope: scope,
    chatId: id,
    duration: duration,
    now: now,
  );

  test('default snapshot permits sound', () async {
    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
    );

    expect(state.regularMuted, isFalse);
    expect(state.enigmaMuted, isFalse);
    expect(state.individualMuted, isFalse);
    expect(state.anyEnigmaMute, isFalse);
  });

  test('global preferences remain independent', () async {
    await ChatMuteStore().setGlobalSilent(
      accountId: account,
      enigma: true,
      silent: true,
    );

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
    );

    expect(state.enigmaMuted, isTrue);
    expect(state.regularMuted, isFalse);
  });

  test('individual private chat mute is recognized', () async {
    await mute('alice', scope: ChatMuteScope.privateChat);

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
      scope: ChatMuteScope.privateChat,
      chatId: 'alice',
    );

    expect(state.individualMuted, isTrue);
    expect(state.anyEnigmaMute, isFalse);
  });

  test('unknown ENIGMA target detects existing mute', () async {
    await mute('session-a');

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
    );

    expect(state.anyEnigmaMute, isTrue);
    expect(state.individualMuted, isFalse);
  });

  test('expired timed mute does not silence background', () async {
    await mute('session-a', duration: ChatMuteDuration.fifteenMinutes);

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now.add(const Duration(minutes: 15)),
      scope: ChatMuteScope.enigma,
      chatId: 'session-a',
    );

    expect(state.anyEnigmaMute, isFalse);
    expect(state.individualMuted, isFalse);
  });

  test('other account preferences are never inherited', () async {
    await mute('session-a', owner: 'another-account');

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
      scope: ChatMuteScope.enigma,
      chatId: 'session-a',
    );

    expect(state.anyEnigmaMute, isFalse);
    expect(state.individualMuted, isFalse);
  });

  test('verified target does not inherit another session mute', () async {
    await mute('session-a');

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
      scope: ChatMuteScope.enigma,
      chatId: 'session-b',
    );

    expect(state.anyEnigmaMute, isTrue);
    expect(state.individualMuted, isFalse);
  });

  test('terminal cleanup is reflected in new snapshot', () async {
    await mute('session-a');

    await ChatMuteStore().clearEndedEnigmaSession(
      accountId: account,
      sessionId: 'session-a',
    );

    final state = await ChatMuteStore().backgroundSnapshot(
      accountId: account,
      now: now,
    );

    expect(state.anyEnigmaMute, isFalse);
  });

  test('incomplete target scope is rejected', () async {
    await expectLater(
      ChatMuteStore().backgroundSnapshot(
        accountId: account,
        now: now,
        scope: ChatMuteScope.enigma,
      ),
      throwsArgumentError,
    );
  });

  test('empty account scope is rejected', () async {
    await expectLater(
      ChatMuteStore().backgroundSnapshot(accountId: '', now: now),
      throwsArgumentError,
    );
  });
}
