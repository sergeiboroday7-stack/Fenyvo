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

  Future<void> mute(
    String id, {
    String account = 'account-a',
    bool Function()? current,
  }) => ChatMuteStore().mute(
    accountId: account,
    scope: ChatMuteScope.enigma,
    chatId: id,
    duration: ChatMuteDuration.forever,
    now: now,
    isCurrent: current,
  );

  Future<bool> muted(String id, {String account = 'account-a'}) =>
      ChatMuteStore().isMuted(
        accountId: account,
        scope: ChatMuteScope.enigma,
        chatId: id,
        now: now,
      );

  Future<void> clear(String id) => ChatMuteStore().clearEndedEnigmaSession(
    accountId: 'account-a',
    sessionId: id,
  );

  test('terminal cleanup follows an in-flight mute', () async {
    await Future.wait([mute('session-a'), clear('session-a')]);

    expect(await muted('session-a'), isFalse);
  });

  test('invalid queued session cannot recreate preference', () async {
    var active = true;

    final first = mute('session-a');
    final delayed = mute('session-a', current: () => active);

    active = false;

    final cleanup = clear('session-a');

    await Future.wait([first, delayed, cleanup]);

    expect(await muted('session-a'), isFalse);
  });

  test('late write after terminal cleanup is rejected', () async {
    await mute('session-a');
    await clear('session-a');

    await mute('session-a', current: () => false);

    expect(await muted('session-a'), isFalse);
  });

  test('parallel cleanup preserves other scopes and accounts', () async {
    await Future.wait([
      mute('session-a'),
      mute('session-b'),
      mute('session-a', account: 'account-b'),
      ChatMuteStore().setGlobalSilent(
        accountId: 'account-a',
        enigma: true,
        silent: true,
      ),
      clear('session-a'),
    ]);

    expect(await muted('session-a'), isFalse);
    expect(await muted('session-b'), isTrue);
    expect(await muted('session-a', account: 'account-b'), isTrue);

    expect(
      await ChatMuteStore().globalSilent(accountId: 'account-a', enigma: true),
      isTrue,
    );
  });

  test('failed operation does not poison write queue', () async {
    await expectLater(mute('session-a', account: ''), throwsArgumentError);

    await mute('session-b');
    expect(await muted('session-b'), isTrue);

    await clear('session-b');
    expect(await muted('session-b'), isFalse);
  });
}
