import 'chat_mute_store.dart';
import 'chat_mute_policy.dart';
import 'socket_service.dart';

import 'dart:io';

import 'package:flutter/services.dart';

import 'call_service.dart';
import 'group_call_service.dart';

import 'package:audioplayers/audioplayers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_visibility.dart';

enum FenyvoSound {
  incoming('fenyvo_native_halo.wav'),
  sent('fenyvo_wing.wav'),
  reaction('fenyvo_heart.wav'),
  reactionReceived('fenyvo_echo.wav'),
  deleted('fenyvo_dissolve.wav'),
  invitationAccepted('fenyvo_alliance.wav'),
  enigmaIncoming('fenyvo_native_phantom.wav'),
  enigmaSent('enigma_whisper.wav'),
  enigmaReveal('enigma_reveal.wav'),
  enigmaEnded('enigma_fade.wav');

  const FenyvoSound(this.asset);
  final String asset;
}

class FenyvoSoundService {
  FenyvoSoundService._();

  static final instance = FenyvoSoundService._();

  static const enabledKey = 'fenyvo_extra_sounds_enabled';
  static const enigmaKey = 'fenyvo_enigma_sounds_enabled';
  static const volumeKey = 'fenyvo_extra_sounds_volume';

  AudioPlayer? _player;
  final Stopwatch _clock = Stopwatch()..start();

  int _lastPlayback = -10000;
  bool _busy = false;

  Future<void> playChat(
    FenyvoSound sound, {
    required ChatMuteScope scope,
    required String chatId,
    bool Function()? eventCurrent,
  }) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        (eventCurrent?.call() ?? true);

    if (account == null || account.isEmpty || chatId.isEmpty || !current()) {
      return;
    }

    await play(
      sound,
      soundAllowed: () async {
        if (!current()) return false;

        try {
          final allowed = await ChatMuteStore().allowsSound(
            accountId: account,
            scope: scope,
            chatId: chatId,
            now: DateTime.now(),
          );

          return allowed && current();
        } catch (_) {
          return false;
        }
      },
    );
  }

  Future<void> play(
    FenyvoSound sound, {
    Future<bool> Function()? soundAllowed,
  }) async {
    if (!AppVisibility.instance.foreground ||
        _busy ||
        CallService.instance.hasCall ||
        GroupCallService.instance.hasCall)
      return;

    if (_clock.elapsedMilliseconds - _lastPlayback < 250) {
      return;
    }

    _busy = true;

    try {
      final prefs = await SharedPreferences.getInstance();

      if (!(prefs.getBool(enabledKey) ?? true)) return;

      final enigma = sound.name.startsWith('enigma');

      if (enigma && !(prefs.getBool(enigmaKey) ?? false)) {
        return;
      }

      final volume = (prefs.getDouble(volumeKey) ?? 0.65)
          .clamp(0.0, 1.0)
          .toDouble();

      if (volume == 0 || !AppVisibility.instance.foreground) {
        return;
      }

      if (soundAllowed != null && !await soundAllowed()) {
        return;
      }

      if (Platform.isAndroid) {
        if (!AppVisibility.instance.foreground ||
            CallService.instance.hasCall ||
            GroupCallService.instance.hasCall) {
          return;
        }

        final played = await const MethodChannel(
          'fenyvo/sound_effects',
        ).invokeMethod<bool>('play', {'asset': sound.asset, 'volume': volume});

        if (played == true) {
          _lastPlayback = _clock.elapsedMilliseconds;
        }
        return;
      }

      final player = _player ??= AudioPlayer();

      await player.stop();
      await player.setReleaseMode(ReleaseMode.stop);

      if (soundAllowed != null && !await soundAllowed()) {
        return;
      }

      if (!AppVisibility.instance.foreground ||
          CallService.instance.hasCall ||
          GroupCallService.instance.hasCall)
        return;

      _lastPlayback = _clock.elapsedMilliseconds;

      await player.play(AssetSource('sounds/${sound.asset}'), volume: volume);
    } catch (_) {
      // Audio failure must never interrupt messaging.
    } finally {
      _busy = false;
    }
  }
}
