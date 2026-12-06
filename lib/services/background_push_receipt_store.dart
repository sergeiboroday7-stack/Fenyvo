import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'background_push_account_binding.dart';
import 'push_duplicate_guard.dart';

class BackgroundPushReceiptStore {
  BackgroundPushReceiptStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const storageKey = 'fenyvo.background_push.receipts.v1';

  static const capacity = 512;
  static const retention = Duration(minutes: 10);

  static Future<void>? _tail;

  static Future<T> _serialize<T>(Future<T> Function() action) {
    final previous = _tail;

    final next = previous == null
        ? Future<T>.sync(action)
        : previous.then<T>((_) => action());

    late final Future<void> tail;

    void release() {
      if (identical(_tail, tail)) {
        _tail = null;
      }
    }

    tail = next.then<void>(
      (_) => release(),
      onError: (Object error, StackTrace stack) {
        release();
      },
    );

    _tail = tail;

    return next;
  }

  static String _digest(List<String> values) =>
      sha256.convert(utf8.encode(jsonEncode(values))).toString();

  Future<Map<String, int>> _read() async {
    final raw = await _storage.read(key: storageKey);

    if (raw == null) return {};

    if (raw.length > 100000) {
      throw StateError('Receipt storage limit exceeded');
    }

    final data = jsonDecode(raw);

    if (data is! Map || data.length > capacity) {
      throw StateError('Invalid receipt storage');
    }

    final result = <String, int>{};

    for (final entry in data.entries) {
      final key = entry.key;
      final value = entry.value;

      if (key is! String ||
          !BackgroundPushAccountBinding.validRegistration(key) ||
          value is! int ||
          value <= 0) {
        throw StateError('Invalid receipt record');
      }

      result[key] = value;
    }

    return result;
  }

  Future<void> _write(Map<String, int> records) async {
    final encoded = jsonEncode(records);

    await _storage.write(key: storageKey, value: encoded);

    if (await _storage.read(key: storageKey) != encoded) {
      throw StateError('Receipt persistence failed');
    }
  }

  Future<bool> claim({
    required String registrationId,
    required String eventId,
    required String type,
    required DateTime now,
  }) => _serialize(() async {
    if (!PushDuplicateGuard.supportedTypes.contains(type) ||
        !BackgroundPushAccountBinding.validRegistration(registrationId) ||
        eventId.isEmpty ||
        eventId.length > 512) {
      return false;
    }

    final bindings = BackgroundPushAccountStore(storage: _storage);

    final binding = await bindings.resolve(registrationId);

    if (binding == null) return false;

    final records = await _read();
    final timestamp = now.toUtc().millisecondsSinceEpoch;

    records.removeWhere((_, expires) => expires <= timestamp);

    final key = _digest([binding.accountId, registrationId, type, eventId]);

    if (records.containsKey(key)) return false;

    // Never silently evict a still-valid receipt.
    if (records.length >= capacity) return false;

    final verified = await bindings.resolve(registrationId);

    if (verified == null || verified.accountId != binding.accountId) {
      return false;
    }

    records[key] = timestamp + retention.inMilliseconds;

    await _write(records);

    final current = await bindings.resolve(registrationId);

    return current != null && current.accountId == binding.accountId;
  });

  Future<void> prune(DateTime now) => _serialize(() async {
    final records = await _read();

    final before = records.length;
    final timestamp = now.toUtc().millisecondsSinceEpoch;

    records.removeWhere((_, expires) => expires <= timestamp);

    if (records.length != before) {
      await _write(records);
    }
  });

  Future<void> clear() => _serialize(() async {
    await _storage.delete(key: storageKey);

    if (await _storage.read(key: storageKey) != null) {
      throw StateError('Receipt cleanup failed');
    }
  });
}
