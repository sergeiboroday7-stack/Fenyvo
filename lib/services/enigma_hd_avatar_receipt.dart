import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'enigma_hd_avatar_protocol.dart';

class EnigmaHdAvatarReceipt {
  static const prefix = 'FENYVO ENIGMA HD RECEIPT V1:';

  static final _digest = RegExp(r'^[a-f0-9]{64}$');

  static bool isReceipt(String text) => text.startsWith(prefix);

  static bool validReceipt(String text) {
    if (!isReceipt(text)) return false;

    final value = text.substring(prefix.length);
    return value.length == 64 && _digest.hasMatch(value);
  }

  static String? compact(String text) {
    if (text == EnigmaHdAvatarProtocol.capability) {
      return prefix + sha256.convert(utf8.encode(text)).toString();
    }

    if (EnigmaHdAvatarProtocol.parseRequest(text) != null) {
      return prefix + sha256.convert(utf8.encode(text)).toString();
    }

    final response = EnigmaHdAvatarProtocol.parseResponse(text);
    if (response == null) return null;

    try {
      return prefix + sha256.convert(utf8.encode(text)).toString();
    } finally {
      response.bytes.fillRange(0, response.bytes.length, 0);
    }
  }

  static bool matches(String receipt, String original) {
    if (!validReceipt(receipt)) return false;
    return compact(original) == receipt;
  }
}
