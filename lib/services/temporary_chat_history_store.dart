import 'dart:convert';

import 'temporary_trust_message.dart';
import 'enigma_hd_avatar_protocol.dart';
import 'enigma_hd_avatar_receipt.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:synchronized/synchronized.dart';

/// Bounded, account/session/role scoped history, stored encrypted by the OS.
/// Never grants chat access. A fresh server authorization and existing Signal
/// state are required before a caller may display these records.
class TemporaryHistoryLine {
  const TemporaryHistoryLine({
    required this.text,
    required this.outgoing,
    required this.timestamp,
  });
  final String text;
  final bool outgoing;
  final DateTime timestamp;
}

class TemporaryHistoryCodec {
  static const int maxLines = 60;
  static const int maxCharacters = 16000;
  static final _sessionIdPattern = RegExp(r'^[a-f0-9]{48}$');

  static bool validScope(String accountId, String sessionId, String role) =>
      accountId.trim().isNotEmpty &&
      accountId.length <= 256 &&
      _sessionIdPattern.hasMatch(sessionId) &&
      (role == 'owner' || role == 'guest');

  static String keyFor(String accountId, String sessionId, String role) {
    if (!validScope(accountId, sessionId, role)) {
      throw const FormatException('Invalid temporary history scope');
    }
    final account = base64Url.encode(utf8.encode(accountId));
    return 'fenyvo_trust_history_v1.$account.$sessionId.$role';
  }

  static String encode(List<TemporaryHistoryLine> lines, DateTime expiresAt) {
    if (expiresAt.isBefore(DateTime.now().toUtc())) {
      throw StateError('Cannot persist expired chat history');
    }
    final saved = <Map<String, Object>>[];
    var characters = 0;
    for (final item in lines.reversed) {
      if (saved.length >= maxLines) break;
      if (item.text.isEmpty || item.text.length > 4000) continue;
      if (characters + item.text.length > maxCharacters) break;
      characters += item.text.length;
      saved.add({
        't': item.text,
        'o': item.outgoing,
        'at': item.timestamp.toUtc().toIso8601String(),
      });
    }
    return jsonEncode({
      'v': 1,
      'exp': expiresAt.toUtc().toIso8601String(),
      'lines': saved.reversed.toList(),
    });
  }

  static List<TemporaryHistoryLine> decode(String? source, DateTime now) {
    if (source == null || source.isEmpty || source.length > 40000)
      return const [];
    try {
      final value = jsonDecode(source);
      if (value is! Map || value['v'] != 1 || value['lines'] is! List) {
        return const [];
      }
      final expiry = DateTime.tryParse(value['exp']?.toString() ?? '');
      if (expiry == null || !expiry.isAfter(now)) return const [];
      final items = value['lines'] as List;
      if (items.length > maxLines) return const [];
      var characters = 0;
      final result = <TemporaryHistoryLine>[];
      for (final item in items) {
        if (item is! Map ||
            item['t'] is! String ||
            item['o'] is! bool ||
            item['at'] is! String)
          return const [];
        final content = item['t'] as String;
        final date = DateTime.tryParse(item['at'] as String);
        characters += content.length;
        if (content.isEmpty ||
            content.length > 4000 ||
            characters > maxCharacters ||
            date == null)
          return const [];
        result.add(
          TemporaryHistoryLine(
            text: content,
            outgoing: item['o'] as bool,
            timestamp: date,
          ),
        );
      }
      return result;
    } catch (_) {
      return const [];
    }
  }
}

class TemporaryChatHistoryStore {
  TemporaryChatHistoryStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();
  final FlutterSecureStorage _storage;
  static final Map<String, Lock> _deliveryLocks = {};

  // Separate from legacy snapshots: the old hub must never overwrite a
  // committed queued message. Only a staged-session adapter may use this log.
  static String deliveryKey(String accountId, String sessionId, String role) =>
      '${TemporaryHistoryCodec.keyFor(accountId, sessionId, role)}.delivery';

  /// Append once and verify the encrypted storage write before allowing ACK.
  /// No eviction of unconfirmed data; capacity errors must prevent ACK.
  Future<void> persistDelivery({
    bool compactHd = false,
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime? expiresAt,
    required Map<String, dynamic> payload,
    bool unlimited = false,
    bool outgoing = false,
    bool Function()? isCurrent,
  }) async {
    final key =
        deliveryKey(accountId, sessionId, role) + (outgoing ? ".outgoing" : "");
    if (unlimited != (expiresAt == null))
      throw const FormatException('Invalid history lifetime');
    if (unlimited && isCurrent == null)
      throw StateError('Unlimited history requires authorization guard');
    final id = payload['messageId'];
    final originalText = payload['text'];

    if (originalText is! String ||
        EnigmaHdAvatarReceipt.isReceipt(originalText)) {
      throw const FormatException('Invalid delivery text');
    }

    final String text;

    if (EnigmaHdAvatarProtocol.isControl(originalText)) {
      final sequence = payload['sequence'];

      if (!compactHd ||
          sequence is! int ||
          sequence <= 0 ||
          sequence > 9007199254740991) {
        throw const FormatException('HD requires V2 delivery');
      }

      final receipt = EnigmaHdAvatarReceipt.compact(originalText);

      if (receipt == null) {
        throw const FormatException('Invalid HD control');
      }

      text = receipt;
    } else {
      text = originalText;
    }
    final time = payload['time'];
    if (payload['sessionId'] != sessionId ||
        id is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(id) ||
        !(EnigmaHdAvatarReceipt.validReceipt(text) ||
            TemporaryTrustMessage.validDeliveryText(text)) ||
        time is! String ||
        DateTime.tryParse(time) == null) {
      throw const FormatException('Invalid delivery history payload');
    }
    await _deliveryLocks.putIfAbsent(key, Lock.new).synchronized(() async {
      if (expiresAt != null && !expiresAt.isAfter(DateTime.now().toUtc())) {
        throw StateError('Expired delivery history');
      }
      if (isCurrent?.call() == false) throw StateError('Delivery revoked');
      final raw = await _storage.read(key: key);
      final rows = _decodeDelivery(raw);
      final row = <String, String>{'id': id, 'text': text, 'time': time};
      final existing = rows.where((e) => e['id'] == id).toList();
      if (existing.isNotEmpty) {
        if (existing.single['text'] != text ||
            existing.single['time'] != time) {
          throw const FormatException('Delivery history ID conflict');
        }
        return;
      }
      if (rows.length >= 512) throw StateError('Delivery history full');
      rows.add(row);
      final encoded = jsonEncode(rows);
      if (encoded.length > 2000000) throw StateError('Delivery history full');
      if (expiresAt != null && !expiresAt.isAfter(DateTime.now().toUtc())) {
        throw StateError('Expired delivery history');
      }
      if (isCurrent?.call() == false) throw StateError('Delivery revoked');
      await _storage.write(key: key, value: encoded);
      if (await _storage.read(key: key) != encoded) {
        throw StateError('Delivery history write not confirmed');
      }
    });
  }

  static List<Map<String, String>> _decodeDelivery(String? raw) {
    if (raw == null) return [];
    if (raw.length > 2000000)
      throw const FormatException('Invalid delivery history');
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.length > 512) {
      throw const FormatException('Invalid delivery history');
    }
    final result = <Map<String, String>>[];
    final ids = <String>{};
    for (final item in decoded) {
      if (item is! Map ||
          item.length != 3 ||
          item['id'] is! String ||
          item['text'] is! String ||
          item['time'] is! String ||
          !RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(item['id'] as String) ||
          !ids.add(item['id'] as String) ||
          !(EnigmaHdAvatarReceipt.validReceipt(item['text'] as String) ||
              TemporaryTrustMessage.validDeliveryText(
                item['text'] as String,
              )) ||
          DateTime.tryParse(item['time'] as String) == null) {
        throw const FormatException('Invalid delivery history row');
      }
      result.add(Map<String, String>.from(item));
    }
    return result;
  }

  /// Caller must first reauthorize the staged session on the server.
  Future<List<Map<String, String>>> readDelivery({
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime? expiresAt,
    bool outgoing = false,
    bool unlimited = false,
    bool Function()? isCurrent,
  }) async {
    final key =
        deliveryKey(accountId, sessionId, role) + (outgoing ? ".outgoing" : "");
    return _deliveryLocks.putIfAbsent(key, Lock.new).synchronized(() async {
      if (unlimited != (expiresAt == null)) return [];
      if (unlimited && isCurrent?.call() != true) return [];
      if (isCurrent?.call() == false) return [];
      if (expiresAt != null && !expiresAt.isAfter(DateTime.now().toUtc()))
        return [];
      return _decodeDelivery(await _storage.read(key: key));
    });
  }

  Future<void> deleteDelivery({
    required String accountId,
    required String sessionId,
    required String role,
  }) async {
    final key = deliveryKey(accountId, sessionId, role);
    await _deliveryLocks.putIfAbsent(key, Lock.new).synchronized(() async {
      await _storage.delete(key: key);
      if (await _storage.read(key: key) != null)
        throw StateError('Incoming history deletion not confirmed');
    });
    final outgoingKey = "$key.outgoing";
    await _deliveryLocks.putIfAbsent(outgoingKey, Lock.new).synchronized(
      () async {
        await _storage.delete(key: outgoingKey);
        if (await _storage.read(key: outgoingKey) != null)
          throw StateError('Outgoing history deletion not confirmed');
      },
    );
  }

  Future<List<TemporaryHistoryLine>> read({
    required String accountId,
    required String sessionId,
    required String role,
  }) async {
    final key = TemporaryHistoryCodec.keyFor(accountId, sessionId, role);
    final raw = await _storage.read(key: key);
    return TemporaryHistoryCodec.decode(raw, DateTime.now().toUtc());
  }

  Future<void> save({
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime expiresAt,
    required List<TemporaryHistoryLine> lines,
  }) => _storage.write(
    key: TemporaryHistoryCodec.keyFor(accountId, sessionId, role),
    value: TemporaryHistoryCodec.encode(lines, expiresAt),
  );

  Future<void> delete({
    required String accountId,
    required String sessionId,
    required String role,
  }) => _storage.delete(
    key: TemporaryHistoryCodec.keyFor(accountId, sessionId, role),
  );
}
