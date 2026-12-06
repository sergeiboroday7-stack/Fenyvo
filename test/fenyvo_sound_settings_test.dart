import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../lib/services/fenyvo_sound_service.dart';
import '../lib/widgets/fenyvo_sound_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> openSettings(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: FenyvoSoundSettings()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  SwitchListTile soundSwitch(WidgetTester tester, int index) =>
      tester.widget<SwitchListTile>(find.byType(SwitchListTile).at(index));

  testWidgets('premium sound defaults', (tester) async {
    await openSettings(tester);

    expect(soundSwitch(tester, 0).value, isTrue);
    expect(soundSwitch(tester, 1).value, isFalse);
    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.65);
  });

  testWidgets('master switch disables extra sound controls', (tester) async {
    await openSettings(tester);

    soundSwitch(tester, 0).onChanged!(false);
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();

    expect(prefs.getBool(FenyvoSoundService.enabledKey), isFalse);
    expect(soundSwitch(tester, 0).value, isFalse);
    expect(soundSwitch(tester, 1).onChanged, isNull);
    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
  });

  testWidgets('ENIGMA sound preference is independent', (tester) async {
    await openSettings(tester);

    soundSwitch(tester, 1).onChanged!(true);
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();

    expect(prefs.getBool(FenyvoSoundService.enigmaKey), isTrue);
    expect(soundSwitch(tester, 0).value, isTrue);
    expect(soundSwitch(tester, 1).value, isTrue);
  });

  testWidgets('volume is saved after adjustment', (tester) async {
    await openSettings(tester);

    final slider = tester.widget<Slider>(find.byType(Slider));
    slider.onChanged!(0.4);
    await tester.pump();

    tester.widget<Slider>(find.byType(Slider)).onChangeEnd!(0.4);
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();

    expect(prefs.getDouble(FenyvoSoundService.volumeKey), 0.4);
    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.4);
  });

  testWidgets('saved settings are restored', (tester) async {
    SharedPreferences.setMockInitialValues({
      FenyvoSoundService.enabledKey: true,
      FenyvoSoundService.enigmaKey: true,
      FenyvoSoundService.volumeKey: 0.25,
    });

    await openSettings(tester);

    expect(soundSwitch(tester, 0).value, isTrue);
    expect(soundSwitch(tester, 1).value, isTrue);
    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.25);
  });

  testWidgets('invalid stored volume is bounded', (tester) async {
    SharedPreferences.setMockInitialValues({FenyvoSoundService.volumeKey: 3.0});

    await openSettings(tester);

    expect(tester.widget<Slider>(find.byType(Slider)).value, 1.0);
  });

  testWidgets('zero volume is supported', (tester) async {
    SharedPreferences.setMockInitialValues({FenyvoSoundService.volumeKey: 0.0});

    await openSettings(tester);

    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.0);
  });

  test('sound events use unique local assets', () {
    final assets = FenyvoSound.values.map((s) => s.asset).toSet();

    expect(assets.length, 10);
    expect(assets.every((a) => a.endsWith('.wav')), isTrue);
    expect(assets.every((a) => !a.contains('/')), isTrue);
  });
}
