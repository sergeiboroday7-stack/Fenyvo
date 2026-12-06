import 'dart:async';

import 'package:flutter/material.dart';

import '../services/socket_service.dart';
import 'fenyvo_global_sound_control.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_language_service.dart';
import '../services/fenyvo_sound_service.dart';
import '../theme/fenyvo_theme.dart';

class FenyvoSoundSettings extends StatefulWidget {
  const FenyvoSoundSettings({super.key});

  @override
  State<FenyvoSoundSettings> createState() => _FenyvoSoundSettingsState();
}

class _FenyvoSoundSettingsState extends State<FenyvoSoundSettings> {
  SharedPreferences? _prefs;
  bool _enabled = true;
  bool _enigma = false;
  bool _saving = false;
  double _volume = 0.65;

  String _tr(String ru, String uk, String en) {
    return switch (AppLanguageService.instance.code.value) {
      'uk' => uk,
      'en' => en,
      _ => ru,
    };
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _prefs = prefs;
        _enabled = prefs.getBool(FenyvoSoundService.enabledKey) ?? true;
        _enigma = prefs.getBool(FenyvoSoundService.enigmaKey) ?? false;
        _volume = (prefs.getDouble(FenyvoSoundService.volumeKey) ?? 0.65)
            .clamp(0.0, 1.0)
            .toDouble();
      });
    } catch (_) {}
  }

  Future<void> _save({bool? enabled, bool? enigma, double? volume}) async {
    final prefs = _prefs;
    if (prefs == null || _saving) return;

    setState(() => _saving = true);

    try {
      if (enabled != null) {
        await prefs.setBool(FenyvoSoundService.enabledKey, enabled);
      }
      if (enigma != null) {
        await prefs.setBool(FenyvoSoundService.enigmaKey, enigma);
      }
      if (volume != null) {
        await prefs.setDouble(FenyvoSoundService.volumeKey, volume);
      }
    } finally {
      if (mounted) {
        setState(() {
          _enabled = prefs.getBool(FenyvoSoundService.enabledKey) ?? true;
          _enigma = prefs.getBool(FenyvoSoundService.enigmaKey) ?? false;
          _volume = (prefs.getDouble(FenyvoSoundService.volumeKey) ?? 0.65)
              .clamp(0.0, 1.0)
              .toDouble();
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = _prefs != null && !_saving;
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        mounted &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (account != null && account.isNotEmpty && current()) ...[
          FenyvoGlobalSoundControl(
            key: ValueKey('regular-$account-$generation'),
            accountId: account,
            enigma: false,
            isCurrent: current,
          ),
          const SizedBox(height: 8),
          FenyvoGlobalSoundControl(
            key: ValueKey('enigma-$account-$generation'),
            accountId: account,
            enigma: true,
            isCurrent: current,
          ),
          const SizedBox(height: 14),
        ],
        SwitchListTile.adaptive(
          secondary: const Icon(
            Icons.volume_up_rounded,
            color: FenyvoPalette.gold,
          ),
          title: Text(
            _tr('Дополнительные звуки', 'Додаткові звуки', 'Additional sounds'),
          ),
          subtitle: Text(
            _tr(
              'Сообщения и реакции в приложении',
              'Повідомлення та реакції в застосунку',
              'In-app messages and reactions',
            ),
          ),
          value: _enabled,
          onChanged: ready ? (value) => _save(enabled: value) : null,
        ),
        SwitchListTile.adaptive(
          secondary: const Icon(
            Icons.shield_outlined,
            color: FenyvoPalette.gold,
          ),
          title: const Text('FENYVO ENIGMA'),
          subtitle: Text(
            _tr(
              'Дополнительные звуки защищённого чата',
              'Додаткові звуки захищеного чату',
              'Additional secure chat sounds',
            ),
          ),
          value: _enigma,
          onChanged: ready && _enabled ? (value) => _save(enigma: value) : null,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              Text(_tr('Громкость', 'Гучність', 'Volume')),
              const Spacer(),
              Text('${(_volume * 100).round()}%'),
            ],
          ),
        ),
        Slider(
          value: _volume,
          activeColor: FenyvoPalette.gold,
          divisions: 20,
          onChanged: ready && _enabled
              ? (value) => setState(() => _volume = value)
              : null,
          onChangeEnd: ready && _enabled
              ? (value) => _save(volume: value)
              : null,
        ),
        ListTile(
          leading: const Icon(
            Icons.play_circle_outline,
            color: FenyvoPalette.gold,
          ),
          title: Text(
            _tr('Прослушать звук', 'Прослухати звук', 'Preview sound'),
          ),
          enabled: ready && _enabled,
          onTap: ready && _enabled
              ? () => FenyvoSoundService.instance.play(FenyvoSound.reaction)
              : null,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Text(
            _tr(
              'Настройки звонков не изменяются. Дополнительные звуки настраиваются отдельно.',
              'Налаштування дзвінків не змінюються. Додаткові звуки налаштовуються окремо.',
              'Call settings are unchanged. Additional sounds are configured separately.',
            ),
            style: const TextStyle(
              color: FenyvoPalette.secondary,
              fontSize: 12,
            ),
          ),
        ),
      ],
    );
  }
}
