import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../widgets/fenyvo_mute_indicator.dart';

import '../widgets/fenyvo_global_sound_control.dart';

import '../services/chat_mute_policy.dart';
import '../services/chat_mute_store.dart';
import '../widgets/fenyvo_chat_mute_menu.dart';

import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../services/socket_service.dart';
import '../services/storage_service.dart';
import '../services/incoming_share_service.dart';
import '../services/temporary_chat_hub.dart';
import '../services/temporary_recovery_store.dart';
import '../services/temporary_trust_l10n.dart';
import '../services/app_language_service.dart';
import '../services/temporary_invite_link.dart';
import 'temporary_chat_screen.dart';
import 'chat_screen.dart';
import 'temporary_chat_ui_guard.dart';
import 'temporary_trust_end_navigation.dart';
import '../widgets/enigma_entry_flow.dart';
import '../widgets/enigma_info_dialog.dart';
import '../widgets/enigma_alias_picker.dart';
import '../services/enigma_intro_preference.dart';

/// Restored temporary contact entry point. It never routes messages into
/// permanent chats, and accepts only decrypted messages for its active session.
class TemporaryContactScreen extends StatefulWidget {
  const TemporaryContactScreen({
    super.key,
    this.initialToken,
    this.notificationKind,
  });

  /// Pre-fills an invitation; opening a link never joins without confirmation.
  final String? initialToken;
  final String? notificationKind;

  @override
  State<TemporaryContactScreen> createState() => _TemporaryContactScreenState();
}

class _TemporaryContactScreenState extends State<TemporaryContactScreen> {
  final _tokenController = TextEditingController();
  final _recipientController = TextEditingController();
  String? _foundRecipient;
  MemoryImage? _recipientAvatar;
  DialogRoute<void>? _recipientAvatarRoute;
  void _clearRecipientAvatar() {
    final route = _recipientAvatarRoute;
    _recipientAvatarRoute = null;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final navigator = route.navigator;
        if (navigator != null && navigator.mounted && route.isActive)
          navigator.removeRoute(route);
      });
    }
    final old = _recipientAvatar;
    _recipientAvatar = null;
    if (old != null) unawaited(old.evict());
  }

  Future<void> _previewRecipientAvatar() async {
    final image = _recipientAvatar;
    if (!_live || _busy || image == null || _recipientAvatarRoute != null)
      return;
    final generation = _recipientLookupGeneration;
    final route = DialogRoute<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: const Color(0xFF162539),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (mounted && _live && generation == _recipientLookupGeneration)
                InteractiveViewer(
                  maxScale: 4,
                  child: Image(
                    image: image,
                    fit: BoxFit.contain,
                    errorBuilder: (_, error, stack) =>
                        const Icon(Icons.person_outline),
                  ),
                ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const TemporaryTrustText('Закрыть'),
              ),
            ],
          ),
        ),
      ),
    );
    _recipientAvatarRoute = route;
    try {
      await Navigator.of(context, rootNavigator: true).push(route);
    } finally {
      if (identical(_recipientAvatarRoute, route)) _recipientAvatarRoute = null;
    }
    if (!mounted || !_live || generation != _recipientLookupGeneration)
      unawaited(image.evict());
  }

  String? _directJoinToken;
  String? _v2AutoSession;
  String? _v2AutoRole;
  String? _acceptedGuestToken;
  final Set<String> _autoOpenedV2 = <String>{};
  String? _selectedRecipient;
  final Map<String, DateTime> _acceptedInviteExpiryByRecipient = {};
  final Map<String, String> _pendingInviteTokensByRecipient = {};
  final Map<String, DateTime> _pendingInviteExpiryByRecipient = {};
  bool _recipientSearchBusy = false;
  int _recipientLookupGeneration = 0;
  final _inviteActionKey = GlobalKey();
  final _approvalActionKey = GlobalKey();

  late final String? _owner;
  late final String? _accountId;
  late final int _generation;

  String? _sessionId;
  String? _role;
  String? _createdSessionId;
  String? _createdInviteUrl;
  DateTime? _createdInviteExpiresAt;
  String _status = '';
  bool _busy = false;
  bool _creating = false;
  bool _awaitingJoin = false;
  bool _linkCreated = false;
  bool _closed = false;
  bool _createTab = true;
  bool _enigmaFormRequested = false;
  bool _premiumLinkMode = false;
  bool _openingChat = false;
  bool _navigatingAfterEnd = false;
  bool _restoringGuest = false;
  bool _restoringOnOpen = false;
  String? _recoveryExpectedSessionId;
  int? _recoveryExpectedDeliveryVersion;
  String? _pendingApprovalRequestId;
  String? _pendingApprovalAliasToken;
  int? _pendingApprovalDeliveryVersion;
  int _pendingApprovalProtocolVersion = 1;
  DateTime? _pendingApprovalExpiry;
  int? _approvingDeliveryVersion;
  // Fresh invitations remain legacy until durable delivery UI is ready.
  static const int _freshDeliveryVersion =
      bool.fromEnvironment('FENYVO_ENIGMA_QUEUE_TEST') &&
          String.fromEnvironment('FENYVO_SERVER_URL') == 'wss://fenyvo.com/ws'
      ? 1
      : 0;
  static const bool _enableV2 =
      bool.fromEnvironment('FENYVO_ENIGMA_V2_TEST') &&
      _freshDeliveryVersion == 1;
  int _inviteDurationV2 = 1440;
  int? _chatDurationV2 = 60;

  String _premiumDurationLabel(int value) => switch (value) {
    0 => 'Без срока',
    15 => '15 мин',
    60 => '1 час',
    1440 => '24 часа',
    10080 => '7 дней',
    43200 => '30 дней',
    _ => '$value мин',
  };

  Widget _premiumDurationRow(
    String label,
    int value,
    List<int> options,
    ValueChanged<int> change,
  ) {
    const gold = Color(0xFFD8B36C);
    return Row(
      children: [
        const Icon(Icons.access_time_rounded, color: gold, size: 18),
        const SizedBox(width: 8),
        Expanded(
          child: TemporaryTrustText(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
        ),
        PopupMenuButton<int>(
          enabled: _live && !_busy,
          initialValue: value,
          color: const Color(0xFF162539),
          onSelected: (v) {
            if (mounted && _live && !_busy) change(v);
          },
          itemBuilder: (_) => [
            for (final v in options)
              PopupMenuItem<int>(
                value: v,
                child: TemporaryTrustText(
                  _premiumDurationLabel(v),
                  style: const TextStyle(color: gold),
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TemporaryTrustText(
                  _premiumDurationLabel(value),
                  style: const TextStyle(color: gold, fontSize: 13),
                ),
                const Icon(Icons.keyboard_arrow_down_rounded, color: gold),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _premiumDurationPanel() {
    const gold = Color(0xFFD8B36C);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0xFF162539),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: gold.withValues(alpha: .45)),
      ),
      child: _enableV2
          ? Column(
              children: [
                _premiumDurationRow(
                  'Срок приглашения',
                  _inviteDurationV2,
                  const [60, 1440, 10080, 43200],
                  (v) => setState(() => _inviteDurationV2 = v),
                ),
                Divider(height: 1, color: gold.withValues(alpha: .18)),
                _premiumDurationRow(
                  'Время общения',
                  _chatDurationV2 ?? 0,
                  const [15, 60, 1440, 43200, 0],
                  (v) => setState(() => _chatDurationV2 = v == 0 ? null : v),
                ),
              ],
            )
          : InkWell(
              onTap: _live && !_busy ? _showEnigmaDurationPicker : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Row(
                  children: [
                    const Icon(
                      Icons.access_time_rounded,
                      color: gold,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(child: TemporaryTrustText('Срок действия')),
                    TemporaryTrustText(
                      _selectedDurationMinutes == null
                          ? 'Выбрать'
                          : _premiumDurationLabel(_selectedDurationMinutes!),
                      style: const TextStyle(color: gold),
                    ),
                    const Icon(Icons.keyboard_arrow_down_rounded, color: gold),
                  ],
                ),
              ),
            ),
    );
  }

  String? _approvingRequestId;

  final TemporaryRecoveryStore _recoveryStore = TemporaryRecoveryStore();

  final _durationValueController = TextEditingController(text: '1');
  int _durationUnitMinutes = 60;
  int _durationMinutes = 60;

  int? get _selectedDurationMinutes {
    final raw = _durationValueController.text.trim();
    if (!RegExp(r'^[0-9]{1,5}$').hasMatch(raw)) return null;
    final value = int.tryParse(raw);
    if (value == null || value < 1) return null;
    final minutes = value * _durationUnitMinutes;
    return minutes <= 43200 ? minutes : null;
  }

  Timer? _joinTimeout;
  Timer? _inviteActionsTimer;
  Timer? _enigmaInviteExpiryTimer;
  bool _inviteActionsExpanded = true;

  bool get _live {
    final socket = SocketService.instance;
    return !_closed &&
        TemporaryChatUiGuard.live(
          authenticated: socket.isAuthenticated,
          expectedOwner: _owner,
          activeOwner: socket.currentUser,
          expectedAccountId: _accountId,
          activeAccountId: socket.currentAccountId,
          expectedGeneration: _generation,
          activeGeneration: socket.deviceTransferSessionGeneration,
        );
  }

  @override
  void initState() {
    super.initState();
    AppLanguageService.instance.code.addListener(_languageChanged);
    final socket = SocketService.instance;
    _owner = socket.currentUser;
    _accountId = socket.currentAccountId;
    _generation = socket.deviceTransferSessionGeneration;
    TemporaryChatHub.instance.attach();
    TemporaryChatHub.instance.addListener(_syncClosedDirectInvites);
    socket.addMessageHandler(_handleMessage);
    socket.connectionPhase.addListener(_connectionChanged);
    // Recover a missed request when the owner returns to this screen.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _live) {
        if (!SocketService.instance.requestPendingTemporaryJoins(
              includeV2: _enableV2,
            ) &&
            _enableV2) {
          SocketService.instance.requestPendingTemporaryJoins();
        }
        if (widget.notificationKind != null) {
          SocketService.instance.requestPendingEnigmaInvites();
        }
        unawaited(
          _restoreConfirmedOnOpen()
              .then((_) {
                if (!mounted || !_live) return;
                _notificationRecoveryFinished = true;
                _tryOpenNotificationMessage();
              })
              .catchError((Object _) {
                // Failed secure recovery must not open a conversation.
              }),
        );
      }
    });
    if (!_live) {
      _closed = true;
      _status = 'Для временного контакта требуется активный вход в аккаунт';
    } else if (widget.initialToken != null) {
      _createTab = false;
      final token = TemporaryInviteLink.tokenFromText(widget.initialToken!);
      if (token != null) {
        _tokenController.text = TemporaryInviteLink.urlForToken(token);
        _status = 'Приглашение получено. Нажмите «Подключиться».';
      }
    }
  }

  void _invalidate() {
    _enigmaInviteExpiryTimer?.cancel();
    if (!mounted || _closed) return;
    _joinTimeout?.cancel();
    setState(() {
      _closed = true;
      _busy = false;
      _acceptedGuestToken = null;
      _directJoinToken = null;
      _v2AutoSession = null;
      _v2AutoRole = null;
      _autoOpenedV2.clear();
      _creating = false;
      _awaitingJoin = false;
      _restoringGuest = false;
      _recoveryExpectedSessionId = null;
      _recoveryExpectedDeliveryVersion = null;
      _linkCreated = false;
      _approvingRequestId = null;
      _approvingDeliveryVersion = null;
      _pendingApprovalRequestId = null;
      _pendingApprovalDeliveryVersion = null;
      _sessionId = null;
      _role = null;
      _createdSessionId = null;
      _createdInviteUrl = null;
      _pendingInviteTokensByRecipient.clear();
      _pendingInviteExpiryByRecipient.clear();
      _selectedRecipient = null;
      _clearRecipientAvatar();
      _foundRecipient = null;
      _acceptedInviteExpiryByRecipient.clear();
      _tokenController.clear();
      _status = 'Соединение или аккаунт изменились. Откройте экран заново.';
    });
  }

  String _cancelLabel(String ru, String uk, String en) =>
      TemporaryTrustL10n.languageCode == 'ru'
      ? ru
      : TemporaryTrustL10n.languageCode == 'uk'
      ? uk
      : en;
  Future<void> _cancelOutgoingInvite(String recipient) async {
    if (!_live || _busy) return;
    final key = recipient.toLowerCase();
    final token = _pendingInviteTokensByRecipient[key];
    if (token == null) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          _cancelLabel(
            'Отменить приглашение?',
            'Скасувати запрошення?',
            'Cancel invitation?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(_cancelLabel('Назад', 'Назад', 'Back')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              _cancelLabel(
                'Отменить приглашение',
                'Скасувати запрошення',
                'Cancel invitation',
              ),
            ),
          ),
        ],
      ),
    );
    if (!mounted ||
        !_live ||
        _busy ||
        approved != true ||
        _pendingInviteTokensByRecipient[key] != token)
      return;
    setState(() => _busy = true);
    final ok = await SocketService.instance.cancelEnigmaInvitation(token);
    if (!mounted || !_live) return;
    setState(() {
      _busy = false;
      if (ok) {
        if (_pendingInviteTokensByRecipient[key] == token) {
          _pendingInviteTokensByRecipient.remove(key);
          _pendingInviteExpiryByRecipient.remove(key);
          _acceptedInviteExpiryByRecipient.remove(key);
        }
        if (TemporaryInviteLink.tokenFromText(_createdInviteUrl ?? '') ==
            token) {
          _createdInviteUrl = null;
          _createdInviteExpiresAt = null;
          _linkCreated = false;
        }
      }
      _status = ok
          ? _cancelLabel(
              'Приглашение отменено',
              'Запрошення скасовано',
              'Invitation cancelled',
            )
          : _cancelLabel(
              'Отмена не подтверждена сервером',
              'Скасування не підтверджено сервером',
              'Cancellation not confirmed by server',
            );
    });
    _scheduleEnigmaInviteExpiry();
  }

  void _scheduleEnigmaInviteExpiry() {
    _enigmaInviteExpiryTimer?.cancel();
    if (!_live) return;
    final now = DateTime.now().toUtc();
    _acceptedInviteExpiryByRecipient.removeWhere(
      (_, expiry) => !expiry.isAfter(now),
    );
    if (_acceptedInviteExpiryByRecipient.isEmpty) return;
    final nearest = _acceptedInviteExpiryByRecipient.values.reduce(
      (a, b) => a.isBefore(b) ? a : b,
    );
    final delay = nearest.difference(now);
    _enigmaInviteExpiryTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () {
        if (!mounted || !_live) return;
        setState(() {
          final current = DateTime.now().toUtc();
          _acceptedInviteExpiryByRecipient.removeWhere(
            (_, expiry) => !expiry.isAfter(current),
          );
        });
        _scheduleEnigmaInviteExpiry();
      },
    );
  }

  void _scheduleInviteActionsCollapse() {
    _inviteActionsTimer?.cancel();
    if (!mounted || !_live || _createdInviteUrl == null) return;
    _inviteActionsTimer = Timer(const Duration(seconds: 10), () {
      if (!mounted || !_live || _createdInviteUrl == null) return;
      setState(() => _inviteActionsExpanded = false);
    });
  }

  void _expandInviteActions() {
    _inviteActionsTimer?.cancel();
    if (!mounted || !_live || _createdInviteUrl == null) return;
    setState(() => _inviteActionsExpanded = true);
    _scheduleInviteActionsCollapse();
  }

  void _connectionChanged() {
    if (mounted && !_live) _invalidate();
  }

  void _tryOpenActivatedV2() {
    final id = _v2AutoSession;
    final role = _v2AutoRole;
    if (!mounted ||
        !_live ||
        _openingChat ||
        id == null ||
        role == null ||
        _autoOpenedV2.contains(id) ||
        ModalRoute.of(context)?.isCurrent != true)
      return;
    final hub = TemporaryChatHub.instance;
    final record = hub.find(id);
    if (record == null ||
        record.role != role ||
        record.deliveryProtocolVersion != 2)
      return;
    _autoOpenedV2.add(id);
    final guestToken = _directJoinToken;
    _joinTimeout?.cancel();
    setState(() {
      _v2AutoSession = null;
      _v2AutoRole = null;
      _acceptedGuestToken = null;
      _directJoinToken = null;
      _sessionId = id;
      _role = role;
      _enigmaFormRequested = false;
      _premiumLinkMode = false;
      _createTab = true;
      _busy = false;
      _awaitingJoin = false;
      _approvingRequestId = null;
      _approvingDeliveryVersion = null;
      _pendingApprovalRequestId = null;
      _pendingApprovalDeliveryVersion = null;
      _pendingApprovalExpiry = null;
      _status = '';
      _tokenController.clear();
    });
    _openChat();
    if (guestToken != null) hub.dismissDirectInvite(guestToken);
  }

  bool _notificationRecoveryFinished = false;
  bool _notificationRouteConsumed = false;
  bool _notificationRouteScheduled = false;

  void _tryOpenNotificationMessage() {
    if (widget.notificationKind != 'enigma:message' ||
        !_notificationRecoveryFinished ||
        _notificationRouteConsumed ||
        _notificationRouteScheduled ||
        !mounted ||
        !_live ||
        _busy ||
        _openingChat ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }

    final hub = TemporaryChatHub.instance;
    final record = hub.resolveUniqueUnreadNotificationTarget();
    if (record == null || hub.active.length != 1) return;

    final sessionId = record.sessionId;
    final role = record.role;

    _notificationRouteScheduled = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _notificationRouteScheduled = false;

      if (!mounted ||
          !_live ||
          _busy ||
          _openingChat ||
          _notificationRouteConsumed ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }

      final current = hub.resolveUniqueUnreadNotificationTarget();

      if (current == null ||
          !identical(current, record) ||
          hub.active.length != 1 ||
          current.sessionId != sessionId ||
          current.role != role ||
          hub.find(sessionId) == null) {
        return;
      }

      _openingChat = true;
      _notificationRouteConsumed = true;

      Navigator.of(context)
          .push<void>(
            MaterialPageRoute<void>(
              builder: (_) =>
                  TemporaryChatScreen(sessionId: sessionId, role: role),
            ),
          )
          .whenComplete(() {
            if (mounted) _openingChat = false;
          });
    });

    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _syncClosedDirectInvites() {
    _tryOpenNotificationMessage();
    _tryOpenActivatedV2();
    if (mounted && _live && _enableV2) {
      setState(() {});
    }
    if (!mounted || !_live) return;
    final closed = _pendingInviteTokensByRecipient.entries
        .where(
          (entry) =>
              TemporaryChatHub.instance.wasDirectInviteClosed(entry.value),
        )
        .map((entry) => entry.key)
        .toList(growable: false);
    if (closed.isEmpty) return;
    setState(() {
      for (final recipient in closed) {
        _pendingInviteTokensByRecipient.remove(recipient);
        _pendingInviteExpiryByRecipient.remove(recipient);
        _acceptedInviteExpiryByRecipient.remove(recipient);
      }
      _status = 'Приглашение закрыто. Можно отправить новый запрос.';
    });
    _scheduleEnigmaInviteExpiry();
  }

  void _languageChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _clearRecipientAvatar();
    _enigmaInviteExpiryTimer?.cancel();
    _inviteActionsTimer?.cancel();
    AppLanguageService.instance.code.removeListener(_languageChanged);
    _joinTimeout?.cancel();
    SocketService.instance.connectionPhase.removeListener(_connectionChanged);
    SocketService.instance.removeMessageHandler(_handleMessage);
    TemporaryChatHub.instance.removeListener(_syncClosedDirectInvites);
    _tokenController.dispose();
    _recipientController.dispose();
    _durationValueController.dispose();
    super.dispose();
  }

  void _handleMessage(Map<String, dynamic> message) {
    if (!mounted || _closed) return;
    final type = message['type']?.toString() ?? '';
    if (type == 'disconnected' || type == 'login_success') {
      _invalidate();
      return;
    }
    if (!_live) {
      _invalidate();
      return;
    }
    final raw = message['data'];
    if (raw is! Map) return;
    final data = Map<String, dynamic>.from(raw);

    if (type == 'temporary_contact_ended') {
      final id = data['sessionId']?.toString().trim().toLowerCase() ?? '';
      if (RegExp(r'^[a-f0-9]{48}$').hasMatch(id)) {
        TemporaryChatHub.instance.removeServerEnded(id);
        final account = _accountId;
        if (account != null) {
          unawaited(_recoveryStore.remove(account, id).catchError((_) {}));
        }
        final isCurrentSession = _sessionId?.trim().toLowerCase() == id;
        if (!isCurrentSession) return;
        if (ModalRoute.of(context)?.isCurrent == true && !_navigatingAfterEnd) {
          _navigatingAfterEnd = true;
          TemporaryTrustEndNavigation.toChats(
            context,
            peerEnded: data['reason'] == 'participant_ended',
          );
        } else if (mounted) {
          setState(() => _status = 'Собеседник завершил временный чат');
        }
      }
      return;
    }

    if (type == 'temporary_contact_join_request') {
      _showPendingApproval(data);
      return;
    }

    if (type == 'temporary_contact_pending_list') {
      final requests = data['requests'];
      if (requests is List && requests.isNotEmpty) {
        for (final raw in requests) {
          if (raw is Map) {
            _showPendingApproval(Map<String, dynamic>.from(raw));
            if (_pendingApprovalRequestId != null &&
                _pendingApprovalExpiry?.isAfter(DateTime.now().toUtc()) ==
                    true) {
              break;
            }
          }
        }
      }
      return;
    }

    if (type == 'temporary_contact_join_pending' && _restoringGuest) {
      // A previously approved session must never silently become a new join.
      _joinTimeout?.cancel();
      setState(() {
        _restoringGuest = false;
        _awaitingJoin = false;
        _recoveryExpectedSessionId = null;
        _recoveryExpectedDeliveryVersion = null;
        _busy = false;
        _status = 'Нужно новое подтверждение владельца';
      });
      return;
    }

    if (type == 'temporary_contact_join_pending' &&
        _awaitingJoin &&
        data['deliveryProtocolVersion'] == 2) {
      if (!_enableV2 ||
          data['asyncVersion'] != 1 ||
          data['deliveryVersion'] != 1)
        return;
      _joinTimeout?.cancel();
      setState(() {
        _busy = false;
        _awaitingJoin = false;
        _status = TemporaryTrustL10n.languageCode == 'ru'
            ? 'Приглашение ожидает подтверждения. Вы можете выйти из ENIGMA и вернуться после подтверждения.'
            : 'Invitation pending. You can leave ENIGMA and return after approval.';
      });
      return;
    }

    if (type == 'temporary_contact_join_pending' && _awaitingJoin) {
      if (data['asyncVersion'] != null || data['deliveryProtocolVersion'] == 2)
        return;
      final mode = data.containsKey('deliveryVersion')
          ? data['deliveryVersion']
          : 0;
      if (mode is! int || mode != _freshDeliveryVersion) return;
      _joinTimeout?.cancel();
      _joinTimeout = Timer(const Duration(seconds: 100), () {
        if (!mounted || !_awaitingJoin) return;
        if (!_live) {
          _invalidate();
          return;
        }
        setState(() {
          _awaitingJoin = false;
          _busy = false;
          _status = 'Подтверждение владельца не получено. Попробуйте снова.';
        });
      });
      setState(() => _status = 'Ожидаем подтверждения владельца...');
      return;
    }

    if (type == 'temporary_contact_join_decision_result') {
      if (data['success'] == false) {
        setState(() {
          _approvingRequestId = null;
          _approvingDeliveryVersion = null;
          _status = data['reason']?.toString() ?? 'Не удалось подтвердить вход';
        });
      }
      // After a denial (or expired request), refresh pending approvals.
      if (!SocketService.instance.requestPendingTemporaryJoins(
            includeV2: _enableV2,
          ) &&
          _enableV2) {
        SocketService.instance.requestPendingTemporaryJoins();
      }
      return;
    }

    if (type == 'enigma_v2_activation_required' && _enableV2) {
      final id = data['sessionId'];
      final role = data['role'];
      final consent = data['consentId'];
      if (id is! String ||
          role is! String ||
          consent is! String ||
          !TemporaryChatUiGuard.validSession(id, role) ||
          data['deliveryProtocolVersion'] != 2 ||
          data['asyncVersion'] != 1 ||
          _autoOpenedV2.contains(id))
        return;
      final matches = role == 'owner'
          ? consent == _approvingRequestId
          : consent == _acceptedGuestToken;
      if (!matches) return;
      _v2AutoSession = id;
      _v2AutoRole = role;
      _tryOpenActivatedV2();
      return;
    }

    if (type == 'temporary_contact_joined') {
      if (data['success'] == false) {
        if (!_awaitingJoin && !_creating) return;
        _joinTimeout?.cancel();
        setState(() {
          _busy = false;
          _awaitingJoin = false;
          _restoringGuest = false;
          _recoveryExpectedSessionId = null;
          _recoveryExpectedDeliveryVersion = null;
          _status = data['reason']?.toString() ?? 'Ошибка подключения';
        });
        return;
      }
      final sessionId =
          data['sessionId']?.toString().trim().toLowerCase() ?? '';
      final role = data['role']?.toString().trim().toLowerCase() ?? '';
      if (!TemporaryChatUiGuard.validSession(sessionId, role)) return;
      final deliveryVersion = data.containsKey('deliveryVersion')
          ? data['deliveryVersion']
          : 0;
      if (deliveryVersion is! int ||
          (deliveryVersion != 0 && deliveryVersion != 1))
        return;
      if (_restoringGuest &&
          (role != 'guest' ||
              sessionId != _recoveryExpectedSessionId ||
              deliveryVersion != _recoveryExpectedDeliveryVersion)) {
        return; // Never let a different session satisfy recovery.
      }
      if (role == 'owner' &&
          _approvingRequestId != null &&
          (data['requestId']?.toString() != _approvingRequestId ||
              deliveryVersion != _approvingDeliveryVersion))
        return;
      if (role == 'guest' &&
          _awaitingJoin &&
          !_restoringGuest &&
          deliveryVersion != _freshDeliveryVersion)
        return;
      if (_sessionId != null && _sessionId != sessionId && !_awaitingJoin) {
        return;
      }
      if (!_awaitingJoin &&
          !_creating &&
          !_linkCreated &&
          _approvingRequestId == null &&
          _sessionId != sessionId) {
        return;
      }
      if (_createdSessionId != null &&
          !_awaitingJoin &&
          sessionId != _createdSessionId) {
        return;
      }
      final expiresAt = DateTime.tryParse(data['expiresAt']?.toString() ?? '');
      if (expiresAt == null || !expiresAt.isAfter(DateTime.now())) return;
      TemporaryChatHub.instance.register(
        sessionId: sessionId,
        role: role,
        expiresAt: expiresAt,
      );
      // Only this authenticated, server-confirmed event may persist recovery
      // metadata. A guest must have the original token; owners never store it.
      final recoveryAccount = _accountId;
      final recoveryGuestToken = role == 'guest'
          ? TemporaryInviteLink.tokenFromText(
              _directJoinToken ?? _tokenController.text,
            )
          : null;
      if (recoveryAccount != null &&
          recoveryAccount.isNotEmpty &&
          (role == 'owner' || recoveryGuestToken != null)) {
        unawaited(
          _saveConfirmedRecovery(
            accountId: recoveryAccount,
            sessionId: sessionId,
            role: role,
            expiresAt: expiresAt,
            guestToken: recoveryGuestToken,
            deliveryVersion: deliveryVersion,
          ),
        );
      }
      _joinTimeout?.cancel();
      setState(() {
        _sessionId = sessionId;
        _role = role;
        _busy = false;
        _enigmaFormRequested = false;
        _premiumLinkMode = false;
        _createTab = true;
        _awaitingJoin = false;
        _restoringGuest = false;
        _recoveryExpectedSessionId = null;
        _recoveryExpectedDeliveryVersion = null;
        _approvingRequestId = null;
        _approvingDeliveryVersion = null;
        _status = 'Временный контакт подключён';
      });
      // The entry screen must never compete with the single E2EE chat.
      _openChat();
      return;
    }

    // Decrypted temporary messages are rendered only by TemporaryChatScreen.
  }

  /// Save only after a server-confirmed join. The saved record is NOT a
  /// permission to display or send messages after process restart: the server
  /// must re-authorize the session on a fresh authenticated connection.
  Future<void> _saveConfirmedRecovery({
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime expiresAt,
    String? guestToken,
    required int deliveryVersion,
  }) async {
    try {
      final entry = TemporaryRecoveryEntry(
        sessionId: sessionId,
        role: role,
        expiresAt: expiresAt,
        invitationToken: role == 'guest' ? guestToken : null,
        deliveryVersion: deliveryVersion,
      );
      if (!entry.validAt(DateTime.now().toUtc())) return;
      await _recoveryStore.upsert(accountId, entry);
    } catch (_) {
      // Storage errors must never downgrade server approval or E2EE rules.
      // This device simply will not have a recoverable local entry.
    }
  }

  /// Owner recovery requires BOTH previously stored local account metadata
  /// and a fresh server listing, followed by a successful Signal bundle
  /// publication on this authenticated socket. No invitation tokens are read.
  Future<void> _restoreConfirmedOnOpen() async {
    final account = _accountId;
    if (!_live || account == null || _busy || _restoringOnOpen) return;
    _restoringOnOpen = true;
    try {
      final local = await _recoveryStore
          .read(account)
          .catchError((_) => <TemporaryRecoveryEntry>[]);
      if (!mounted || !_live || _accountId != account || _busy) return;
      const enableV2 = bool.fromEnvironment('FENYVO_ENIGMA_V2_TEST');
      if (enableV2 &&
          local.any((entry) => entry.deliveryProtocolVersion == 2)) {
        final v2Server = await SocketService.instance
            .fetchConfirmedTemporarySessions(includeV2: true);
        if (!mounted || !_live || _accountId != account || _busy) return;
        if (v2Server != null) {
          final confirmed = TemporaryRecoveryCodec.confirmedV2(
            local,
            v2Server,
            DateTime.now().toUtc(),
          );
          for (final entry in confirmed) {
            if (!mounted || !_live || _accountId != account || _busy) return;
            await TemporaryChatHub.instance.restoreConfirmedV2(entry);
          }
        }
        if (!mounted || !_live || _accountId != account || _busy) return;
      }
      final server = await SocketService.instance
          .fetchConfirmedTemporarySessions();
      if (!mounted ||
          !_live ||
          _accountId != account ||
          _busy ||
          server == null)
        return; // Never restore on a legacy/unknown server.
      // Absence from a bounded list is NOT authorization to delete.
      final candidates = local
          .where(
            (entry) =>
                entry.deliveryProtocolVersion == 1 &&
                entry.deliveryVersion == 1 &&
                !server.any((item) => item['sessionId'] == entry.sessionId),
          )
          .toList();
      final revoked = <String>{};
      for (final entry in candidates) {
        if (!mounted || !_live || _accountId != account || _busy) return;
        final confirmed = await SocketService.instance
            .confirmsTemporaryQueueRevocation(entry.sessionId, account);
        if (!mounted || !_live || _accountId != account || _busy) return;
        if (!confirmed) continue;
        revoked.add(entry.sessionId);
        try {
          await _recoveryStore.purgeRevokedQueued(account, entry);
        } catch (_) {
          // Retain recovery metadata on storage failure for a later retry.
        }
        if (!mounted || !_live || _accountId != account || _busy) return;
        TemporaryChatHub.instance.removeServerEnded(entry.sessionId);
      }
      final remaining = local
          .where((entry) => !revoked.contains(entry.sessionId))
          .toList();
      final owners = TemporaryRecoveryCodec.confirmedOwners(
        remaining,
        server,
        DateTime.now().toUtc(),
      );
      for (final owner in owners) {
        if (!mounted || !_live || _accountId != account || _busy) return;
        if (TemporaryChatHub.instance.find(owner.sessionId) != null) continue;
        final activated = await SocketService.instance
            .activateConfirmedTemporaryOwner(
              owner.sessionId,
              deliveryVersion: owner.deliveryVersion,
            );
        if (!mounted || !_live || _accountId != account || _busy) return;
        if (activated) {
          TemporaryChatHub.instance.register(
            sessionId: owner.sessionId,
            role: 'owner',
            expiresAt: owner.expiresAt,
          );
        }
      }
      // Do not skip guest recovery when an unrelated owner chat is active.
      await _restorePreviouslyApprovedGuest(local: remaining, server: server);
    } finally {
      _restoringOnOpen = false;
    }
  }

  /// A stored invitation token alone is not authorization. Both the local
  /// secure metadata and a fresh authenticated server list must match.
  /// Before rejoining, require the original local Signal identity and ratchet.
  Future<void> _restorePreviouslyApprovedGuest({
    required List<TemporaryRecoveryEntry> local,
    required List<Map<String, dynamic>> server,
  }) async {
    final account = _accountId;
    if (!_live || _busy || _restoringGuest || account == null) return;
    final activeIds = TemporaryChatHub.instance.active
        .map((record) => record.sessionId)
        .toSet();
    final candidate = TemporaryRecoveryCodec.confirmedGuest(
      local,
      server,
      activeIds,
      DateTime.now().toUtc(),
    );
    if (candidate == null) return;
    final token = candidate.invitationToken!;
    final hasSignal = await SocketService.instance
        .hasPersistedTemporaryGuestRecoveryState(
          candidate.sessionId,
          deliveryVersion: candidate.deliveryVersion,
        );
    if (!mounted || !_live || _accountId != account || _busy) return;
    if (!hasSignal) {
      setState(
        () => _status = 'Прежние ключи защищённого чата недоступны. Восстановление остановлено.',
      );
      return;
    }
    setState(() {
      _restoringGuest = true;
      _awaitingJoin = true;
      _busy = true;
      _createTab = false;
      _recoveryExpectedSessionId = candidate.sessionId;
      _recoveryExpectedDeliveryVersion = candidate.deliveryVersion;
      _tokenController.text = TemporaryInviteLink.urlForToken(token);
      _status = 'Проверяем прежний временный чат на сервере...';
    });
    final sent = await SocketService.instance.joinTemporaryContactSecurely(
      token,
      deliveryVersion: candidate.deliveryVersion,
    );
    if (!mounted || !_restoringGuest) return;
    if (!_live || !sent) {
      setState(() {
        _restoringGuest = false;
        _awaitingJoin = false;
        _recoveryExpectedSessionId = null;
        _recoveryExpectedDeliveryVersion = null;
        _busy = false;
        _status = 'Восстановление не подтверждено сервером';
      });
      return;
    }
    _joinTimeout?.cancel();
    _joinTimeout = Timer(const Duration(seconds: 12), () {
      if (!mounted || !_restoringGuest) return;
      setState(() {
        _restoringGuest = false;
        _awaitingJoin = false;
        _recoveryExpectedSessionId = null;
        _recoveryExpectedDeliveryVersion = null;
        _busy = false;
        _status = 'Сервер не подтвердил восстановление чата';
      });
    });
  }

  void _showPendingApproval(Map<String, dynamic> data) {
    if (!_live || !mounted) return;
    final requestId = data['requestId']?.toString().trim() ?? '';
    final token = data['token']?.toString().trim() ?? '';
    final expiresAt = DateTime.tryParse(data['expiresAt']?.toString() ?? '');
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(requestId) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(token) ||
        expiresAt == null ||
        !expiresAt.isAfter(DateTime.now()))
      return;
    final deliveryVersion = data.containsKey('deliveryVersion')
        ? data['deliveryVersion']
        : 0;
    if (deliveryVersion is! int ||
        (deliveryVersion != 0 && deliveryVersion != 1))
      return;
    final protocol = data['deliveryProtocolVersion'] ?? 1;
    if (protocol != 1 && protocol != 2) return;
    if (protocol == 2 &&
        (!_enableV2 || deliveryVersion != 1 || data['asyncVersion'] != 1))
      return;
    if (protocol == 1 && data['asyncVersion'] != null) return;

    // Do not replace an approval while the user is deciding.
    if (_busy || _approvingRequestId != null) return;

    final displayedExpiry = _pendingApprovalExpiry;
    if (_pendingApprovalRequestId != null &&
        displayedExpiry != null &&
        displayedExpiry.isAfter(DateTime.now().toUtc())) {
      return;
    }
    // The server has already bound this request to the authenticated owner.
    // The creator screen may have been closed since the link was shared.
    setState(() {
      _createTab = true;
      _pendingApprovalRequestId = requestId;
      _pendingApprovalAliasToken = protocol == 2 ? token : null;
      if (protocol == 2) {
        final matched = _pendingInviteTokensByRecipient.entries
            .where((e) => e.value == token)
            .map((e) => e.key)
            .toList();
        for (final recipient in matched) {
          _acceptedInviteExpiryByRecipient.remove(recipient);
          _pendingInviteExpiryByRecipient.remove(recipient);
          _pendingInviteTokensByRecipient.remove(recipient);
        }
        if (TemporaryInviteLink.tokenFromText(_createdInviteUrl ?? '') ==
            token) {
          _createdInviteUrl = null;
          _createdInviteExpiresAt = null;
          _linkCreated = false;
        }
      }
      _pendingApprovalDeliveryVersion = deliveryVersion;
      _pendingApprovalProtocolVersion = protocol as int;
      _pendingApprovalExpiry = expiresAt.toUtc();
      _status = 'Новый собеседник ожидает разрешения на вход';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_live || _pendingApprovalRequestId == null) return;
      final target = _approvalActionKey.currentContext;
      if (target != null) {
        Scrollable.ensureVisible(
          target,
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
          alignment: 0.45,
        );
      }
    });
  }

  Future<void> _lookupEnigmaRecipient() async {
    if (!_live || _busy || _recipientSearchBusy) return;
    final query = _recipientController.text.trim();
    final generation = ++_recipientLookupGeneration;
    if (query.isEmpty) return;
    setState(() {
      _recipientSearchBusy = true;
      _clearRecipientAvatar();
      _foundRecipient = null;
      _selectedRecipient = null;
      _status = 'Ищем пользователя...';
    });
    Map<String, dynamic>? result;
    try {
      result = await SocketService.instance.lookupEnigmaNickname(query);
    } finally {
      if (mounted && _live) setState(() => _recipientSearchBusy = false);
    }
    if (generation != _recipientLookupGeneration ||
        !mounted ||
        !_live ||
        _recipientController.text.trim() != query)
      return;
    final nickname = result?['nickname']?.toString();
    setState(() {
      _foundRecipient = result?['found'] == true ? nickname : null;
      _clearRecipientAvatar();
      final rawAvatar = result?['avatar'];
      if (_foundRecipient != null &&
          rawAvatar is String &&
          rawAvatar.isNotEmpty &&
          rawAvatar.length <= 699052) {
        try {
          final bytes = base64Decode(rawAvatar);
          if (bytes.isNotEmpty && bytes.length <= 524288)
            _recipientAvatar = MemoryImage(bytes);
        } catch (_) {}
      }
      _status = _foundRecipient != null
          ? 'Выберите пользователя'
          : result == null
          ? 'Нет ответа сервера'
          : result['limited'] == true
          ? 'Повторите поиск через несколько секунд'
          : 'Пользователь не найден';
    });
  }

  Future<void> _inviteByNickname() async {
    if (!_live || _busy) return;
    final recipient = _selectedRecipient;
    if (recipient == null ||
        recipient.toLowerCase() !=
            _recipientController.text.trim().toLowerCase()) {
      setState(() => _status = 'Сначала выберите найденного пользователя');
      return;
    }
    if (recipient.isEmpty ||
        recipient.length > 128 ||
        recipient.contains(RegExp(r'[\x00-\x1f]')) ||
        recipient.toLowerCase() == (_owner?.trim().toLowerCase() ?? '')) {
      setState(() => _status = 'Проверьте ник получателя');
      return;
    }
    if (_acceptedInviteExpiryByRecipient[recipient.toLowerCase()]?.isAfter(
          DateTime.now().toUtc(),
        ) ==
        true) {
      setState(() => _status = 'Приглашение уже отправлено. Ожидаем ответа.');
      return;
    }
    String? token;
    final pendingValid =
        _pendingInviteTokensByRecipient[recipient.toLowerCase()] != null &&
        _pendingInviteExpiryByRecipient[recipient.toLowerCase()]?.isAfter(
              DateTime.now().toUtc(),
            ) ==
            true;
    if (pendingValid) {
      token = _pendingInviteTokensByRecipient[recipient.toLowerCase()];
    } else {
      await _create();
      if (!mounted || !_live || _busy) return;
      if (_selectedRecipient != recipient ||
          _recipientController.text.trim().toLowerCase() !=
              recipient.toLowerCase())
        return;
      final link = _createdInviteUrl;
      final expires = _createdInviteExpiresAt;
      if (link == null ||
          expires == null ||
          !expires.isAfter(DateTime.now().toUtc()))
        return;
      token = TemporaryInviteLink.tokenFromText(link);
      if (token == null) return;
      _pendingInviteTokensByRecipient[recipient.toLowerCase()] = token;
      _pendingInviteExpiryByRecipient[recipient.toLowerCase()] = expires;
    }
    if (token == null) return;

    setState(() {
      _busy = true;
      _status = 'Отправляем приглашение...';
    });
    Map<String, dynamic>? response;
    try {
      response = await SocketService.instance.sendEnigmaDirectInvite(
        recipient: recipient,
        token: token,
      );
    } finally {
      if (mounted && _live) {
        setState(() => _busy = false);
      }
    }
    if (!mounted || !_live) return;
    final accepted = response?['accepted'] == true;
    final code = response?['code']?.toString() ?? '';
    final replayed = response?['replayed'] == true;
    final rawRetry = response?['retryAfterSeconds'];
    final retry = rawRetry is num ? rawRetry.toInt().clamp(1, 3600) : 60;
    setState(() {
      if (accepted &&
          _pendingInviteExpiryByRecipient[recipient.toLowerCase()] != null) {
        _acceptedInviteExpiryByRecipient[recipient.toLowerCase()] =
            _pendingInviteExpiryByRecipient[recipient.toLowerCase()]!;
      }
      _status = replayed
          ? 'Это приглашение уже зарегистрировано. Новое уведомление не отправлено.'
          : accepted
          ? 'Приглашение принято сервером. Ожидаем ответа собеседника.'
          : code == 'already_pending'
          ? 'Приглашение этому пользователю уже ожидает ответа.'
          : code == 'rate_limited'
          ? 'Повторите отправку через $retry сек.'
          : code == 'storage_failure'
          ? 'Сервер не смог сохранить приглашение. Попробуйте позже.'
          : response == null
          ? 'Нет подтверждения сервера. Статус доставки неизвестен.'
          : 'Приглашение не отправлено. Проверьте данные и попробуйте позже.';
    });
    if (accepted) _scheduleEnigmaInviteExpiry();
  }

  // ignore: unused_element
  Future<void> _shareExistingOrCreate() async {
    if (!_live || _busy) return;
    if (_createdInviteUrl != null &&
        _createdInviteExpiresAt?.isAfter(DateTime.now().toUtc()) == true) {
      await _shareInvite();
      return;
    }
    await _create();
    if (!mounted || !_live || _busy || _createdInviteUrl == null) return;
    await _shareInvite();
  }

  Future<void> _create() async {
    if (!_live || _busy) return;
    if (_restoringGuest) return;
    // Duration selection is inline.
    if (!mounted || !_live || _busy) return;
    final chosenDuration = _enableV2
        ? _inviteDurationV2
        : _selectedDurationMinutes;
    if (chosenDuration == null) {
      setState(() => _status = 'Укажите целый срок от 1 минуты до 30 дней');
      return;
    }
    String? invitationAlias;
    if (_enableV2) {
      invitationAlias = await showEnigmaAliasPicker(context);
      if (invitationAlias == null || !mounted || !_live || _busy) return;
    }
    _durationMinutes = chosenDuration;
    final requestedAt = DateTime.now().toUtc();
    setState(() {
      _busy = true;
      _creating = true;
      _sessionId = null;
      _role = null;
      _createdSessionId = null;
      _createdInviteUrl = null;
      _linkCreated = false;
      _approvingRequestId = null;
      _approvingDeliveryVersion = null;
      _pendingApprovalRequestId = null;
      _pendingApprovalDeliveryVersion = null;
      _status = '';
    });
    final result = await SocketService.instance.createTemporaryContact(
      durationMinutes: _durationMinutes,
      deliveryProtocolVersion: _enableV2 ? 2 : 1,
      inviteDurationMinutes: _inviteDurationV2,
      chatDurationMinutes: _chatDurationV2,
      deliveryVersion: _freshDeliveryVersion,
      allowMessages: true,
      allowCalls: false,
      allowFiles: false,
    );
    if (!mounted) return;
    if (!_live) {
      _invalidate();
      return;
    }
    if (result == null || result['success'] != true) {
      setState(() {
        _busy = false;
        _creating = false;
        _status =
            result?['reason']?.toString() ??
            'Не удалось создать временный контакт';
      });
      return;
    }
    // Old production silently changes unsupported durations to one hour.
    // Never present such a link as if it had the user-selected expiry.
    final confirmedExpiry = DateTime.tryParse(
      result[_enableV2 ? 'inviteExpiresAt' : 'expiresAt']?.toString() ?? '',
    )?.toUtc();
    final minimum = requestedAt
        .add(Duration(minutes: chosenDuration))
        .subtract(const Duration(seconds: 10));
    final maximum = DateTime.now()
        .toUtc()
        .add(Duration(minutes: chosenDuration))
        .add(const Duration(seconds: 10));
    if (confirmedExpiry == null ||
        confirmedExpiry.isBefore(minimum) ||
        confirmedExpiry.isAfter(maximum)) {
      setState(() {
        _busy = false;
        _creating = false;
        _status =
            'Сервер не подтвердил выбранный срок. '
            'Ссылка не показана; не отправляйте её. '
            'Требуется обновление сервера Trust.';
      });
      return;
    }
    final link = result['link']?.toString().trim() ?? '';
    final token = result['token']?.toString().trim() ?? '';
    final inviteToken =
        TemporaryInviteLink.tokenFromText(link) ??
        TemporaryInviteLink.tokenFromText(token);
    if (inviteToken == null) {
      setState(() {
        _busy = false;
        _creating = false;
        _status = 'Сервер вернул некорректную временную ссылку';
      });
      return;
    }
    if (_enableV2 && invitationAlias != null) {
      try {
        await _recoveryStore.saveOwnerInvitationAlias(
          accountId: _accountId!,
          token: inviteToken,
          expiresAt: confirmedExpiry,
          alias: invitationAlias,
          isCurrent: () => mounted && _live,
        );
      } catch (_) {
        if (mounted && _live)
          setState(() {
            _busy = false;
            _creating = false;
            _status = 'Не удалось создать временный контакт';
          });
        return;
      }
      if (!mounted || !_live) return;
    }
    final createdId =
        result['sessionId']?.toString().trim().toLowerCase() ?? '';
    setState(() {
      _busy = false;
      _creating = false;
      _linkCreated = true;
      _createdInviteUrl = TemporaryInviteLink.urlForToken(inviteToken);
      _createdInviteExpiresAt = confirmedExpiry;
      _createdSessionId = TemporaryChatUiGuard.validSession(createdId, 'owner')
          ? createdId
          : null;
      _status = 'Временная ссылка создана';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_live || _createdInviteUrl == null) return;
      final target = _inviteActionKey.currentContext;
      if (target != null) {
        Scrollable.ensureVisible(
          target,
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeOutCubic,
          alignment: 0.65,
        );
      }
    });
  }

  Future<void> _decideJoin(bool approved) async {
    final requestId = _pendingApprovalRequestId;
    final deliveryVersion = _pendingApprovalDeliveryVersion;
    if (requestId == null || deliveryVersion == null || !_live || _busy) return;
    final protocol = _pendingApprovalProtocolVersion;
    final expiry = _pendingApprovalExpiry;
    if (protocol == 2 &&
        (expiry == null || !expiry.isAfter(DateTime.now().toUtc())))
      return;
    String? localAlias;
    final selectedAliasToken = _pendingApprovalAliasToken;
    if (protocol == 2 && approved) {
      final aliasToken = _pendingApprovalAliasToken;
      final account = _accountId;
      try {
        if (aliasToken != null && account != null)
          localAlias = await _recoveryStore.ownerInvitationAlias(
            account,
            aliasToken,
          );
      } catch (_) {
        return;
      }
      if (!mounted ||
          !_live ||
          _pendingApprovalRequestId != requestId ||
          _pendingApprovalAliasToken != aliasToken)
        return;
      localAlias ??= await showEnigmaAliasPicker(context);
      if (localAlias == null ||
          !mounted ||
          !_live ||
          _busy ||
          _pendingApprovalRequestId != requestId)
        return;
    }
    setState(() => _busy = true);
    bool sent = false;
    try {
      if (protocol == 2 && approved) _approvingRequestId = requestId;
      sent = protocol == 2
          ? await SocketService.instance.decideEnigmaV2WithConsent(
              requestId: requestId,
              approved: approved,
              inviteExpiresAt: expiry!,
              localAlias: localAlias,
              ownerInviteToken: approved ? selectedAliasToken : null,
            )
          : SocketService.instance.decideTemporaryContactJoin(
              requestId,
              approved,
              deliveryVersion: deliveryVersion,
            );
    } finally {
      if (mounted && _live) setState(() => _busy = false);
    }
    if (!mounted || !_live || _pendingApprovalRequestId != requestId) return;
    if (!sent) {
      _approvingRequestId = null;
      setState(() => _status = 'Не удалось отправить решение');
      return;
    }
    TemporaryChatHub.instance.clearPending();
    setState(() {
      _pendingApprovalRequestId = null;
      _pendingApprovalAliasToken = null;
      _pendingApprovalDeliveryVersion = null;
      _approvingRequestId = approved ? requestId : null;
      _approvingDeliveryVersion = approved ? deliveryVersion : null;
      _status = approved
          ? 'Подтверждаем подключение...'
          : 'Запрос на подключение отклонён';
    });
  }

  Future<void> _join({String? directToken}) async {
    if (!_live || _busy) return;
    final value = TemporaryInviteLink.tokenFromText(
      directToken ?? _tokenController.text,
    );
    if (value == null) {
      setState(() => _status = 'Некорректная временная ссылка или токен');
      return;
    }
    setState(() {
      _busy = true;
      _awaitingJoin = true;
      _directJoinToken = directToken;
      _status = 'Подключение...';
    });
    final socket = SocketService.instance;
    var sent = false;
    if (_enableV2) {
      final resolved = await socket.resolveEnigmaInvitation(value);
      if (!mounted || !_live) return;
      if (resolved != null &&
          TemporaryInviteLink.tokenFromText(
                directToken ?? _tokenController.text,
              ) ==
              value) {
        final protocol = resolved['deliveryProtocolVersion'] ?? 1;
        if (protocol == 2) {
          final expiry = DateTime.tryParse(
            resolved['inviteExpiresAt']?.toString() ?? '',
          );
          if (expiry != null && expiry.isAfter(DateTime.now().toUtc())) {
            final localAlias = await showEnigmaAliasPicker(context);
            if (!mounted || !_live) return;
            if (localAlias == null ||
                TemporaryInviteLink.tokenFromText(
                      directToken ?? _tokenController.text,
                    ) !=
                    value) {
              setState(() {
                _busy = false;
                _awaitingJoin = false;
                _directJoinToken = null;
              });
              return;
            }
            _acceptedGuestToken = value;
            sent = await socket.joinEnigmaV2WithConsent(
              token: value,
              inviteExpiresAt: expiry.toUtc(),
              localAlias: localAlias,
            );
          }
        } else if (protocol == 1) {
          sent = await socket.joinTemporaryContactSecurely(
            value,
            deliveryVersion: _freshDeliveryVersion,
          );
        }
      }
    } else {
      sent = await socket.joinTemporaryContactSecurely(
        value,
        deliveryVersion: _freshDeliveryVersion,
      );
    }
    if (!mounted) return;
    if (!_live) {
      _invalidate();
      return;
    }
    if (!sent) {
      _acceptedGuestToken = null;
      _directJoinToken = null;
      setState(() {
        _busy = false;
        _awaitingJoin = false;
        _status =
            'Безопасное подключение недоступно. Проверьте версию сервера.';
      });
      return;
    }
    _joinTimeout?.cancel();
    _joinTimeout = Timer(const Duration(seconds: 12), () {
      if (!mounted || !_awaitingJoin) return;
      if (!_live) {
        _invalidate();
        return;
      }
      setState(() {
        _awaitingJoin = false;
        _busy = false;
        _status = 'Сервер не ответил на запрос подключения';
      });
    });
  }

  Future<void> _showEnigmaGlobalSound() async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        mounted &&
        _live &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation;

    if (account == null || account.isEmpty || _busy || !current()) {
      return;
    }

    await showDialog<void>(
      context: context,
      barrierColor: Colors.black54,
      builder: (dialogContext) => Dialog(
        alignment: Alignment.center,
        backgroundColor: const Color(0xFF101E34),
        insetPadding: const EdgeInsets.all(20),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: const BorderSide(color: Color(0xFFD8B36C)),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.notifications_outlined,
                    color: Color(0xFFD8B36C),
                    size: 32,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    FenyvoChatMuteMenu.tr(
                      'Звук ENIGMA',
                      'Звук ENIGMA',
                      'ENIGMA sound',
                    ),
                    style: const TextStyle(
                      color: Color(0xFFD8B36C),
                      fontSize: 21,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 18),
                  FenyvoGlobalSoundControl(
                    accountId: account,
                    enigma: true,
                    isCurrent: current,
                  ),
                  const SizedBox(height: 12),
                  TextButton(
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    child: Text(
                      FenyvoChatMuteMenu.tr('Закрыть', 'Закрити', 'Close'),
                      style: const TextStyle(color: Color(0xFFD8B36C)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (current()) setState(() {});
  }

  Widget _enigmaMuteIndicator(String sessionId) {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;
    final hub = TemporaryChatHub.instance;
    final record = hub.find(sessionId);

    bool current() =>
        mounted &&
        _live &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        record != null &&
        identical(hub.find(sessionId), record) &&
        record.activeAt(DateTime.now());

    if (account == null || account.isEmpty || sessionId.isEmpty || !current()) {
      return const SizedBox.shrink();
    }

    return FenyvoMuteIndicator(
      key: ValueKey((account, generation, sessionId)),
      accountId: account,
      scope: ChatMuteScope.enigma,
      chatId: sessionId,
      isCurrent: current,
    );
  }

  Future<void> _showEnigmaSessionOptions(String sessionId) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;
    final hub = TemporaryChatHub.instance;
    final record = hub.find(sessionId);

    bool current() =>
        mounted &&
        _live &&
        !_busy &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        record != null &&
        identical(hub.find(sessionId), record) &&
        record.activeAt(DateTime.now());

    if (account == null || account.isEmpty || sessionId.isEmpty || !current()) {
      return;
    }

    bool? muted;

    try {
      muted = await ChatMuteStore().isMuted(
        accountId: account,
        scope: ChatMuteScope.enigma,
        chatId: sessionId,
        now: DateTime.now(),
      );
    } catch (_) {
      // Preserve the existing end action if preferences fail.
    }

    if (!current()) return;

    final action = await showDialog<String>(
      context: context,
      barrierColor: Colors.black54,
      builder: (dialogContext) => Dialog(
        alignment: Alignment.center,
        backgroundColor: const Color(0xFF101E34),
        insetPadding: const EdgeInsets.all(20),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: const BorderSide(color: Color(0xFFD8B36C)),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.shield_outlined,
                    color: Color(0xFFD8B36C),
                    size: 36,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'FENYVO ENIGMA',
                    style: TextStyle(
                      color: Color(0xFFD8B36C),
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    FenyvoChatMuteMenu.tr(
                      'Управление чатом',
                      'Керування чатом',
                      'Chat controls',
                    ),
                    style: const TextStyle(color: Colors.white70),
                  ),
                  const SizedBox(height: 16),
                  const Divider(color: Color(0x554D6380)),
                  if (muted != null)
                    ListTile(
                      leading: Icon(
                        muted == true
                            ? Icons.notifications_active_outlined
                            : Icons.notifications_off_outlined,
                        color: const Color(0xFFD8B36C),
                      ),
                      title: Text(
                        FenyvoChatMuteMenu.muteLabel(muted == true),
                        style: const TextStyle(color: Colors.white),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        color: Color(0xFFD8B36C),
                      ),
                      onTap: () => Navigator.pop(dialogContext, 'mute'),
                    ),
                  ListTile(
                    leading: const Icon(
                      Icons.lock_outline,
                      color: Color(0xFFD8B36C),
                    ),
                    title: Text(
                      FenyvoChatMuteMenu.tr(
                        'Завершить чат для обоих',
                        'Завершити чат для обох',
                        'End chat for both',
                      ),
                      style: const TextStyle(color: Colors.white),
                    ),
                    onTap: () => Navigator.pop(dialogContext, 'end'),
                  ),
                  const Divider(color: Color(0x554D6380)),
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(
                      FenyvoChatMuteMenu.tr('Отмена', 'Скасувати', 'Cancel'),
                      style: const TextStyle(color: Color(0xFFD8B36C)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (!current()) return;

    if (action == 'mute') {
      await _manageEnigmaSessionMute(sessionId);
    } else if (action == 'end') {
      await _endConfirmedChat(sessionId);
    }
  }

  Future<void> _manageEnigmaSessionMute(String sessionId) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;
    final hub = TemporaryChatHub.instance;
    final record = hub.find(sessionId);

    bool current() =>
        mounted &&
        _live &&
        !_busy &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        record != null &&
        identical(hub.find(sessionId), record) &&
        record.activeAt(DateTime.now());

    if (account == null || account.isEmpty || sessionId.isEmpty || !current()) {
      return;
    }

    final changed = await FenyvoChatMuteMenu.manage(
      context: context,
      accountId: account,
      scope: ChatMuteScope.enigma,
      chatId: sessionId,
      isCurrent: current,
    );

    if (changed && current()) {
      setState(() {});
    }
  }

  Future<void> _endConfirmedChat(String sessionId) async {
    if (!_live || _busy || TemporaryChatHub.instance.find(sessionId) == null)
      return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const TemporaryTrustText('Завершить чат?'),
        content: const TemporaryTrustText(
          'Доступ будет закрыт для обоих участников. '
          'Повторно войти по старой ссылке будет нельзя. '
          'Это не то же самое, что свернуть чат.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const TemporaryTrustText('Отмена'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const TemporaryTrustText('Завершить для обоих'),
          ),
        ],
      ),
    );
    if (approved != true ||
        !mounted ||
        !_live ||
        _busy ||
        TemporaryChatHub.instance.find(sessionId) == null)
      return;
    setState(() {
      _busy = true;
      _status = 'Запрашиваем завершение чата на сервере...';
    });
    final ended = await SocketService.instance.endConfirmedTemporarySession(
      sessionId,
    );
    if (!mounted) return;
    if (!_live) {
      _invalidate();
      return;
    }
    if (ended) {
      TemporaryChatHub.instance.removeServerEnded(sessionId);
      final account = _accountId;
      if (account != null) {
        try {
          await _recoveryStore.remove(account, sessionId);
        } catch (_) {}
      }
    }
    if (!mounted) return;
    if (ended) {
      if (!_navigatingAfterEnd) {
        _navigatingAfterEnd = true;
        TemporaryTrustEndNavigation.toChats(context, peerEnded: false);
      }
      return;
    }
    setState(() {
      _busy = false;
      _status = 'Сервер не подтвердил завершение. Чат не закрыт.';
    });
  }

  Future<void> _copyInvite() async {
    final link = _createdInviteUrl;
    if (!_live || _busy || link == null) return;
    await Clipboard.setData(ClipboardData(text: link));
    if (!mounted) return;
    if (!_live) {
      _invalidate();
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: TemporaryTrustText('Временная ссылка скопирована'),
      ),
    );
  }

  Future<void> _shareInvite() async {
    final link = _createdInviteUrl;
    if (!_live || _busy || link == null) return;
    try {
      _inviteActionsTimer?.cancel();
      await SharePlus.instance.share(
        ShareParams(
          title:
              'FENYVO ENIGMA · ${TemporaryTrustL10n.text('Анонимный собеседник')}',
          text:
              '${TemporaryTrustL10n.text('Приглашение во временный защищённый чат FENYVO:')}\n$link',
        ),
      );
      if (mounted && _live && _createdInviteUrl == link) {
        setState(() => _inviteActionsExpanded = true);
        _scheduleInviteActionsCollapse();
      }
    } catch (_) {
      if (mounted && _live) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: TemporaryTrustText('Не удалось открыть меню отправки'),
          ),
        );
      }
    }
  }

  // ignore: unused_element
  Future<void> _shareInviteToFenyvo() async {
    final link = _createdInviteUrl;
    final owner = _owner;
    final accountId = _accountId;
    if (!(Platform.isWindows || Platform.isAndroid) ||
        !_live ||
        _busy ||
        link == null ||
        owner == null ||
        accountId == null)
      return;

    final contacts =
        StorageService.getChatUsers(owner)
            .where(
              (user) =>
                  user.isNotEmpty &&
                  user != owner &&
                  !user.startsWith('group::'),
            )
            .toSet()
            .toList()
          ..sort();

    final target = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          TemporaryTrustL10n.text('Отправить приглашение контакту FENYVO'),
        ),
        content: SizedBox(
          width: 420,
          child: contacts.isEmpty
              ? Text(
                  TemporaryTrustL10n.text(
                    'Нет доступных личных чатов. Сначала добавьте контакт.',
                  ),
                )
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: contacts.length,
                    itemBuilder: (_, index) => ListTile(
                      leading: const Icon(Icons.person_outline),
                      title: Text(contacts[index]),
                      onTap: () =>
                          Navigator.of(dialogContext).pop(contacts[index]),
                    ),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(TemporaryTrustL10n.text('Отмена')),
          ),
        ],
      ),
    );
    if (!mounted ||
        !_live ||
        target == null ||
        _owner != owner ||
        _accountId != accountId ||
        _createdInviteUrl != link)
      return;

    // Reuse the ordinary chat composer and E2EE send pipeline. The user
    // confirms the recipient, then presses Send; only then return to ENIGMA.
    // Do not bypass E2EE or claim that remote delivery was confirmed.
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => ChatScreen(
          targetUser: target,
          initialShare: IncomingSharePayload(
            text:
                '${TemporaryTrustL10n.text('Приглашение во временный защищённый чат FENYVO:')}\n$link',
            images: const <IncomingShareImage>[],
          ),
          returnToTrustAfterShare: true,
        ),
      ),
    );
  }

  void _showInviteQr() {
    final link = _createdInviteUrl;
    if (!_live || _busy || link == null) return;
    _inviteActionsTimer?.cancel();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const TemporaryTrustText('QR-код приглашения'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const TemporaryTrustText(
              'Покажите код только тому, кого хотите пригласить.',
            ),
            const SizedBox(height: 16),
            ColoredBox(
              color: Colors.white,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: QrImageView(
                  data: link,
                  version: QrVersions.auto,
                  size: 224,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const TemporaryTrustText('Закрыть'),
          ),
        ],
      ),
    ).then((_) {
      if (mounted &&
          _live &&
          _createdInviteUrl == link &&
          _inviteActionsExpanded) {
        _scheduleInviteActionsCollapse();
      }
    });
  }

  void _openChat() {
    final sessionId = _sessionId;
    final role = _role;
    if (!_live || _openingChat || sessionId == null || role == null) return;
    _openingChat = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_live) {
        _openingChat = false;
        return;
      }
      Navigator.of(context)
          .push(
            MaterialPageRoute<void>(
              builder: (_) =>
                  TemporaryChatScreen(sessionId: sessionId, role: role),
            ),
          )
          .then((_) {
            if (mounted) _openingChat = false;
          });
    });
  }

  Future<void> _showEnigmaDurationPicker() async {
    if (!_live || _busy) return;
    const gold = Color(0xFFD8B36C);
    const navy = Color(0xFF0D1929);
    const panel = Color(0xFF162539);
    int unit = _durationUnitMinutes;
    int amount = int.tryParse(_durationValueController.text) ?? 1;
    if (unit != 1 && unit != 60 && unit != 1440 && unit != 43200) {
      unit = 1;
    }
    amount = amount.clamp(1, 43200 ~/ unit).toInt();
    final selected = await showDialog<int>(
      context: context,
      useRootNavigator: true,
      barrierColor: Colors.black54,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, update) {
          final total = amount * unit;
          return Dialog(
            alignment: Alignment.center,
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.all(16),
            constraints: const BoxConstraints(maxWidth: 460),
            child: SingleChildScrollView(
              child: SafeArea(
                top: false,
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    22,
                    14,
                    22,
                    22 + MediaQuery.viewInsetsOf(sheetContext).bottom,
                  ),
                  decoration: BoxDecoration(
                    color: panel,
                    border: Border.all(color: gold.withValues(alpha: .6)),
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(30),
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Center(
                          child: Container(
                            width: 50,
                            height: 5,
                            decoration: BoxDecoration(
                              color: Colors.white30,
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                        ),
                        const SizedBox(height: 20),
                        const Row(
                          children: [
                            Icon(Icons.calendar_month_outlined, color: gold),
                            SizedBox(width: 12),
                            Text(
                              'Свій термін дії',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 22,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Вкажіть власний термін дії запрошення. Максимум — 30 днів.',
                          style: TextStyle(color: Colors.white70),
                        ),
                        const SizedBox(height: 18),
                        Container(
                          decoration: BoxDecoration(
                            color: navy,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(
                              color: gold.withValues(alpha: .45),
                            ),
                          ),
                          child: Row(
                            children: [
                              IconButton(
                                tooltip: 'Зменшити',
                                onPressed: amount > 1
                                    ? () => update(() => amount--)
                                    : null,
                                icon: const Icon(
                                  Icons.remove_circle_outline,
                                  color: gold,
                                ),
                              ),
                              Expanded(
                                child: Text(
                                  '$amount',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 32,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Збільшити',
                                onPressed: amount * unit < 43200
                                    ? () => update(() => amount++)
                                    : null,
                                icon: const Icon(
                                  Icons.add_circle_outline,
                                  color: gold,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 7,
                          runSpacing: 7,
                          children: [
                            for (final entry in const <int, String>{
                              60: 'година',
                              1440: 'день',
                              43200: 'місяць',
                            }.entries)
                              ChoiceChip(
                                label: Text(entry.value),
                                selected: unit == entry.key,
                                selectedColor: gold,
                                backgroundColor: navy,
                                side: const BorderSide(color: gold),
                                labelStyle: TextStyle(
                                  color: unit == entry.key
                                      ? navy
                                      : Colors.white,
                                ),
                                onSelected: (_) => update(() {
                                  unit = entry.key;
                                  amount = amount
                                      .clamp(1, 43200 ~/ unit)
                                      .toInt();
                                }),
                              ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'Швидкі варіанти',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 7,
                          runSpacing: 7,
                          children: [
                            for (final entry in const <int, String>{
                              15: '15 хв',
                              60: '1 година',
                              1440: '1 день',
                              10080: '7 днів',
                              43200: '30 днів',
                            }.entries)
                              ChoiceChip(
                                label: Text(entry.value),
                                selected: total == entry.key,
                                selectedColor: gold,
                                backgroundColor: navy,
                                side: const BorderSide(color: gold),
                                labelStyle: TextStyle(
                                  color: total == entry.key
                                      ? navy
                                      : Colors.white,
                                ),
                                onSelected: (_) =>
                                    Navigator.of(sheetContext).pop(entry.key),
                              ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton(
                                onPressed: () =>
                                    Navigator.of(sheetContext).pop(),
                                style: OutlinedButton.styleFrom(
                                  side: const BorderSide(color: gold),
                                ),
                                child: Text(
                                  TemporaryTrustL10n.text('Отмена'),
                                  style: TextStyle(color: Colors.white),
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: FilledButton(
                                onPressed: () =>
                                    Navigator.of(sheetContext).pop(total),
                                style: FilledButton.styleFrom(
                                  backgroundColor: gold,
                                  foregroundColor: navy,
                                ),
                                child: Text(
                                  TemporaryTrustL10n.text('Применить'),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    if (!mounted || !_live || _busy || selected == null) return;
    if (selected < 1 || selected > 43200) return;
    setState(() {
      _durationUnitMinutes = 1;
      _durationValueController.text = selected.toString();
    });
  }

  Widget _informationCard({required IconData icon, required String message}) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF162539),
        border: Border.all(
          color: const Color(0xFFB59357).withValues(alpha: .6),
        ),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          Icon(icon, color: const Color(0xFFD8B36C)),
          const SizedBox(width: 12),
          Expanded(
            child: TemporaryTrustText(
              message,
              style: const TextStyle(color: Colors.white70),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final compact =
        _live &&
        TemporaryChatHub.instance.active.isNotEmpty &&
        !_enigmaFormRequested &&
        _createTab &&
        !_premiumLinkMode &&
        !_busy &&
        !_creating &&
        !_awaitingJoin &&
        !_recipientSearchBusy &&
        _pendingInviteTokensByRecipient.isEmpty &&
        _pendingApprovalRequestId == null &&
        _approvingRequestId == null &&
        _createdInviteUrl == null;
    const gold = Color(0xFFD8B36C);
    return EnigmaEntryFlow(
      bypassIntro:
          widget.initialToken != null || widget.notificationKind != null,
      child: Scaffold(
        backgroundColor: const Color(0xFF0D1929),
        appBar: AppBar(
          title: const TemporaryTrustText(
            'FENYVO ENIGMA',
            style: TextStyle(
              color: Color(0xFFD8B36C),
              fontWeight: FontWeight.w800,
              letterSpacing: 1.1,
            ),
          ),
          actions: [
            IconButton(
              tooltip: FenyvoChatMuteMenu.tr(
                'Звук ENIGMA',
                'Звук ENIGMA',
                'ENIGMA sound',
              ),
              icon: const Icon(
                Icons.notifications_outlined,
                color: Color(0xFFD8B36C),
              ),
              onPressed: _live && !_busy ? _showEnigmaGlobalSound : null,
            ),
            IconButton(
              tooltip: TemporaryTrustL10n.text('Что такое ENIGMA?'),
              icon: const Icon(
                Icons.info_outline_rounded,
                color: Color(0xFFD8B36C),
              ),
              onPressed: () async {
                final hide = await showDialog<bool>(
                  context: context,
                  builder: (_) => const EnigmaInfoDialog(),
                );
                if (hide == true) {
                  try {
                    await EnigmaIntroPreference.setHidden(true);
                  } catch (_) {
                    if (context.mounted)
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Не вдалося зберегти налаштування ENIGMA',
                          ),
                        ),
                      );
                  }
                }
              },
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: ListView(
                padding: const EdgeInsets.all(18),
                children: [
                  const SizedBox(height: 8),
                  Center(
                    child: Container(
                      width: 82,
                      height: 82,
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0xFF162539),
                        border: Border.all(
                          color: gold.withValues(alpha: .75),
                          width: 1.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: gold.withValues(alpha: .28),
                            blurRadius: 36,
                            spreadRadius: 3,
                          ),
                        ],
                      ),
                      child: TweenAnimationBuilder<double>(
                        tween: Tween<double>(begin: 0, end: 1),
                        duration: MediaQuery.of(context).disableAnimations
                            ? Duration.zero
                            : const Duration(milliseconds: 420),
                        curve: Curves.easeOutCubic,
                        builder: (context, value, child) => Opacity(
                          opacity: .55 + .45 * value,
                          child: Transform.scale(
                            scale: .94 + .06 * value,
                            child: child,
                          ),
                        ),
                        child: Image.asset(
                          'assets/images/fenyvo_enigma_hood.png',
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Center(
                    child: TemporaryTrustText(
                      'Ваше закрытое пространство',
                      style: TextStyle(
                        color: Color(0xFFD8B36C),
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (_pendingApprovalRequestId != null && _live) ...[
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: const Color(0xFF162539),
                        borderRadius: BorderRadius.circular(22),
                        border: Border.all(color: gold, width: 1.5),
                        boxShadow: [
                          BoxShadow(
                            color: gold.withValues(alpha: .20),
                            blurRadius: 25,
                          ),
                        ],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.person_add_alt_1_rounded, color: gold),
                              SizedBox(width: 10),
                              Expanded(
                                child: TemporaryTrustText(
                                  'Запрос на подключение',
                                  style: TextStyle(
                                    color: gold,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 17,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 9),
                          Text(
                            TemporaryTrustL10n.text(
                              'Собеседник хочет войти в ENIGMA',
                            ),
                            style: TextStyle(
                              color: Colors.white70,
                              fontSize: 13,
                            ),
                          ),
                          const SizedBox(height: 16),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton(
                                  key: _approvalActionKey,
                                  onPressed: _busy
                                      ? null
                                      : () => _decideJoin(true),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: gold,
                                    foregroundColor: const Color(0xFF0D1929),
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 15,
                                    ),
                                  ),
                                  child: Text(
                                    TemporaryTrustL10n.text('Разрешить вход'),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: OutlinedButton(
                                  onPressed: _busy
                                      ? null
                                      : () => _decideJoin(false),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.white,
                                    side: const BorderSide(color: gold),
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 15,
                                    ),
                                  ),
                                  child: Text(
                                    TemporaryTrustL10n.text('Отклонить'),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                  AnimatedBuilder(
                    animation: TemporaryChatHub.instance,
                    builder: (context, _) {
                      final sessions = TemporaryChatHub.instance.active;
                      final unread = TemporaryChatHub.instance.unreadCount;
                      final pending = TemporaryChatHub.instance.pendingCount;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.forum_outlined, color: gold),
                              const SizedBox(width: 8),
                              Expanded(
                                child: TemporaryTrustText(
                                  'Активные чаты: ${sessions.length}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              if (unread > 0 || pending > 0)
                                TemporaryTrustText(
                                  pending > 0
                                      ? 'Ожидают: $pending'
                                      : 'Непрочитанных: $unread',
                                  style: const TextStyle(
                                    color: gold,
                                    fontSize: 12,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          for (final item in sessions)
                            GestureDetector(
                              onSecondaryTap: !_live || _busy
                                  ? null
                                  : () => _showEnigmaSessionOptions(
                                      item.sessionId,
                                    ),
                              child: Card(
                                color: const Color(0xFF162539),
                                elevation: item.unread > 0 ? 3 : 0,
                                shadowColor: gold.withValues(alpha: .15),
                                margin: const EdgeInsets.symmetric(vertical: 5),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(18),
                                  side: BorderSide(
                                    color: gold.withValues(
                                      alpha: item.unread > 0 ? .85 : .35,
                                    ),
                                  ),
                                ),
                                child: ListTile(
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 8,
                                  ),
                                  leading: CircleAvatar(
                                    radius: 24,
                                    backgroundColor: const Color(0xFF233449),
                                    child: ClipOval(
                                      child:
                                          item.peerUsername != null &&
                                              item.peerAvatarBytes != null
                                          ? Image.memory(
                                              item.peerAvatarBytes!,
                                              width: 44,
                                              height: 44,
                                              fit: BoxFit.cover,
                                              errorBuilder: (_, __, ___) =>
                                                  const Icon(
                                                    Icons.person_outline,
                                                  ),
                                            )
                                          : Image.asset(
                                              'assets/images/fenyvo_enigma_hood.png',
                                              width: 44,
                                              height: 44,
                                              fit: BoxFit.contain,
                                            ),
                                    ),
                                  ),
                                  title: Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          (item.peerUsername == null
                                              ? (item.peerAlias ??
                                                    TemporaryTrustL10n.text(
                                                      'Анонимный собеседник',
                                                    ))
                                              : '@${item.peerUsername}'),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      _enigmaMuteIndicator(item.sessionId),
                                    ],
                                  ),
                                  subtitle: Row(
                                    children: [
                                      Icon(
                                        item.unlimited
                                            ? Icons.all_inclusive
                                            : Icons.timer_outlined,
                                        color: gold,
                                        size: 16,
                                      ),
                                      const SizedBox(width: 5),
                                      Expanded(
                                        child: TemporaryTrustText(
                                          item.unlimited
                                              ? 'Без ограничения времени'
                                              : '${item.expiresAt.toLocal().day}.${item.expiresAt.toLocal().month} - ${TimeOfDay.fromDateTime(item.expiresAt.toLocal()).format(context)}',
                                          style: const TextStyle(
                                            color: gold,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (item.unread > 0)
                                        CircleAvatar(
                                          radius: 12,
                                          backgroundColor: gold,
                                          child: Text(
                                            item.unread > 99
                                                ? '99+'
                                                : '${item.unread}',
                                            style: const TextStyle(
                                              color: Colors.black,
                                              fontSize: 10,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      PopupMenuButton<String>(
                                        enabled: _live && !_busy,
                                        icon: const Icon(
                                          Icons.more_vert_rounded,
                                          color: gold,
                                        ),
                                        color: const Color(0xFF162539),
                                        onSelected: (value) {
                                          if (value == 'mute' &&
                                              _live &&
                                              !_busy) {
                                            _manageEnigmaSessionMute(
                                              item.sessionId,
                                            );
                                          }
                                          if (value == 'end' && _live && !_busy)
                                            _endConfirmedChat(item.sessionId);
                                        },
                                        itemBuilder: (_) => [
                                          PopupMenuItem<String>(
                                            value: 'mute',
                                            child: Row(
                                              children: [
                                                const Icon(
                                                  Icons
                                                      .notifications_off_outlined,
                                                  color: Color(0xFFD8B36C),
                                                ),
                                                const SizedBox(width: 10),
                                                Flexible(
                                                  child: Text(
                                                    FenyvoChatMuteMenu.tr(
                                                      'Настройки звука',
                                                      'Налаштування звуку',
                                                      'Sound settings',
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          PopupMenuItem<String>(
                                            value: 'end',
                                            child: TemporaryTrustText(
                                              'Завершить чат для обоих',
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                  onLongPress: !_live || _busy
                                      ? null
                                      : () => _showEnigmaSessionOptions(
                                          item.sessionId,
                                        ),
                                  onTap: !_live || _busy
                                      ? null
                                      : () {
                                          if (TemporaryChatHub.instance.find(
                                                item.sessionId,
                                              ) ==
                                              null)
                                            return;
                                          HapticFeedback.selectionClick();
                                          Navigator.of(context).push(
                                            MaterialPageRoute<void>(
                                              builder: (_) =>
                                                  TemporaryChatScreen(
                                                    sessionId: item.sessionId,
                                                    role: item.role,
                                                  ),
                                            ),
                                          );
                                        },
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 24),
                  AnimatedBuilder(
                    animation: TemporaryChatHub.instance,
                    builder: (context, _) {
                      final invites =
                          TemporaryChatHub.instance.incomingDirectInvites;
                      if (invites.isEmpty) return const SizedBox.shrink();
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final invite in invites)
                            Card(
                              color: const Color(0xFF162539),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                                side: const BorderSide(color: gold),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const TemporaryTrustText(
                                      'Входящий запрос ENIGMA',
                                      style: TextStyle(
                                        color: gold,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    const TemporaryTrustText(
                                      'Вас приглашают в защищённый чат. Личность отправителя скрыта.',
                                      style: TextStyle(color: Colors.white70),
                                    ),
                                    const SizedBox(height: 12),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: TextButton(
                                            onPressed: _live && !_busy
                                                ? () {
                                                    final sent = SocketService
                                                        .instance
                                                        .declineEnigmaDirectInvite(
                                                          invite['token']
                                                              .toString(),
                                                        );
                                                    if (!sent && mounted) {
                                                      setState(
                                                        () => _status = 'Нет соединения. Повторите отказ.',
                                                      );
                                                    }
                                                  }
                                                : null,
                                            child: const TemporaryTrustText(
                                              'Отклонить',
                                            ),
                                          ),
                                        ),
                                        Expanded(
                                          child: FilledButton(
                                            onPressed: _live && !_busy
                                                ? () {
                                                    final token =
                                                        invite['token']
                                                            .toString();
                                                    unawaited(
                                                      _join(directToken: token),
                                                    );
                                                  }
                                                : null,
                                            child: const TemporaryTrustText(
                                              'Принять',
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          const SizedBox(height: 16),
                        ],
                      );
                    },
                  ),
                  if (!_createTab || _premiumLinkMode)
                    TextButton.icon(
                      onPressed: _busy || !_live
                          ? null
                          : () => setState(() {
                              _createTab = true;
                              _premiumLinkMode = false;
                              _status = '';
                            }),
                      icon: const Icon(Icons.arrow_back_rounded, color: gold),
                      label: const TemporaryTrustText(
                        'Пригласить по нику',
                        style: TextStyle(color: gold),
                      ),
                    ),
                  if (!_createTab) ...[
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy || !_live
                                ? null
                                : () => setState(() {
                                    _createTab = true;
                                    _premiumLinkMode = true;
                                    _status = '';
                                  }),
                            icon: const Icon(Icons.link_rounded, size: 18),
                            label: const TemporaryTrustText('Создать ссылку'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: gold,
                              backgroundColor: _createTab && _premiumLinkMode
                                  ? gold.withValues(alpha: .14)
                                  : null,
                              side: BorderSide(
                                color: gold.withValues(alpha: .55),
                              ),
                              minimumSize: const Size.fromHeight(48),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy || !_live
                                ? null
                                : () => setState(() {
                                    _createTab = false;
                                    _premiumLinkMode = false;
                                    _status = '';
                                  }),
                            icon: const Icon(Icons.login_rounded, size: 18),
                            label: const TemporaryTrustText('Подключиться'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: gold,
                              backgroundColor: !_createTab
                                  ? gold.withValues(alpha: .14)
                                  : null,
                              side: BorderSide(
                                color: gold.withValues(alpha: .55),
                              ),
                              minimumSize: const Size.fromHeight(48),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                  ],
                  if (compact) ...[
                    FilledButton.icon(
                      key: const ValueKey('enigma_new_chat'),
                      onPressed: () => setState(() {
                        _enigmaFormRequested = true;
                        _recipientLookupGeneration++;
                        _clearRecipientAvatar();
                        _recipientController.clear();
                        _foundRecipient = null;
                        _selectedRecipient = null;
                        _status = '';
                      }),
                      icon: const Icon(Icons.add_rounded),
                      label: Text(
                        _cancelLabel('Новый чат', 'Новий чат', 'New chat'),
                      ),
                      style: FilledButton.styleFrom(
                        backgroundColor: gold,
                        foregroundColor: const Color(0xFF0D1929),
                        minimumSize: const Size.fromHeight(50),
                      ),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      key: const ValueKey('enigma_new_link'),
                      onPressed: () => setState(() {
                        _enigmaFormRequested = true;
                        _premiumLinkMode = true;
                        _status = '';
                      }),
                      icon: const Icon(Icons.link_rounded),
                      label: Text(
                        _cancelLabel(
                          'Поделиться приглашением',
                          'Поділитися запрошенням',
                          'Share invitation',
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: gold,
                        minimumSize: const Size.fromHeight(48),
                      ),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () => setState(() {
                        _createTab = false;
                        _premiumLinkMode = false;
                        _status = '';
                      }),
                      icon: const Icon(Icons.login_rounded),
                      label: const TemporaryTrustText('Подключиться'),
                      style: OutlinedButton.styleFrom(foregroundColor: gold),
                    ),
                    const SizedBox(height: 16),
                  ] else if (_createTab) ...[
                    if (_premiumLinkMode) ...[
                      _premiumDurationPanel(),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed:
                            _live &&
                                !_busy &&
                                (_enableV2 || _selectedDurationMinutes != null)
                            ? _create
                            : null,
                        icon: const Icon(Icons.add_link_rounded),
                        label: const TemporaryTrustText('Создать приглашение'),
                        style: FilledButton.styleFrom(
                          backgroundColor: gold,
                          foregroundColor: const Color(0xFF0D1929),
                          minimumSize: const Size.fromHeight(50),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ] else ...[
                      TextField(
                        controller: _recipientController,
                        enabled: _live && !_busy,
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) => _lookupEnigmaRecipient(),
                        onChanged: (_) => setState(() {
                          _recipientLookupGeneration++;
                          _clearRecipientAvatar();
                          _foundRecipient = null;
                          _selectedRecipient = null;
                          _status = '';
                        }),
                        maxLength: 128,
                        autocorrect: false,
                        enableSuggestions: false,
                        style: const TextStyle(color: Colors.white),
                        decoration: InputDecoration(
                          counterText: '',
                          labelText: TemporaryTrustL10n.text('Ник получателя'),
                          labelStyle: const TextStyle(color: gold),
                          filled: true,
                          fillColor: const Color(0xFF162539),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                            borderSide: BorderSide(
                              color: gold.withValues(alpha: .55),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                            borderSide: const BorderSide(
                              color: gold,
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      if (_foundRecipient == null)
                        FilledButton.icon(
                          onPressed:
                              _live &&
                                  !_busy &&
                                  !_recipientSearchBusy &&
                                  _recipientController.text.trim().isNotEmpty
                              ? _lookupEnigmaRecipient
                              : null,
                          icon: _recipientSearchBusy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.search_rounded),
                          label: const TemporaryTrustText('Найти по нику'),
                          style: FilledButton.styleFrom(
                            backgroundColor: gold,
                            foregroundColor: const Color(0xFF0D1929),
                            minimumSize: const Size.fromHeight(48),
                          ),
                        ),
                      if (_foundRecipient != null)
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 220),
                          decoration: BoxDecoration(
                            color: const Color(0xFF162539),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: gold.withValues(
                                alpha: _selectedRecipient == _foundRecipient
                                    ? 1
                                    : .40,
                              ),
                            ),
                          ),
                          child: ListTile(
                            leading: GestureDetector(
                              onTap: _recipientAvatar != null && _live && !_busy
                                  ? _previewRecipientAvatar
                                  : null,
                              child: Container(
                                width: 48,
                                height: 48,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(color: gold, width: 1.5),
                                ),
                                child: ClipOval(
                                  child: _recipientAvatar == null || !_live
                                      ? Image.asset(
                                          'assets/images/fenyvo_enigma_hood.png',
                                          fit: BoxFit.cover,
                                        )
                                      : Image(
                                          image: _recipientAvatar!,
                                          fit: BoxFit.cover,
                                          errorBuilder: (_, error, stack) =>
                                              const Icon(
                                                Icons.person_outline_rounded,
                                                color: gold,
                                              ),
                                        ),
                                ),
                              ),
                            ),
                            title: Text(
                              _foundRecipient!,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: TemporaryTrustText(
                              _selectedRecipient == _foundRecipient
                                  ? 'Получатель выбран'
                                  : 'Пользователь найден',
                              style: const TextStyle(
                                color: Colors.white54,
                                fontSize: 12,
                              ),
                            ),
                            trailing: Icon(
                              _selectedRecipient == _foundRecipient
                                  ? Icons.check_circle_rounded
                                  : Icons.chevron_right_rounded,
                              color: gold,
                            ),
                            onTap: !_live || _busy
                                ? null
                                : () {
                                    HapticFeedback.selectionClick();
                                    FocusScope.of(context).unfocus();
                                    setState(
                                      () =>
                                          _selectedRecipient = _foundRecipient,
                                    );
                                  },
                          ),
                        ),
                      if (_selectedRecipient != null &&
                          _selectedRecipient == _foundRecipient) ...[
                        const SizedBox(height: 12),
                        if (_acceptedInviteExpiryByRecipient[_selectedRecipient!
                                    .toLowerCase()]
                                ?.isAfter(DateTime.now().toUtc()) ==
                            true)
                          Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: const Color(0xFF162539),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: gold.withValues(alpha: .65),
                              ),
                            ),
                            child: Column(
                              children: [
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: IconButton(
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      color: Color(0xFFD8B36C),
                                    ),
                                    tooltip: _cancelLabel(
                                      'Отменить приглашение',
                                      'Скасувати запрошення',
                                      'Cancel invitation',
                                    ),
                                    onPressed: _busy
                                        ? null
                                        : () => _cancelOutgoingInvite(
                                            _selectedRecipient!,
                                          ),
                                  ),
                                ),
                                ...const [
                                  Icon(
                                    Icons.check_circle_outline_rounded,
                                    color: gold,
                                    size: 34,
                                  ),
                                  SizedBox(height: 8),
                                  TemporaryTrustText(
                                    'Приглашение отправлено',
                                    style: TextStyle(
                                      color: gold,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  SizedBox(height: 5),
                                  TemporaryTrustText(
                                    'Ожидаем подтверждения собеседника',
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                              ],
                            ),
                          )
                        else ...[
                          _premiumDurationPanel(),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            onPressed:
                                _live &&
                                    !_busy &&
                                    !_recipientSearchBusy &&
                                    (_enableV2 ||
                                        _selectedDurationMinutes != null)
                                ? _inviteByNickname
                                : null,
                            icon: const Icon(Icons.send_rounded),
                            label: const TemporaryTrustText(
                              'Отправить приглашение',
                            ),
                            style: FilledButton.styleFrom(
                              backgroundColor: gold,
                              foregroundColor: const Color(0xFF0D1929),
                              minimumSize: const Size.fromHeight(52),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ],
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy || !_live
                                ? null
                                : () => setState(() {
                                    _createTab = true;
                                    _premiumLinkMode = true;
                                    _status = '';
                                  }),
                            icon: const Icon(Icons.link_rounded, size: 18),
                            label: const TemporaryTrustText('Создать ссылку'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: gold,
                              backgroundColor: _createTab && _premiumLinkMode
                                  ? gold.withValues(alpha: .14)
                                  : null,
                              side: BorderSide(
                                color: gold.withValues(alpha: .55),
                              ),
                              minimumSize: const Size.fromHeight(48),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy || !_live
                                ? null
                                : () => setState(() {
                                    _createTab = false;
                                    _premiumLinkMode = false;
                                    _status = '';
                                  }),
                            icon: const Icon(Icons.login_rounded, size: 18),
                            label: const TemporaryTrustText('Подключиться'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: gold,
                              backgroundColor: !_createTab
                                  ? gold.withValues(alpha: .14)
                                  : null,
                              side: BorderSide(
                                color: gold.withValues(alpha: .55),
                              ),
                              minimumSize: const Size.fromHeight(48),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    if (_premiumLinkMode &&
                        _createdInviteUrl != null &&
                        _live) ...[
                      Container(
                        key: _inviteActionKey,
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          color: const Color(0xFF162539),
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(
                            color: gold.withValues(alpha: .8),
                            width: 1.3,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: gold.withValues(alpha: .15),
                              blurRadius: 24,
                              spreadRadius: 1,
                            ),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            InkWell(
                              onTap: _expandInviteActions,
                              borderRadius: BorderRadius.circular(12),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                ),
                                child: Row(
                                  children: [
                                    const Icon(Icons.link_rounded, color: gold),
                                    const SizedBox(width: 10),
                                    const Expanded(
                                      child: TemporaryTrustText(
                                        'Ссылка и QR-код',
                                        style: TextStyle(
                                          color: gold,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    Icon(
                                      _inviteActionsExpanded
                                          ? Icons.keyboard_arrow_up_rounded
                                          : Icons.keyboard_arrow_down_rounded,
                                      color: gold,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            AnimatedSize(
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.easeInOutCubic,
                              alignment: Alignment.topCenter,
                              child: _inviteActionsExpanded
                                  ? Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        const SizedBox(height: 12),
                                        const SizedBox(height: 12),
                                        const Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Icon(
                                              Icons.lock_outline_rounded,
                                              color: gold,
                                              size: 17,
                                            ),
                                            SizedBox(width: 7),
                                            Flexible(
                                              child: TemporaryTrustText(
                                                'E2EE · Только по подтверждению',
                                                style: TextStyle(
                                                  color: gold,
                                                  fontSize: 12,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 14),
                                        FilledButton.icon(
                                          onPressed: _busy
                                              ? null
                                              : _shareInvite,
                                          icon: const Icon(Icons.share_rounded),
                                          label: const TemporaryTrustText(
                                            'Поделиться приглашением',
                                          ),
                                          style: FilledButton.styleFrom(
                                            backgroundColor: gold,
                                            foregroundColor: const Color(
                                              0xFF0D1929,
                                            ),
                                            minimumSize: const Size.fromHeight(
                                              50,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 10),
                                        Wrap(
                                          spacing: 8,
                                          runSpacing: 8,
                                          children: [
                                            OutlinedButton.icon(
                                              onPressed: _busy
                                                  ? null
                                                  : _copyInvite,
                                              icon: const Icon(
                                                Icons.copy_rounded,
                                              ),
                                              label: const TemporaryTrustText(
                                                'Копировать',
                                              ),
                                            ),

                                            OutlinedButton.icon(
                                              onPressed: _busy
                                                  ? null
                                                  : _showInviteQr,
                                              icon: const Icon(
                                                Icons.qr_code_rounded,
                                              ),
                                              label: const TemporaryTrustText(
                                                'QR-код',
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 14),
                                        const TemporaryTrustText(
                                          'Ссылка секретная. Любой, кому её перешлют, может попытаться подключиться, пока она действует.',
                                          style: TextStyle(
                                            color: Colors.white70,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ],
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ] else ...[
                    _informationCard(
                      icon: Icons.lock_outline_rounded,
                      message: 'Откройте ссылку-приглашение или вставьте её сюда. Вход без вашего нажатия не происходит.',
                    ),
                    const SizedBox(height: 18),
                    TextField(
                      controller: _tokenController,
                      enabled: _live && !_busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      maxLines: 2,
                      minLines: 1,
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: TemporaryTrustL10n.text(
                          'Ссылка-приглашение',
                        ),
                        hintText: 'https://fenyvo.com/t/...',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed: _live && !_busy ? _join : null,
                      icon: const Icon(Icons.login_rounded),
                      label: TemporaryTrustText(
                        _awaitingJoin
                            ? 'Подключаемся...'
                            : 'Начать защищённый чат',
                      ),
                    ),
                  ],
                  if (_status.isNotEmpty &&
                      _status != 'Временная ссылка создана') ...[
                    const SizedBox(height: 16),
                    TemporaryTrustText(
                      _status,
                      style: const TextStyle(color: Colors.white70),
                    ),
                  ],
                  const SizedBox(height: 24),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.lock_rounded, size: 16, color: gold),
                      SizedBox(width: 6),
                      TemporaryTrustText(
                        'Защищённые сообщения • E2EE',
                        style: TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
