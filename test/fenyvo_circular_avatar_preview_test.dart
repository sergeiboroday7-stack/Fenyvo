import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../lib/widgets/fenyvo_circular_avatar_preview.dart';

void main() {
  Future<void> open(WidgetTester tester, Size size) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const FenyvoCircularAvatarPreview(
                    image: AssetImage('assets/images/fenyvo_enigma_hood.png'),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Finder circle() => find.descendant(
    of: find.byType(FenyvoCircularAvatarPreview),
    matching: find.byType(ClipOval),
  );

  testWidgets('Android avatar centered and adaptive', (tester) async {
    await open(tester, const Size(360, 800));
    final rect = tester.getRect(circle());
    expect(rect.center.dx, closeTo(180, 1));
    expect(rect.center.dy, closeTo(400, 1));
    expect(rect.width, closeTo(rect.height, 1));
    expect(rect.width, greaterThan(280));
    expect(rect.width, lessThanOrEqualTo(360));
  });

  testWidgets('Windows avatar centered with bounded size', (tester) async {
    await open(tester, const Size(1440, 900));
    final rect = tester.getRect(circle());
    expect(rect.center.dx, closeTo(720, 1));
    expect(rect.center.dy, closeTo(450, 1));
    expect(rect.width, closeTo(rect.height, 1));
    expect(rect.width, greaterThan(460));
    expect(rect.width, lessThanOrEqualTo(480));
  });

  testWidgets('Tap inside keeps preview open', (tester) async {
    await open(tester, const Size(360, 800));
    await tester.tap(circle());
    await tester.pumpAndSettle();
    expect(find.byType(FenyvoCircularAvatarPreview), findsOneWidget);
  });

  testWidgets('Tap outside closes preview', (tester) async {
    await open(tester, const Size(360, 800));
    await tester.tapAt(const Offset(15, 100));
    await tester.pumpAndSettle();
    expect(find.byType(FenyvoCircularAvatarPreview), findsNothing);
  });

  testWidgets('Small landscape screen stays centered', (tester) async {
    await open(tester, const Size(640, 320));
    final rect = tester.getRect(circle());
    expect(rect.center.dx, closeTo(320, 1));
    expect(rect.center.dy, closeTo(160, 1));
    expect(rect.width, lessThanOrEqualTo(320));
    expect(rect.width, greaterThan(240));
  });
}
