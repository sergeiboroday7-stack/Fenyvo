import 'dart:convert';

import 'background_push_account_binding.dart';

class BackgroundPushTapRoute {
  static const prefix = 'fenyvo-local-v1:';

  static const _enigmaRoutes = <String, String>{
    'enigma_message': 'enigma:message',
    'enigma_direct_invite': 'enigma:invite',
    'enigma_join_approval': 'enigma:approval',
    'enigma_join_ready': 'enigma:ready',
  };

  static bool _validTarget(Object? value) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= 256 &&
      value == value.trim() &&
      !RegExp(r'[\x00-\x1f\x7f:]').hasMatch(value);

  static String? encode(Map<String, dynamic> data) {
    if (data['localPushVersion'] != '1') return null;

    final registration = data['registrationId'];
    final type = data['type'];

    if (registration is! String ||
        !BackgroundPushAccountBinding.validRegistration(registration) ||
        type is! String) {
      return null;
    }

    String? target;

    switch (type) {
      case 'message':
      case 'reaction':
        final sender = data['sender'];
        if (!_validTarget(sender)) return null;
        target = sender as String;
        break;

      case 'group_message':
        final group = data['groupId'];
        if (!_validTarget(group)) return null;
        target = group as String;
        break;

      default:
        if (!_enigmaRoutes.containsKey(type)) return null;
    }

    return prefix +
        jsonEncode({
          'registration': registration,
          'type': type,
          if (target != null) 'target': target,
        });
  }

  static bool isLocalRoute(String value) => value.startsWith(prefix);

  static Future<String?> resolve(
    String payload, {
    required String? activeAccountId,
    required bool Function() isCurrent,
  }) async {
    if (!isLocalRoute(payload) ||
        payload.length > 2048 ||
        activeAccountId == null ||
        !BackgroundPushAccountBinding.validAccount(activeAccountId) ||
        !isCurrent()) {
      return null;
    }

    try {
      final parsed = jsonDecode(payload.substring(prefix.length));

      if (parsed is! Map) return null;

      final registration = parsed['registration'];
      final type = parsed['type'];

      if (registration is! String ||
          !BackgroundPushAccountBinding.validRegistration(registration) ||
          type is! String) {
        return null;
      }

      String? route;

      if (_enigmaRoutes.containsKey(type)) {
        if (parsed.length != 2) return null;

        route = _enigmaRoutes[type];
      } else {
        if (parsed.length != 3) return null;

        final target = parsed['target'];

        if (!_validTarget(target)) return null;

        switch (type) {
          case 'message':
            route = 'message:$target';
            break;
          case 'reaction':
            route = 'reaction:$target';
            break;
          case 'group_message':
            route = 'group:$target';
            break;
          default:
            return null;
        }
      }

      final binding = await BackgroundPushAccountStore().resolve(registration);

      if (binding == null ||
          binding.accountId != activeAccountId ||
          !isCurrent()) {
        return null;
      }

      return route;
    } catch (_) {
      return null;
    }
  }
}
