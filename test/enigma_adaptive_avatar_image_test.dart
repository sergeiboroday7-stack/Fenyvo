import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import '../lib/services/enigma_adaptive_avatar_image.dart';

Future<Uint8List> makeImage(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = const ui.Color(0xFFD8B36C),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return Uint8List.fromList(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<List<int>> dimensions(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  try {
    return [frame.image.width, frame.image.height];
  } finally {
    frame.image.dispose();
    codec.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('thumbnail bounded to 128 pixels', () async {
    final source = await makeImage(1600, 1600);
    final result = (await EnigmaAdaptiveAvatarImage.prepare(
      source,
      highQuality: false,
    ))!;
    expect(await dimensions(result), [128, 128]);
    expect(result.length, lessThanOrEqualTo(96 * 1024));
  });
  test('high quality preserves source resolution', () async {
    final source = await makeImage(1600, 1600);
    final result = (await EnigmaAdaptiveAvatarImage.prepare(
      source,
      highQuality: true,
    ))!;
    expect(await dimensions(result), [1600, 1600]);
    expect(result.length, lessThanOrEqualTo(512 * 1024));
  });
  test('high quality bounded to 2048 pixels', () async {
    final source = await makeImage(2400, 1200);
    final result = (await EnigmaAdaptiveAvatarImage.prepare(
      source,
      highQuality: true,
    ))!;
    expect(await dimensions(result), [2048, 1024]);
  });
  test('thumbnail preserves aspect ratio', () async {
    final source = await makeImage(800, 400);
    final result = (await EnigmaAdaptiveAvatarImage.prepare(
      source,
      highQuality: false,
    ))!;
    expect(await dimensions(result), [128, 64]);
  });
  test('never upscales small original', () async {
    final source = await makeImage(64, 32);
    final result = (await EnigmaAdaptiveAvatarImage.prepare(
      source,
      highQuality: true,
    ))!;
    expect(await dimensions(result), [64, 32]);
  });
  test('rejects empty image', () async {
    expect(
      await EnigmaAdaptiveAvatarImage.prepare(Uint8List(0), highQuality: true),
      isNull,
    );
  });
  test('rejects invalid image', () async {
    expect(
      await EnigmaAdaptiveAvatarImage.prepare(
        Uint8List.fromList([1, 2, 3, 4]),
        highQuality: true,
      ),
      isNull,
    );
  });
  test('rejects oversized source', () async {
    expect(
      await EnigmaAdaptiveAvatarImage.prepare(
        Uint8List(5 * 1024 * 1024 + 1),
        highQuality: true,
      ),
      isNull,
    );
  });
}
