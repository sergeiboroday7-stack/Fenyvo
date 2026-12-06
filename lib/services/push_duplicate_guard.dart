import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

class PushDuplicateGuard {
  PushDuplicateGuard({
    this.retention = const Duration(minutes: 10),
    this.capacity = 1024,
  }) {
    if (capacity < 1 || retention <= Duration.zero) {
      throw ArgumentError('Invalid duplicate guard configuration');
    }
  }

  final Duration retention;
  final int capacity;

  final _seen = LinkedHashMap<String, DateTime>();

  static const supportedTypes = <String>{
    'message',
    'group_message',
    'reaction',
    'enigma_message',
    'enigma_direct_invite',
    'enigma_join_approval',
    'enigma_join_ready',
  };

  bool accept({
    required String? accountId,
    required String? messageId,
    required String type,
    required DateTime now,
  }) {
    if (!supportedTypes.contains(type)) return true;

    if (accountId == null ||
        accountId.isEmpty ||
        messageId == null ||
        messageId.isEmpty ||
        messageId.length > 512) {
      // Never guess whether unrelated messages are duplicates.
      return true;
    }

    final utc = now.toUtc();

    _seen.removeWhere((_, expiry) => !expiry.isAfter(utc));

    final key = sha256
        .convert(utf8.encode(jsonEncode([accountId, type, messageId])))
        .toString();

    if (_seen.containsKey(key)) return false;

    while (_seen.length >= capacity) {
      _seen.remove(_seen.keys.first);
    }

    _seen[key] = utc.add(retention);

    return true;
  }

  void clear() => _seen.clear();

  int get retainedCount => _seen.length;
}
