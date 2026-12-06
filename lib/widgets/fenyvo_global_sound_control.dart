import 'package:flutter/material.dart';

import '../services/chat_mute_store.dart';
import 'fenyvo_chat_mute_menu.dart';

class FenyvoGlobalSoundControl extends StatefulWidget {
  const FenyvoGlobalSoundControl({
    super.key,
    required this.accountId,
    required this.enigma,
    required this.isCurrent,
  });

  final String accountId;
  final bool enigma;
  final bool Function() isCurrent;

  @override
  State<FenyvoGlobalSoundControl> createState() =>
      _FenyvoGlobalSoundControlState();
}

class _FenyvoGlobalSoundControlState extends State<FenyvoGlobalSoundControl> {
  bool? _silent;
  bool _busy = false;
  bool _failed = false;
  int _generation = 0;

  final _store = ChatMuteStore();

  String tr(String ru, String uk, String en) =>
      FenyvoChatMuteMenu.tr(ru, uk, en);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant FenyvoGlobalSoundControl oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.accountId != widget.accountId ||
        oldWidget.enigma != widget.enigma) {
      _generation++;
      _silent = null;
      _busy = false;
      _failed = false;
      _load();
    }
  }

  bool _current(int generation, String account, bool enigma) =>
      mounted &&
      generation == _generation &&
      widget.accountId == account &&
      widget.enigma == enigma &&
      widget.isCurrent();

  Future<void> _load() async {
    final generation = ++_generation;
    final account = widget.accountId;
    final enigma = widget.enigma;

    if (account.isEmpty || !widget.isCurrent()) return;

    try {
      final value = await _store.globalSilent(
        accountId: account,
        enigma: enigma,
      );

      if (!_current(generation, account, enigma)) return;

      setState(() {
        _silent = value;
        _failed = false;
      });
    } catch (_) {
      if (!_current(generation, account, enigma)) return;

      setState(() {
        _silent = null;
        _failed = true;
      });
    }
  }

  Future<void> _change(bool enabled) async {
    if (_busy || _silent == null || !widget.isCurrent()) {
      return;
    }

    final generation = ++_generation;
    final account = widget.accountId;
    final enigma = widget.enigma;

    setState(() {
      _busy = true;
      _failed = false;
    });

    try {
      await _store.setGlobalSilent(
        accountId: account,
        enigma: enigma,
        silent: !enabled,
      );

      if (!_current(generation, account, enigma)) return;

      final saved = await _store.globalSilent(
        accountId: account,
        enigma: enigma,
      );

      if (!_current(generation, account, enigma)) return;

      setState(() {
        _silent = saved;
        _busy = false;
      });
    } catch (_) {
      if (!_current(generation, account, enigma)) return;

      setState(() {
        _silent = null;
        _busy = false;
        _failed = true;
      });

      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            tr(
              'Не удалось сохранить настройки звука',
              'Не вдалося зберегти налаштування звуку',
              'Could not save sound settings',
            ),
          ),
        ),
      );
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.isCurrent()) {
      return const SizedBox.shrink();
    }

    final title = widget.enigma
        ? 'FENYVO ENIGMA'
        : tr(
            'Обычные и групповые чаты',
            'Звичайні та групові чати',
            'Private and group chats',
          );

    final subtitle = _failed
        ? tr(
            'Не удалось прочитать настройки',
            'Не вдалося прочитати налаштування',
            'Could not load settings',
          )
        : _silent == null
        ? tr(
            'Загрузка настроек',
            'Завантаження налаштувань',
            'Loading settings',
          )
        : _silent!
        ? tr(
            'Локальные уведомления без звука',
            'Локальні сповіщення без звуку',
            'Silent local notifications',
          )
        : tr(
            'Звук локальных уведомлений включён',
            'Звук локальних сповіщень увімкнено',
            'Local notification sound enabled',
          );

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF162539),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: FenyvoChatMuteMenu.gold.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile(
            secondary: Icon(
              _silent == true
                  ? Icons.notifications_off_outlined
                  : Icons.notifications_outlined,
              color: FenyvoChatMuteMenu.gold,
            ),
            title: Text(
              title,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
            subtitle: Text(
              subtitle,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            value: _silent == false,
            activeThumbColor: FenyvoChatMuteMenu.gold,
            onChanged: _busy || _silent == null ? null : _change,
          ),
          if (_failed)
            TextButton(
              onPressed: _load,
              child: Text(
                tr('Повторить', 'Повторити', 'Retry'),
                style: const TextStyle(color: FenyvoChatMuteMenu.gold),
              ),
            ),
          if (_busy)
            const LinearProgressIndicator(
              minHeight: 2,
              color: FenyvoChatMuteMenu.gold,
            ),
        ],
      ),
    );
  }
}
