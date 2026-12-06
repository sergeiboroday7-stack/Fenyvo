import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class BackgroundPushAccountBinding {
  const BackgroundPushAccountBinding({
    required this.accountId,
    required this.registrationId,
    this.tokenFingerprint,
  });

  final String accountId;
  final String registrationId;
  final String? tokenFingerprint;

  static String fingerprint(String token) {
    if (token.isEmpty || token.length > 4096) {
      throw ArgumentError('Invalid push token');
    }

    return sha256.convert(utf8.encode(token)).toString();
  }

  bool matchesToken(String token) =>
      tokenFingerprint != null && tokenFingerprint == fingerprint(token);

  static final _accountPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  static final _registrationPattern = RegExp(r'^[0-9a-f]{64}$');

  static bool validAccount(String value) =>
      _accountPattern.hasMatch(value) && value.length == 36;

  static bool validRegistration(String value) =>
      _registrationPattern.hasMatch(value) && value.length == 64;

  factory BackgroundPushAccountBinding.create(
    String accountId, {
    String? token,
  }) {
    if (!validAccount(accountId)) {
      throw ArgumentError('Invalid account identity');
    }

    final random = Random.secure();

    final registrationId = List<int>.generate(
      32,
      (_) => random.nextInt(256),
    ).map((value) => value.toRadixString(16).padLeft(2, '0')).join();

    return BackgroundPushAccountBinding(
      accountId: accountId,
      registrationId: registrationId,
      tokenFingerprint: token == null ? null : fingerprint(token),
    );
  }

  String encode() => jsonEncode({
    'version': tokenFingerprint == null ? 1 : 2,
    'accountId': accountId,
    'registrationId': registrationId,
    if (tokenFingerprint != null) 'tokenFingerprint': tokenFingerprint,
  });

  static BackgroundPushAccountBinding? decode(String? source) {
    if (source == null || source.isEmpty || source.length > 512) {
      return null;
    }

    try {
      final data = jsonDecode(source);

      if (data is! Map) return null;

      final version = data['version'];

      if (version == 1) {
        if (data.length != 3) return null;
      } else if (version == 2) {
        if (data.length != 4) return null;
      } else {
        return null;
      }

      final tokenHash = data['tokenFingerprint'];

      if (version == 2 &&
          (tokenHash is! String || !validRegistration(tokenHash))) {
        return null;
      }

      if (version == 1 && data.containsKey('tokenFingerprint')) {
        return null;
      }

      final account = data['accountId'];
      final registration = data['registrationId'];

      if (account is! String ||
          registration is! String ||
          !validAccount(account) ||
          !validRegistration(registration)) {
        return null;
      }

      return BackgroundPushAccountBinding(
        accountId: account,
        registrationId: registration,
        tokenFingerprint: tokenHash as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

class BackgroundPushAccountStore {
  BackgroundPushAccountStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const storageKey = 'fenyvo.background_push.account_binding.v1';

  static Future<void>? _tail;

  static Future<void> _serialize(Future<void> Function() action) {
    final previous = _tail;

    final next = previous == null
        ? Future<void>.sync(action)
        : previous.then<void>((_) => action());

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

  Future<void> bind(
    BackgroundPushAccountBinding binding, {
    required bool Function() isCurrent,
  }) => _serialize(() async {
    if (!isCurrent()) {
      throw StateError('Inactive account binding');
    }

    if (!BackgroundPushAccountBinding.validAccount(binding.accountId) ||
        !BackgroundPushAccountBinding.validRegistration(
          binding.registrationId,
        )) {
      throw ArgumentError('Invalid background binding');
    }

    final tokenHash = binding.tokenFingerprint;

    if (tokenHash != null &&
        !BackgroundPushAccountBinding.validRegistration(tokenHash)) {
      throw ArgumentError('Invalid token fingerprint');
    }

    final encoded = binding.encode();

    await _storage.write(key: storageKey, value: encoded);

    if (await _storage.read(key: storageKey) != encoded) {
      throw StateError('Binding persistence failed');
    }

    if (!isCurrent()) {
      await _storage.delete(key: storageKey);

      if (await _storage.read(key: storageKey) != null) {
        throw StateError('Stale binding cleanup failed');
      }

      throw StateError('Account changed during registration');
    }
  });

  Future<void> clear() => _serialize(() async {
    await _storage.delete(key: storageKey);

    if (await _storage.read(key: storageKey) != null) {
      throw StateError('Binding cleanup failed');
    }
  });

  Future<BackgroundPushAccountBinding?> restoreForAccount({
    required String accountId,
    required bool Function() isCurrent,
    String? token,
  }) async {
    if (!BackgroundPushAccountBinding.validAccount(accountId) || !isCurrent()) {
      return null;
    }

    BackgroundPushAccountBinding? restored;

    await _serialize(() async {
      if (!isCurrent()) return;

      final binding = BackgroundPushAccountBinding.decode(
        await _storage.read(key: storageKey),
      );

      if (!isCurrent() || binding == null || binding.accountId != accountId) {
        return;
      }

      if (token != null && !binding.matchesToken(token)) {
        return;
      }

      restored = binding;
    });

    return isCurrent() ? restored : null;
  }

  Future<BackgroundPushAccountBinding?> resolve(String registrationId) async {
    if (!BackgroundPushAccountBinding.validRegistration(registrationId)) {
      return null;
    }

    final pending = _tail;

    if (pending != null) {
      await pending;
    }

    final binding = BackgroundPushAccountBinding.decode(
      await _storage.read(key: storageKey),
    );

    if (binding == null || binding.registrationId != registrationId) {
      return null;
    }

    return binding;
  }
}
