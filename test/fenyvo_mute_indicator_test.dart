import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/chat_mute_policy.dart';
import '../lib/services/chat_mute_store.dart';
import '../lib/widgets/fenyvo_mute_indicator.dart';

void main() {
  final store = ChatMuteStore();

  final bell = find.byIcon(Icons.notifications_off_outlined);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget indicator({
    String account = 'account-a',
    String chat = 'contact-a',
    ChatMuteScope scope = ChatMuteScope.privateChat,
    bool Function()? current,
    DateTime Function()? now,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: FenyvoMuteIndicator(
          accountId: account,
          scope: scope,
          chatId: chat,
          isCurrent: current ?? () => true,
          now: now,
        ),
      ),
    );
  }

  Future<void> mute({
    String account = 'account-a',
    String chat = 'contact-a',
    ChatMuteScope scope = ChatMuteScope.privateChat,
  }) => store.mute(
    accountId: account,
    scope: scope,
    chatId: chat,
    duration: ChatMuteDuration.forever,
    now: DateTime.now(),
  );

  Future<void> flush(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
  }

  testWidgets('unmuted contact has no indicator', (tester) async {
    await tester.pumpWidget(indicator());
    await flush(tester);

    expect(bell, findsNothing);
  });

  testWidgets('muted contact has golden indicator', (tester) async {
    await mute();

    await tester.pumpWidget(indicator());
    await flush(tester);

    expect(bell, findsOneWidget);
    expect(tester.widget<Icon>(bell).color, const Color(0xFFD8B36C));
  });

  testWidgets('indicator reacts without rebuilding parent', (tester) async {
    await tester.pumpWidget(indicator());
    await flush(tester);

    expect(bell, findsNothing);

    await mute();
    await flush(tester);

    expect(bell, findsOneWidget);

    await store.unmute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'contact-a',
    );

    await flush(tester);

    expect(bell, findsNothing);
  });

  testWidgets('other contacts remain unmarked', (tester) async {
    await mute();

    await tester.pumpWidget(indicator(chat: 'contact-b'));

    await flush(tester);

    expect(bell, findsNothing);
  });

  testWidgets('account change clears indicator', (tester) async {
    await mute();

    await tester.pumpWidget(indicator());
    await flush(tester);

    expect(bell, findsOneWidget);

    await tester.pumpWidget(indicator(account: 'account-b'));

    await flush(tester);

    expect(bell, findsNothing);
  });

  testWidgets('global ENIGMA silence is independent', (tester) async {
    await store.setGlobalSilent(
      accountId: 'account-a',
      enigma: true,
      silent: true,
    );

    await tester.pumpWidget(indicator());
    await flush(tester);

    expect(bell, findsNothing);

    await tester.pumpWidget(indicator(scope: ChatMuteScope.enigma));

    await flush(tester);

    expect(bell, findsOneWidget);
  });

  testWidgets('global unmute preserves individual mute', (tester) async {
    await mute();

    await store.setGlobalSilent(
      accountId: 'account-a',
      enigma: false,
      silent: true,
    );

    await tester.pumpWidget(indicator());
    await flush(tester);

    await store.setGlobalSilent(
      accountId: 'account-a',
      enigma: false,
      silent: false,
    );

    await flush(tester);

    expect(bell, findsOneWidget);
  });

  testWidgets('invalid scope displays no indicator', (tester) async {
    await mute();

    await tester.pumpWidget(indicator(current: () => false));

    await flush(tester);

    expect(bell, findsNothing);
  });

  testWidgets('indicator disappears after timed expiry', (tester) async {
    var now = DateTime.utc(2026, 12, 5, 12);

    await store.mute(
      accountId: 'account-a',
      scope: ChatMuteScope.privateChat,
      chatId: 'contact-a',
      duration: ChatMuteDuration.fifteenMinutes,
      now: now,
    );

    await tester.pumpWidget(indicator(now: () => now));

    await flush(tester);

    expect(bell, findsOneWidget);

    now = now.add(const Duration(minutes: 15));

    await tester.pump(const Duration(minutes: 15));
    await flush(tester);

    expect(bell, findsNothing);
  });

  testWidgets('disposed indicator ignores changes', (tester) async {
    await tester.pumpWidget(indicator());
    await flush(tester);

    await tester.pumpWidget(const SizedBox.shrink());

    await mute();
    await flush(tester);

    expect(tester.takeException(), isNull);
  });
}
