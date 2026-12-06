import 'dart:async';

import 'package:flutter/material.dart';

import '../services/chat_mute_policy.dart';
import '../services/chat_mute_store.dart';
import 'fenyvo_chat_mute_menu.dart';

class FenyvoMuteIndicator extends StatefulWidget {
  const FenyvoMuteIndicator({
    super.key,
    required this.accountId,
    required this.scope,
    required this.chatId,
    required this.isCurrent,
    this.size = 15,
    this.now,
  });

  final String accountId;
  final ChatMuteScope scope;
  final String chatId;
  final bool Function() isCurrent;
  final double size;
  final DateTime Function()? now;

  @override
  State<FenyvoMuteIndicator> createState() => _FenyvoMuteIndicatorState();
}

class _FenyvoMuteIndicatorState extends State<FenyvoMuteIndicator>
    with WidgetsBindingObserver {
  final _store = ChatMuteStore();

  Timer? _expiryTimer;
  int _generation = 0;

  bool _ready = false;
  bool _individualMuted = false;
  bool _globalMuted = false;

  DateTime _now() => widget.now?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addObserver(this);
    ChatMuteStore.changes.addListener(_changed);

    unawaited(_refresh());
  }

  @override
  void didUpdateWidget(covariant FenyvoMuteIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.accountId != widget.accountId ||
        oldWidget.scope != widget.scope ||
        oldWidget.chatId != widget.chatId ||
        oldWidget.isCurrent() != widget.isCurrent()) {
      _ready = false;
      _individualMuted = false;
      _globalMuted = false;

      unawaited(_refresh());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh());
    }
  }

  void _changed() {
    if (mounted) {
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    final generation = ++_generation;

    _expiryTimer?.cancel();
    _expiryTimer = null;

    final account = widget.accountId;
    final scope = widget.scope;
    final chat = widget.chatId;

    bool current() =>
        mounted &&
        generation == _generation &&
        account == widget.accountId &&
        scope == widget.scope &&
        chat == widget.chatId &&
        widget.isCurrent();

    if (account.isEmpty || chat.isEmpty || !current()) {
      if (mounted && _ready) {
        setState(() => _ready = false);
      }
      return;
    }

    try {
      final snapshot = await _store.muteSnapshot(
        accountId: account,
        scope: scope,
        chatId: chat,
      );

      if (!current()) return;

      final now = _now();
      final deadline = snapshot.deadline;

      final individual = ChatMutePolicy.isMuted(deadline, now);

      setState(() {
        _ready = true;
        _individualMuted = individual;
        _globalMuted = snapshot.globalMuted;
      });

      if (individual && deadline != null && deadline > 0) {
        final remaining = deadline - now.millisecondsSinceEpoch;

        _expiryTimer = Timer(
          Duration(milliseconds: remaining > 0 ? remaining : 1),
          () {
            if (current()) {
              unawaited(_refresh());
            }
          },
        );
      }
    } catch (_) {
      if (!current()) return;

      setState(() {
        _ready = false;
        _individualMuted = false;
        _globalMuted = false;
      });
    }
  }

  @override
  void dispose() {
    _generation++;
    _expiryTimer?.cancel();

    ChatMuteStore.changes.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready ||
        !widget.isCurrent() ||
        (!_individualMuted && !_globalMuted)) {
      return const SizedBox.shrink();
    }

    final label = _individualMuted
        ? FenyvoChatMuteMenu.tr(
            'Звук чата отключён',
            'Звук чату вимкнено',
            'Chat muted',
          )
        : FenyvoChatMuteMenu.tr(
            'Общий беззвучный режим',
            'Загальний беззвучний режим',
            'Global silent mode',
          );

    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 6),
      child: Tooltip(
        message: label,
        child: Icon(
          Icons.notifications_off_outlined,
          size: widget.size,
          color: FenyvoChatMuteMenu.gold,
          semanticLabel: label,
        ),
      ),
    );
  }
}
