import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:crypto/crypto.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'chat_mute_policy.dart';

class ChatMuteStore {
  static Future<void>? _writeTail;

  static Future<void> _serializeWrite(Future<void> Function() action) {
    final previous = _writeTail;

    final next = previous == null
        ? Future<void>.sync(action)
        : previous.then<void>((_) => action());

    late final Future<void> tail;

    void release() {
      if (identical(_writeTail, tail)) {
        _writeTail = null;
      }
    }

    tail = next.then<void>(
      (_) => release(),
      onError: (Object error, StackTrace stack) {
        release();
      },
    );

    _writeTail = tail;

    return next;
  }

  static final ValueNotifier<int> _revision = ValueNotifier<int>(0);

  static ValueListenable<int> get changes => _revision;

  static void _publishChange() {
    _revision.value++;
  }

  static const _prefix = 'fenyvo_chat_mute_v1.';

  String _part(String value) {
    if (value.trim().isEmpty) {
      throw ArgumentError('Empty mute scope identifier');
    }
    return sha256.convert(utf8.encode(value)).toString();
  }

  String _accountPrefix(String accountId) => '$_prefix${_part(accountId)}.';

  String _chatKey(String accountId, ChatMuteScope scope, String chatId) =>
      '${_accountPrefix(accountId)}chat.${scope.name}.${_part(chatId)}';

  String _globalKey(String accountId, bool enigma) =>
      '${_accountPrefix(accountId)}global.${enigma ? 'enigma' : 'regular'}';

  Future<SharedPreferences> _fresh() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs;
  }

  Future<void> mute({
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
    required ChatMuteDuration duration,
    required DateTime now,
    bool Function()? isCurrent,
  }) => _serializeWrite(() async {
    final key = _chatKey(accountId, scope, chatId);
    if (isCurrent != null && !isCurrent()) return;

    final prefs = await _fresh();

    if (isCurrent != null && !isCurrent()) return;
    final saved = await prefs.setInt(
      key,
      ChatMutePolicy.deadline(duration, now),
    );

    if (!saved) {
      throw StateError('Mute preference write failed');
    }
    _publishChange();
  });

  Future<void> unmute({
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
  }) => _serializeWrite(() async {
    final key = _chatKey(accountId, scope, chatId);
    final prefs = await _fresh();

    if (prefs.containsKey(key) && !await prefs.remove(key)) {
      throw StateError('Mute preference removal failed');
    }
    _publishChange();
  });

  Future<({int? deadline, bool globalMuted})> muteSnapshot({
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
  }) async {
    final key = _chatKey(accountId, scope, chatId);
    final prefs = await _fresh();
    final value = prefs.get(key);

    return (
      deadline: value is int ? value : null,
      globalMuted:
          prefs.get(_globalKey(accountId, scope == ChatMuteScope.enigma)) ==
          true,
    );
  }

  Future<int?> mutedUntil({
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
  }) async {
    final key = _chatKey(accountId, scope, chatId);
    final prefs = await _fresh();
    final value = prefs.get(key);

    if (value is! int) return null;
    if (value == ChatMutePolicy.forever) return value;
    if (value <= 0) return null;

    return value;
  }

  Future<bool> isMuted({
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
    required DateTime now,
  }) async {
    final key = _chatKey(accountId, scope, chatId);
    final prefs = await _fresh();
    final value = prefs.get(key);

    return ChatMutePolicy.isMuted(value is int ? value : null, now);
  }

  Future<void> setGlobalSilent({
    required String accountId,
    required bool enigma,
    required bool silent,
  }) => _serializeWrite(() async {
    final prefs = await _fresh();
    final key = _globalKey(accountId, enigma);

    if (!await prefs.setBool(key, silent)) {
      throw StateError('Global sound preference write failed');
    }
    _publishChange();
  });

  Future<bool> globalSilent({
    required String accountId,
    required bool enigma,
  }) async {
    final prefs = await _fresh();
    return prefs.get(_globalKey(accountId, enigma)) == true;
  }

  Future<bool> allowsSound({
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
    required DateTime now,
    bool systemAllowsSound = true,
  }) async {
    final prefs = await _fresh();

    final value = prefs.get(_chatKey(accountId, scope, chatId));

    return ChatMutePolicy.allowsSound(
      scope: scope,
      now: now,
      chatMutedUntil: value is int ? value : null,
      regularSilent: prefs.get(_globalKey(accountId, false)) == true,
      enigmaSilent: prefs.get(_globalKey(accountId, true)) == true,
      systemAllowsSound: systemAllowsSound,
    );
  }

  Future<
    ({
      bool regularMuted,
      bool enigmaMuted,
      bool individualMuted,
      bool anyEnigmaMute,
    })
  >
  backgroundSnapshot({
    required String accountId,
    required DateTime now,
    ChatMuteScope? scope,
    String? chatId,
  }) async {
    if ((scope == null) != (chatId == null)) {
      throw ArgumentError('Incomplete background chat scope');
    }

    final accountPrefix = _accountPrefix(accountId);
    final prefs = await _fresh();
    final enigmaPrefix = '${accountPrefix}chat.enigma.';

    int? readDeadline(String key) {
      final value = prefs.get(key);
      if (value == null) return null;
      if (value is! int) {
        throw StateError('Invalid mute preference');
      }
      return value;
    }

    bool readGlobal(bool enigma) {
      final value = prefs.get(_globalKey(accountId, enigma));
      if (value == null) return false;
      if (value is! bool) {
        throw StateError('Invalid global mute preference');
      }
      return value;
    }

    var anyEnigmaMute = false;

    for (final key in prefs.getKeys()) {
      if (!key.startsWith(enigmaPrefix)) continue;

      final suffix = key.substring(enigmaPrefix.length);

      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(suffix)) {
        throw StateError('Invalid ENIGMA mute key');
      }

      if (ChatMutePolicy.isMuted(readDeadline(key), now)) {
        anyEnigmaMute = true;
      }
    }

    final individualMuted =
        scope != null &&
        chatId != null &&
        ChatMutePolicy.isMuted(
          readDeadline(_chatKey(accountId, scope, chatId)),
          now,
        );

    return (
      regularMuted: readGlobal(false),
      enigmaMuted: readGlobal(true),
      individualMuted: individualMuted,
      anyEnigmaMute: anyEnigmaMute,
    );
  }

  Future<void> clearEndedEnigmaSession({
    required String accountId,
    required String sessionId,
  }) => unmute(
    accountId: accountId,
    scope: ChatMuteScope.enigma,
    chatId: sessionId,
  );
}
