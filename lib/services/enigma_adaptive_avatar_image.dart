import 'dart:typed_data';
import 'dart:ui' as ui;

import 'enigma_adaptive_avatar_guard.dart';

class EnigmaAdaptiveAvatarImage {
  static Future<Uint8List?> prepare(
    Uint8List source, {
    required bool highQuality,
  }) async {
    if (source.isEmpty || source.length > 5 * 1024 * 1024) return null;
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(source);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      if (width <= 0 ||
          height <= 0 ||
          width > 8192 ||
          height > 8192 ||
          width * height > 32000000)
        return null;
      final longest = width > height ? width : height;
      final sizes = highQuality
          ? [2048, 1600, 1280, 1024, 768, 512, 384, 256]
          : [128];
      final limit = highQuality
          ? EnigmaAdaptiveAvatarGuard.maxImageBytes
          : 96 * 1024;
      for (final size in sizes) {
        final edge = longest < size ? longest : size;
        final w = (width * edge / longest).round().clamp(1, edge).toInt();
        final h = (height * edge / longest).round().clamp(1, edge).toInt();
        ui.Codec? codec;
        ui.FrameInfo? frame;
        try {
          codec = await descriptor.instantiateCodec(
            targetWidth: w,
            targetHeight: h,
          );
          frame = await codec.getNextFrame();
          final data = await frame.image.toByteData(
            format: ui.ImageByteFormat.png,
          );
          if (data == null) continue;
          final bytes = data.buffer.asUint8List(
            data.offsetInBytes,
            data.lengthInBytes,
          );
          if (bytes.isNotEmpty && bytes.length <= limit)
            return Uint8List.fromList(bytes);
        } finally {
          frame?.image.dispose();
          codec?.dispose();
        }
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }
}
