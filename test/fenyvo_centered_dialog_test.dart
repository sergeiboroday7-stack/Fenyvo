import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../lib/widgets/fenyvo_centered_dialog.dart';

void main() {
  String? result;
  Future<void> open(
    WidgetTester tester,
    Size size, {
    bool dismissible = true,
    bool nested = false,
  }) async {
    result = null;
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Widget trigger() => Builder(
      builder: (context) => TextButton(
        onPressed: () async {
          result = await FenyvoCenteredDialog.open<String>(
            context: context,
            dismissible: dismissible,
            builder: (ctx) => SizedBox(
              width: 460,
              height: 180,
              child: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(ctx).pop('accepted'),
                  child: const Text('Accept'),
                ),
              ),
            ),
          );
        },
        child: const Text('Open'),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: nested
              ? Row(
                  children: [
                    const SizedBox(width: 300),
                    Expanded(
                      child: Navigator(
                        onGenerateRoute: (_) => MaterialPageRoute<void>(
                          builder: (_) =>
                              Scaffold(body: Center(child: trigger())),
                        ),
                      ),
                    ),
                  ],
                )
              : Center(child: trigger()),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('Windows center relative to whole window with nested navigator', (
    tester,
  ) async {
    await open(tester, const Size(1440, 900), nested: true);
    final rect = tester.getRect(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byWidgetPredicate(
          (w) => w is Material && w.shape is RoundedRectangleBorder,
        ),
      ),
    );
    expect(rect.center.dx, closeTo(720, 1));
    expect(rect.center.dy, closeTo(450, 1));
  });

  testWidgets('Windows compact dialog width', (tester) async {
    await open(tester, const Size(1920, 1080));
    expect(
      tester
          .getSize(
            find.descendant(
              of: find.byType(Dialog),
              matching: find.byWidgetPredicate(
                (w) => w is Material && w.shape is RoundedRectangleBorder,
              ),
            ),
          )
          .width,
      lessThanOrEqualTo(460),
    );
  });

  testWidgets('Android responsive centered dialog', (tester) async {
    await open(tester, const Size(360, 800));
    final rect = tester.getRect(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byWidgetPredicate(
          (w) => w is Material && w.shape is RoundedRectangleBorder,
        ),
      ),
    );
    expect(rect.center.dx, closeTo(180, 1));
    expect(rect.center.dy, closeTo(400, 1));
    expect(rect.width, lessThanOrEqualTo(328));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Dialog returns accepted action', (tester) async {
    await open(tester, const Size(1440, 900), nested: true);
    await tester.tap(find.text('Accept'));
    await tester.pumpAndSettle();
    expect(result, 'accepted');
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('Open'), findsOneWidget);
  });

  testWidgets('Dismissible dialog closes outside', (tester) async {
    await open(tester, const Size(1440, 900));
    await tester.tapAt(const Offset(15, 15));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('Required confirmation cannot close by outside tap', (
    tester,
  ) async {
    await open(tester, const Size(1440, 900), dismissible: false);
    await tester.tapAt(const Offset(15, 15));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
  });
}
