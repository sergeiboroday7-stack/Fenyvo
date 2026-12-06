import 'dart:io';

import 'package:flutter/services.dart';

/// Serializes native screen-security changes and keeps ENIGMA protection
/// independent of the preference of a regular chat.
class ScreenSecurityController {
  ScreenSecurityController(this._apply);

  final Future<void> Function(bool) _apply;
  final Set<Object> _owners = Set<Object>.identity();
  bool _regular = false;
  Future<void> _tail = Future<void>.value();

  Future<void> _sync() {
    final next = _tail.then((_) => _apply(_regular || _owners.isNotEmpty));
    // A failed native call must not prevent future attempts or releases.
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> setRegular(bool enabled) {
    _regular = enabled;
    return _sync();
  }

  Future<void> acquire(Object owner) {
    _owners.add(owner);
    return _sync();
  }

  Future<void> release(Object owner) {
    _owners.remove(owner);
    return _sync();
  }
}

class ScreenSecurityService {
  ScreenSecurityService._();

  static const MethodChannel _channel = MethodChannel('fenyvo/screen_security');
  static final _controller = ScreenSecurityController((enabled) async {
    await _channel.invokeMethod<void>('setSecure', <String, dynamic>{
      'enabled': enabled,
    });
  });

  static bool get supportsEnigmaProtection =>
      Platform.isAndroid || Platform.isWindows;

  static Future<void> setSecure(bool enabled) async {
    if (!Platform.isAndroid && !Platform.isWindows) return;
    await _controller.setRegular(enabled);
  }

  static Future<void> acquireEnigmaProtection(Object owner) async {
    if (!supportsEnigmaProtection) return;
    await _controller.acquire(owner);
  }

  static Future<void> releaseEnigmaProtection(Object owner) async {
    if (!supportsEnigmaProtection) return;
    await _controller.release(owner);
  }
}
