import 'dart:convert';
import 'dart:typed_data';

class EnigmaHdAvatarProtocol {
  static const capability = 'FENYVO ENIGMA HD AVATAR V1';
  static const requestPrefix = 'FENYVO ENIGMA HD REQUEST V1:';
  static const responsePrefix = 'FENYVO ENIGMA HD RESPONSE V1:';
  static const maxBytes = 512 * 1024;
  static const maxDimension = 2048;

  static final _id = RegExp(r'^[a-f0-9]{32}$');

  static bool validRequestId(String value) =>
      value.length == 32 && _id.hasMatch(value);

  static String? request(String id) =>
      validRequestId(id) ? '$requestPrefix$id' : null;

  static String? parseRequest(String text) {
    if (!text.startsWith(requestPrefix)) return null;
    final id = text.substring(requestPrefix.length);
    return validRequestId(id) ? id : null;
  }

  static bool validPng(Uint8List bytes) {
    if (bytes.length < 33 || bytes.length > maxBytes) return false;

    const signature = [137, 80, 78, 71, 13, 10, 26, 10];
    for (var i = 0; i < signature.length; i++) {
      if (bytes[i] != signature[i]) return false;
    }

    final data = ByteData.sublistView(bytes);

    if (data.getUint32(8) != 13 || data.getUint32(12) != 0x49484452) {
      return false;
    }

    final width = data.getUint32(16);
    final height = data.getUint32(20);

    return width > 0 &&
        height > 0 &&
        width <= maxDimension &&
        height <= maxDimension;
  }

  static String? response(String id, Uint8List bytes) {
    if (!validRequestId(id) || !validPng(bytes)) return null;
    return '$responsePrefix$id:${base64Encode(bytes)}';
  }

  static ({String id, Uint8List bytes})? parseResponse(String text) {
    if (!text.startsWith(responsePrefix)) return null;

    if (text.length > responsePrefix.length + 33 + ((maxBytes + 2) ~/ 3) * 4) {
      return null;
    }

    final body = text.substring(responsePrefix.length);
    final separator = body.indexOf(':');

    if (separator != 32) return null;

    final id = body.substring(0, separator);
    if (!validRequestId(id)) return null;

    try {
      final encoded = body.substring(separator + 1);
      final bytes = base64Decode(encoded);

      if (!validPng(bytes) || base64Encode(bytes) != encoded) {
        return null;
      }

      return (id: id, bytes: bytes);
    } catch (_) {
      return null;
    }
  }

  static bool isControl(String text) =>
      text == capability ||
      text.startsWith(requestPrefix) ||
      text.startsWith(responsePrefix);
}
