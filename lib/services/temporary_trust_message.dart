import 'dart:convert';

import 'enigma_hd_avatar_protocol.dart';
import 'enigma_hd_avatar_receipt.dart';

/// Human-readable FENYVO Trust controls transported as ordinary *encrypted*
/// temporary chat messages. Older clients display meaningful text instead of
/// protocol JSON. Parsing a control is not identity verification.
/// Avatar frames must be sent only after explicit consent, over existing E2EE.
enum TemporaryTrustKind {
  request,
  decline,
  cancelRequest,
  reveal,
  avatarCapability,
  avatar,
  alias,
}

class TemporaryTrustMessage {
  const TemporaryTrustMessage(this.kind, {this.username, this.avatarBytes});

  final TemporaryTrustKind kind;
  final String? username;
  final List<int>? avatarBytes;

  static const String requestText =
      '🔒 FENYVO Trust: Можно увидеть ваш профиль?';
  static const String declineText =
      '🔒 FENYVO Trust: Я пока останусь анонимным.';
  static const String _revealPrefix = '🔒 FENYVO Trust: Мой профиль: @';
  static const String avatarCapabilityText =
      '🔒 FENYVO Trust: Мой клиент поддерживает E2EE-аватар v1.';
  static const String avatarPrefix = '🔒 FENYVO Trust: E2EE-аватар v1 @';
  static const int maxAvatarBytes = 192 * 1024;
  static const String cancelRequestText =
      'FENYVO ENIGMA PROFILE REQUEST CANCEL V1';
  static const String aliasPrefix = 'FENYVO ENIGMA ALIAS V1: ';
  static final RegExp _aliasPattern = RegExp(
    r'^[a-zA-Z0-9\u0400-\u04FF][a-zA-Z0-9\u0400-\u04FF _.\-]{0,23}$',
  );
  static String? normalizeAlias(String value) {
    final name = value.trim();
    return _aliasPattern.hasMatch(name) ? name : null;
  }

  static String? aliasTextFor(String value) {
    final name = normalizeAlias(value);
    return name == null ? null : aliasPrefix + name;
  }

  static bool looksLikeAliasFrame(String text) => text.startsWith(aliasPrefix);

  /// Queued messages retain the ordinary text limit. Only validated avatar
  /// frames may exceed it; the existing avatar byte limit remains unchanged.
  static bool validDeliveryText(String text, {bool allowHd = false}) {
    if (EnigmaHdAvatarReceipt.isReceipt(text)) return false;
    if (EnigmaHdAvatarProtocol.isControl(text)) {
      if (!allowHd) return false;
      return EnigmaHdAvatarReceipt.compact(text) != null;
    }
    if (text.isEmpty) return false;
    if (looksLikeAliasFrame(text))
      return parse(text)?.kind == TemporaryTrustKind.alias;
    if (looksLikeAvatarFrame(text)) {
      return parse(text)?.kind == TemporaryTrustKind.avatar;
    }
    return text.length <= 4000;
  }

  static final RegExp _usernamePattern = RegExp(
    r'^[a-zA-Z0-9_а-яА-ЯёЁіІїЇєЄґҐ.\-]{1,64}$',
  );

  static String? revealTextFor(String username) {
    final trimmed = username.trim();
    if (!_usernamePattern.hasMatch(trimmed)) return null;
    return '$_revealPrefix$trimmed';
  }

  static bool _pngSignature(List<int> bytes) =>
      bytes.length >= 8 &&
      bytes[0] == 137 &&
      bytes[1] == 80 &&
      bytes[2] == 78 &&
      bytes[3] == 71 &&
      bytes[4] == 13 &&
      bytes[5] == 10 &&
      bytes[6] == 26 &&
      bytes[7] == 10;

  static String? avatarTextFor(String username, List<int> pngBytes) {
    final name = username.trim();
    if (!_usernamePattern.hasMatch(name) ||
        pngBytes.isEmpty ||
        pngBytes.length > maxAvatarBytes ||
        !_pngSignature(pngBytes))
      return null;
    return '$avatarPrefix$name:${base64Encode(pngBytes)}';
  }

  /// Avoid displaying/storing a malformed or oversized avatar frame as chat text.
  static bool looksLikeAvatarFrame(String text) =>
      text.startsWith(avatarPrefix);

  static TemporaryTrustMessage? parse(String text) {
    if (looksLikeAliasFrame(text)) {
      final raw = text.substring(aliasPrefix.length);
      final name = normalizeAlias(raw);
      if (name == null || name != raw) return null;
      return TemporaryTrustMessage(TemporaryTrustKind.alias, username: name);
    }
    if (text == cancelRequestText)
      return const TemporaryTrustMessage(TemporaryTrustKind.cancelRequest);
    if (text == requestText) {
      return const TemporaryTrustMessage(TemporaryTrustKind.request);
    }
    if (text == avatarCapabilityText) {
      return const TemporaryTrustMessage(TemporaryTrustKind.avatarCapability);
    }
    if (text.startsWith(avatarPrefix)) {
      if (text.length >
          ((maxAvatarBytes + 2) ~/ 3) * 4 + avatarPrefix.length + 70)
        return null;
      final separator = text.indexOf(':', avatarPrefix.length);
      if (separator <= avatarPrefix.length) return null;
      final username = text.substring(avatarPrefix.length, separator);
      if (!_usernamePattern.hasMatch(username)) return null;
      try {
        final bytes = base64Decode(text.substring(separator + 1));
        if (bytes.isEmpty ||
            bytes.length > maxAvatarBytes ||
            !_pngSignature(bytes))
          return null;
        return TemporaryTrustMessage(
          TemporaryTrustKind.avatar,
          username: username,
          avatarBytes: bytes,
        );
      } catch (_) {
        return null;
      }
    }
    if (text == declineText) {
      return const TemporaryTrustMessage(TemporaryTrustKind.decline);
    }
    if (text.startsWith(_revealPrefix) && text.length <= 160) {
      final username = text.substring(_revealPrefix.length);
      if (_usernamePattern.hasMatch(username)) {
        return TemporaryTrustMessage(
          TemporaryTrustKind.reveal,
          username: username,
        );
      }
    }
    return null;
  }
}
