import 'package:crypto/crypto.dart' as avatar_crypto;

import '../services/fenyvo_sound_service.dart';
import '../services/enigma_adaptive_avatar_image.dart';
import '../services/enigma_adaptive_avatar_guard.dart';
import '../services/enigma_hd_avatar_receipt.dart';
import '../services/enigma_hd_avatar_protocol.dart';
import '../widgets/fenyvo_circular_avatar_preview.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../services/chat_mute_policy.dart';
import '../services/chat_mute_store.dart';
import '../widgets/fenyvo_chat_mute_menu.dart';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import '../services/socket_service.dart';
import '../services/app_visibility.dart';
import '../services/screen_security_service.dart';
import 'chat_screen.dart';
import 'chat_list_screen.dart';
import '../services/storage_service.dart';
import '../services/temporary_chat_hub.dart';
import '../services/temporary_chat_history_store.dart';
import '../services/temporary_recovery_store.dart';
import '../services/temporary_trust_l10n.dart';
import '../services/app_language_service.dart';
import '../services/temporary_trust_message.dart';
import 'temporary_chat_ui_guard.dart';
import 'temporary_trust_end_navigation.dart';

/// One temporary E2EE conversation. Trust events remain ordinary encrypted
/// messages, never server-side metadata and never permanent contact requests.
class TemporaryChatScreen extends StatefulWidget {
  const TemporaryChatScreen({
    super.key,
    required this.sessionId,
    required this.role,
  });

  final String sessionId;
  final String role;

  @override
  State<TemporaryChatScreen> createState() => _TemporaryChatScreenState();
}

class _TemporaryChatScreenState extends State<TemporaryChatScreen> {
  static const _gold = Color(0xFFD8B36C);
  static const _surface = Color(0xFF162539);
  static const _background = Color(0xFF0D1929);

  final Object _screenProtectionOwner = Object();
  bool _screenProtectionReady = false;
  bool _screenProtectionFailed = false;

  Future<void> _enableScreenProtection() async {
    try {
      await ScreenSecurityService.acquireEnigmaProtection(
        _screenProtectionOwner,
      );
      if (!mounted) return;
      setState(() {
        _screenProtectionReady = true;
        _screenProtectionFailed = false;
      });
    } catch (_) {
      if (mounted) setState(() => _screenProtectionFailed = true);
    }
  }

  final _messageController = TextEditingController();
  final _messageFocusNode = FocusNode();
  bool get _isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  final List<TemporaryChatLine> _messages = [];
  final _deliveryHistory = TemporaryChatHistoryStore();
  bool _deliveryHistoryReading = false;

  Future<void> _refreshDeliveryHistory() async {
    final socket = SocketService.instance;
    final account = _accountId;
    final record = _hub.find(widget.sessionId);
    if (!mounted ||
        !_live ||
        account == null ||
        record == null ||
        record.role != widget.role ||
        _deliveryHistoryReading ||
        !socket.usesTemporaryQueue(widget.sessionId))
      return;
    _deliveryHistoryReading = true;
    try {
      final lines = <TemporaryChatLine>[];
      final controls =
          <
            ({
              String id,
              bool outgoing,
              DateTime time,
              TemporaryTrustMessage control,
            })
          >[];
      for (final outgoing in [false, true]) {
        final rows = await _deliveryHistory.readDelivery(
          accountId: account,
          sessionId: widget.sessionId,
          role: widget.role,
          expiresAt: record.actualExpiry,
          unlimited: record.unlimited,
          outgoing: outgoing,
          isCurrent: () =>
              mounted &&
              _live &&
              _hub.find(widget.sessionId) == record &&
              record.activeAt(DateTime.now()) &&
              socket.usesTemporaryQueue(widget.sessionId),
        );
        for (final row in rows) {
          final text = row['text']!;
          if (EnigmaHdAvatarReceipt.isReceipt(text)) continue;
          if (EnigmaHdAvatarProtocol.isControl(text)) continue;
          // Trust controls are not ordinary visible chat messages.
          final control = TemporaryTrustMessage.parse(text);
          if (control != null) {
            controls.add((
              id: row['id']!,
              outgoing: outgoing,
              time: DateTime.parse(row['time']!),
              control: control,
            ));
            continue;
          }
          if (TemporaryTrustMessage.looksLikeAvatarFrame(text)) continue;
          if (TemporaryTrustMessage.looksLikeAliasFrame(text)) continue;
          lines.add(
            TemporaryChatLine(
              text: text,
              outgoing: outgoing,
              timestamp: DateTime.parse(row['time']!),
            ),
          );
        }
      }
      lines.sort((a, b) => a.timestamp!.compareTo(b.timestamp!));
      if (!mounted ||
          !_live ||
          _hub.find(widget.sessionId) != record ||
          !record.activeAt(DateTime.now()) ||
          !socket.usesTemporaryQueue(widget.sessionId))
        return;
      controls.sort((a, b) => a.time.compareTo(b.time));
      var controlChanged = false;
      for (final entry in controls) {
        final key = '${entry.outgoing ? 'out' : 'in'}:${entry.id}';
        if (!record.seenDeliveryControls.add(key)) continue;
        final control = entry.control;
        controlChanged = true;
        if (entry.outgoing) {
          switch (control.kind) {
            case TemporaryTrustKind.cancelRequest:
              record.profileWaiting = false;
              break;
            case TemporaryTrustKind.request:
              record.profileWaiting = true;
              break;
            case TemporaryTrustKind.reveal:
              record.myProfileShared = true;
              record.profileRequested = false;
              break;
            case TemporaryTrustKind.decline:
              record.profileRequested = false;
              break;
            case TemporaryTrustKind.alias:
              record.myAlias ??= control.username;
              break;
            case TemporaryTrustKind.avatarCapability:
            case TemporaryTrustKind.avatar:
              break;
          }
        } else {
          switch (control.kind) {
            case TemporaryTrustKind.cancelRequest:
              record.profileRequested = false;
              break;
            case TemporaryTrustKind.request:
              record.profileRequested = true;
              break;
            case TemporaryTrustKind.decline:
              record.profileWaiting = false;
              break;
            case TemporaryTrustKind.reveal:
              if (record.peerUsername?.toLowerCase() !=
                  control.username?.toLowerCase()) {
                record.peerAvatarBytes = null;
              }
              record.peerUsername = control.username;
              record.profileWaiting = false;
              break;
            case TemporaryTrustKind.alias:
              record.peerAlias ??= control.username;
              break;
            case TemporaryTrustKind.avatarCapability:
              record.peerSupportsAvatar = true;
              break;
            case TemporaryTrustKind.avatar:
              if (record.peerUsername != null &&
                  record.peerUsername!.toLowerCase() ==
                      control.username?.toLowerCase() &&
                  control.avatarBytes != null) {
                record.peerAvatarBytes = Uint8List.fromList(
                  control.avatarBytes!,
                );
              }
              break;
          }
        }
      }
      // Never initiate a new reveal from restored consent. The existing UI
      // may finish an avatar transfer only if its live consent flag is set.
      if (controlChanged) _hubChanged();
      final changed =
          lines.length != _messages.length ||
          Iterable<int>.generate(lines.length).any(
            (i) =>
                lines[i].text != _messages[i].text ||
                lines[i].outgoing != _messages[i].outgoing ||
                lines[i].timestamp != _messages[i].timestamp,
          );
      if (!changed) return;
      final nearBottom =
          !_chatScrollController.hasClients ||
          _chatScrollController.position.maxScrollExtent -
                  _chatScrollController.position.pixels <
              96;
      final added = lines.length > _messages.length;
      setState(() {
        _messages
          ..clear()
          ..addAll(lines);
        if (added && !nearBottom) _newMessagesBelow = true;
      });
      if (nearBottom && added) _scrollToLatest();
    } catch (_) {
      // Never substitute legacy history for a failed staged read.
    } finally {
      _deliveryHistoryReading = false;
    }
  }

  final ScrollController _chatScrollController = ScrollController();
  bool _initialChatScrollPending = true;
  bool _newMessagesBelow = false;
  final _hub = TemporaryChatHub.instance;
  late final String? _owner;
  late final String? _accountId;
  late final int _generation;
  bool _closed = false;
  bool _sending = false;
  final Map<String, String> _queueRetryIds = {};
  String _newQueueMessageId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  bool _endingChat = false;
  bool _serverEnded = false;
  bool _navigatingAfterEnd = false;
  bool _incomingProfileRequest = false;
  bool _waitingForProfile = false;
  bool _pausedUntilReply = false;
  bool _sharedMyProfile = false;
  bool _peerSupportsAvatar = false;
  // Only set after explicit consent to reveal the whole profile.
  bool _avatarSharePending = false;
  bool _avatarSendInProgress = false;
  bool _incomingRegularChatOffer = false;
  bool _waitingRegularChatReply = false;
  bool _regularChatAccepted = false;
  String? _serverConfirmedRegularPeer;
  bool _autoRegularPending = false;
  bool _autoRegularOpened = false;
  bool _autoRegularScheduled = false;
  ModalRoute<dynamic>? _regularProfileSheetRoute;
  final ValueNotifier<int> _regularChatSheetTick = ValueNotifier<int>(0);

  Uint8List? _peerAvatarBytes;
  final _hdAvatarGuard = EnigmaAdaptiveAvatarGuard();
  ValueNotifier<ImageProvider?>? _avatarPreview;
  DialogRoute<void>? _avatarPreviewRoute;
  MemoryImage? _hdPreviewImage;
  TemporaryChatRecord? _hdBoundRecord;

  static const _hdAvatarEnabled = bool.fromEnvironment(
    'FENYVO_ENIGMA_HD_AVATAR_TEST',
    defaultValue: false,
  );

  bool _hdCapabilitySent = false;
  DateTime? _lastHdCapabilityAttempt;
  bool _hdSending = false;
  bool _hdPreparing = false;
  bool _hdLiveConsent = false;
  String? _consentedAvatarDigest;

  String? _avatarDigest(String? encoded) {
    if (encoded == null ||
        encoded.isEmpty ||
        encoded.length > 8 * 1024 * 1024) {
      return null;
    }
    return avatar_crypto.sha256.convert(utf8.encode(encoded)).toString();
  }

  bool _matchesConsentedAvatar(String? encoded) {
    final digest = _consentedAvatarDigest;
    return digest != null && _avatarDigest(encoded) == digest;
  }

  DateTime? _lastHdResponse;

  bool _hdSessionActive(TemporaryChatRecord record) =>
      _hdAvatarEnabled &&
      mounted &&
      _live &&
      !_endingChat &&
      identical(_hub.find(widget.sessionId), record) &&
      record.role == widget.role &&
      record.deliveryProtocolVersion == 2 &&
      record.activeAt(DateTime.now());

  Future<bool> _sendHdControl(TemporaryChatRecord record, String text) async {
    if (!_hdSessionActive(record) || _hdSending || _sending) {
      return false;
    }

    if (text != EnigmaHdAvatarProtocol.capability &&
        !record.peerSupportsHdAvatar) {
      return false;
    }

    _hdSending = true;
    try {
      return await SocketService.instance.sendTemporaryEncryptedMessage(
        sessionId: widget.sessionId,
        role: widget.role,
        text: text,
        messageId: _newQueueMessageId(),
      );
    } catch (_) {
      return false;
    } finally {
      _hdSending = false;
    }
  }

  Future<void> _advertiseHd(TemporaryChatRecord record) async {
    if (_hdCapabilitySent ||
        !_hdSessionActive(record) ||
        _hdSending ||
        _sending)
      return;

    final now = DateTime.now();
    final previous = _lastHdCapabilityAttempt;
    if (previous != null &&
        now.difference(previous) < const Duration(seconds: 10)) {
      return;
    }
    _lastHdCapabilityAttempt = now;
    if (await _sendHdControl(record, EnigmaHdAvatarProtocol.capability)) {
      if (_hdSessionActive(record)) _hdCapabilitySent = true;
    }
  }

  Future<void> _requestHdAvatar(TemporaryChatRecord record) async {
    if (!_canUseHd(record) ||
        !_hdCapabilitySent ||
        _avatarPreviewRoute?.isCurrent != true) {
      return;
    }

    final peer = record.peerUsername;
    if (peer == null || peer != _peerSharedUsername) return;

    final id = _hdAvatarGuard.begin(
      session: widget.sessionId,
      peer: peer,
      authorized: _canUseHd(record),
      now: DateTime.now(),
    );

    if (id == null) return;

    final text = EnigmaHdAvatarProtocol.request(id);
    if (text == null || !await _sendHdControl(record, text)) {
      _hdAvatarGuard.cancel();
    }
  }

  Future<void> _answerHdAvatar(TemporaryChatRecord record, String text) async {
    final id = EnigmaHdAvatarProtocol.parseRequest(text);
    if (id == null ||
        !_canUseHd(record) ||
        !_hdCapabilitySent ||
        !_hdLiveConsent ||
        !record.myProfileShared ||
        !_sharedMyProfile ||
        _hdPreparing) {
      return;
    }

    final now = DateTime.now();
    final previous = _lastHdResponse;

    if (previous != null &&
        now.difference(previous) < const Duration(seconds: 20)) {
      return;
    }

    _lastHdResponse = now;
    _hdPreparing = true;

    Uint8List? raw;
    Uint8List? png;

    try {
      final username = SocketService.instance.currentUser?.trim() ?? '';
      if (username.isEmpty || username != _owner) return;

      final encoded = StorageService.getAvatar(username);
      if (encoded == null || encoded.length > 8 * 1024 * 1024) return;
      if (!_matchesConsentedAvatar(encoded)) return;

      raw = base64Decode(encoded);

      png = await EnigmaAdaptiveAvatarImage.prepare(raw, highQuality: true);

      if (png == null ||
          !_canUseHd(record) ||
          !_hdLiveConsent ||
          !_matchesConsentedAvatar(StorageService.getAvatar(username)) ||
          !_sharedMyProfile ||
          !record.myProfileShared ||
          DateTime.now().difference(now) >= EnigmaAdaptiveAvatarGuard.timeout) {
        return;
      }

      final response = EnigmaHdAvatarProtocol.response(id, png);
      if (response != null) {
        await _sendHdControl(record, response);
      }
    } catch (_) {
      // Keep existing thumbnail behavior if HD preparation fails.
    } finally {
      raw?.fillRange(0, raw.length, 0);
      png?.fillRange(0, png.length, 0);
      _hdPreparing = false;
    }
  }

  bool _canUseHd(TemporaryChatRecord record) =>
      _hdAvatarEnabled &&
      mounted &&
      _live &&
      !_endingChat &&
      _screenProtectionReady &&
      identical(_hub.find(widget.sessionId), record) &&
      record.role == widget.role &&
      record.deliveryProtocolVersion == 2 &&
      record.activeAt(DateTime.now()) &&
      record.peerSupportsHdAvatar;

  Future<void> _clearHdPreviewImage() async {
    final image = _hdPreviewImage;
    _hdPreviewImage = null;
    if (image == null) return;
    try {
      await image.evict();
    } finally {
      image.bytes.fillRange(0, image.bytes.length, 0);
    }
  }

  void _bindHdAvatarRecord() {
    final record = _hub.find(widget.sessionId);
    if (identical(_hdBoundRecord, record)) return;

    _hdBoundRecord?.onHdAvatarControl = null;
    _hdBoundRecord = record;
    _hdCapabilitySent = false;

    _consentedAvatarDigest =
        record != null &&
            record.activeAt(DateTime.now()) &&
            record.myProfileShared &&
            _live
        ? record.consentedAvatarDigest
        : null;
    _hdLiveConsent = _consentedAvatarDigest != null;
    _lastHdResponse = null;

    if (record == null ||
        record.deliveryProtocolVersion != 2 ||
        !_hdAvatarEnabled)
      return;

    record.onHdAvatarControl = (text) {
      if (text.startsWith(EnigmaHdAvatarProtocol.requestPrefix)) {
        unawaited(_answerHdAvatar(record, text));
      } else {
        unawaited(_receiveHdAvatar(record, text));
      }
    };
  }

  Future<void> _receiveHdAvatar(TemporaryChatRecord record, String text) async {
    final preview = _avatarPreview;
    final route = _avatarPreviewRoute;
    final peer = record.peerUsername;

    if (!_canUseHd(record) ||
        preview == null ||
        route == null ||
        !route.isCurrent ||
        peer == null ||
        peer != _peerSharedUsername ||
        !text.startsWith(EnigmaHdAvatarProtocol.responsePrefix)) {
      return;
    }

    final response = EnigmaHdAvatarProtocol.parseResponse(text);
    if (response == null) return;

    final bytes = response.bytes;
    var retained = false;
    ui.Codec? codec;
    ui.FrameInfo? frame;

    try {
      final header = ByteData.sublistView(bytes);

      if (!_hdAvatarGuard.accepts(
        session: widget.sessionId,
        peer: peer,
        request: response.id,
        authorized: _canUseHd(record),
        now: DateTime.now(),
        byteLength: bytes.length,
        width: header.getUint32(16),
        height: header.getUint32(20),
      )) {
        return;
      }

      codec = await ui.instantiateImageCodec(bytes);
      frame = await codec.getNextFrame();

      if (frame.image.width > 2048 ||
          frame.image.height > 2048 ||
          frame.image.width != header.getUint32(16) ||
          frame.image.height != header.getUint32(20)) {
        return;
      }

      if (!_canUseHd(record) ||
          !identical(_avatarPreview, preview) ||
          !identical(_avatarPreviewRoute, route) ||
          !route.isCurrent ||
          record.peerUsername != peer ||
          _peerSharedUsername != peer ||
          preview.value == null) {
        return;
      }

      if (_hdPreviewImage != null) return;

      final image = MemoryImage(bytes);
      _hdPreviewImage = image;
      retained = true;
      preview.value = image;
    } catch (_) {
      // A failed HD decode leaves the original thumbnail visible.
    } finally {
      frame?.image.dispose();
      codec?.dispose();
      if (!retained) bytes.fillRange(0, bytes.length, 0);
    }
  }

  void _closeAvatarPreview() {
    _hdAvatarGuard.cancel();
    final preview = _avatarPreview;
    if (preview != null) preview.value = null;
    final route = _avatarPreviewRoute;
    _avatarPreviewRoute = null;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final navigator = route.navigator;
        if (navigator != null && navigator.mounted && route.isActive) {
          navigator.removeRoute(route);
        }
      });
    }
  }

  String? _peerSharedUsername;
  String? _myAlias;
  String? _peerAlias;

  String _aliasLabel(String ru, String uk, String en) =>
      TemporaryTrustL10n.languageCode == 'ru'
      ? ru
      : TemporaryTrustL10n.languageCode == 'uk'
      ? uk
      : en;
  String get _peerTitle => _peerSharedUsername != null
      ? '@' + _peerSharedUsername!
      : (_peerAlias ?? TemporaryTrustL10n.text('Анонимный собеседник'));
  String get _aliasSubtitle => _peerSharedUsername != null
      ? _aliasLabel('Профиль раскрыт', 'Профіль розкрито', 'Profile revealed')
      : _aliasLabel(
          'Анонимный собеседник',
          'Анонімний співрозмовник',
          'Anonymous contact',
        );
  String _status = 'Защищённое соединение';

  Timer? _enigmaCountdownTicker;
  DateTime? _knownEnigmaExpiry;
  Timer? _enigmaNoticeTimer;
  String? _enigmaNotice;

  String get _enigmaRemainingLabel {
    final record = _hub.find(widget.sessionId);
    if (record == null) return 'Срок недоступен';
    if (record.unlimited)
      return TemporaryTrustL10n.languageCode == 'ru'
          ? 'Без ограничения времени'
          : 'Unlimited';
    final remaining = record.expiresAt.difference(DateTime.now());
    if (remaining <= Duration.zero) return 'Срок истёк';
    final days = remaining.inDays;
    final hours = remaining.inHours.remainder(24);
    final minutes = remaining.inMinutes.remainder(60);
    final seconds = remaining.inSeconds.remainder(60);
    String two(int value) => value.toString().padLeft(2, '0');
    if (days > 0)
      return '$days д ${two(hours)}:${two(minutes)}:${two(seconds)}';
    return '${two(remaining.inHours)}:${two(minutes)}:${two(seconds)}';
  }

  bool get _live {
    final socket = SocketService.instance;
    return !_closed &&
        !_serverEnded &&
        TemporaryChatUiGuard.validSession(widget.sessionId, widget.role) &&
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
    _screenProtectionReady = !ScreenSecurityService.supportsEnigmaProtection;
    if (!_screenProtectionReady) unawaited(_enableScreenProtection());
    AppLanguageService.instance.code.addListener(_languageChanged);
    final socket = SocketService.instance;
    _owner = socket.currentUser;
    _accountId = socket.currentAccountId;
    _generation = socket.deviceTransferSessionGeneration;
    _hub.attach();
    _knownEnigmaExpiry = _hub.find(widget.sessionId)?.actualExpiry;
    _hub.viewing(widget.sessionId, true);
    _syncFromHub();
    unawaited(_refreshDeliveryHistory());
    _hub.addListener(_hubChanged);
    _bindHdAvatarRecord();
    _chatScrollController.addListener(_onChatScrolled);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_initialChatScrollPending) return;
      _initialChatScrollPending = false;
      _scrollToLatest(animated: false);
    });
    socket.addMessageHandler(_handleMessage);
    socket.connectionPhase.addListener(_connectionChanged);
    _enigmaCountdownTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_live || _navigatingAfterEnd || _endingChat) return;
      _tryAutoRegularChat();
      final record = _hub.find(widget.sessionId);
      if (record != null) {
        _knownEnigmaExpiry = record.actualExpiry;
        if (_hdAvatarEnabled &&
            !_hdCapabilitySent &&
            !_hdSending &&
            !_sending &&
            record.deliveryProtocolVersion == 2) {
          unawaited(_advertiseHd(record));
        }
        unawaited(_refreshDeliveryHistory());
        setState(() {});
        return;
      }
      final deadline = _knownEnigmaExpiry;
      if (deadline == null || DateTime.now().isBefore(deadline)) return;
      _hub.hideExpired(widget.sessionId);
      final account = _accountId;
      if (account != null) {
        unawaited(
          TemporaryRecoveryStore()
              .remove(account, widget.sessionId)
              .catchError((_) {}),
        );
      }
      _returnToChats(peerEnded: false);
    });
    if (!_live) {
      _closed = true;
      _status = 'Нет действующей защищённой сессии';
    }
    if (_isWindows) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _live && !_pausedUntilReply) {
          _messageFocusNode.requestFocus();
        }
      });
    }
  }

  void _showEnigmaNotice(String message) {
    if (!mounted || !_live) return;
    _enigmaNoticeTimer?.cancel();
    setState(() => _enigmaNotice = message);
    _enigmaNoticeTimer = Timer(const Duration(seconds: 10), () {
      if (mounted) setState(() => _enigmaNotice = null);
    });
  }

  bool _isProfileSystemLine(TemporaryChatLine line) {
    if (!line.system) return false;
    return const <String>{
      'Собеседник добровольно показал E2EE-аватарку',
      'Собеседник просит показать профиль',
      'Собеседник предпочёл остаться анонимным',
      'Собеседник добровольно показал имя профиля',
    }.contains(line.text);
  }

  void _syncFromHub() {
    final record = _hub.find(widget.sessionId);
    if (record == null) return;
    if (!SocketService.instance.usesTemporaryQueue(widget.sessionId)) {
      _messages
        ..clear()
        ..addAll(record.messages.where((line) => !_isProfileSystemLine(line)));
    }
    _peerSharedUsername = record.peerUsername;
    _myAlias = record.myAlias;
    _peerAlias = record.peerAlias;

    _incomingRegularChatOffer = record.regularChatOfferPending;
    _waitingRegularChatReply = record.regularOutgoingRequestId != null;
    _serverConfirmedRegularPeer = record.serverConfirmedRegularPeer;
    _regularChatAccepted = _serverConfirmedRegularPeer != null;
    _incomingProfileRequest = record.profileRequested;
    _waitingForProfile = record.profileWaiting;
    if (!_waitingForProfile) _pausedUntilReply = false;
    _sharedMyProfile = record.myProfileShared;
    _peerSupportsAvatar = record.peerSupportsAvatar;
    _peerAvatarBytes = record.peerAvatarBytes;
  }

  void _scrollToLatest({bool animated = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScrollController.hasClients) return;
      final target = _chatScrollController.position.maxScrollExtent;
      if (animated) {
        unawaited(
          _chatScrollController.animateTo(
            target,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          ),
        );
      } else {
        _chatScrollController.jumpTo(target);
      }
    });
  }

  void _onChatScrolled() {
    if (!_newMessagesBelow || !_chatScrollController.hasClients) return;
    final remaining =
        _chatScrollController.position.maxScrollExtent -
        _chatScrollController.position.pixels;
    if (remaining < 72 && mounted) {
      setState(() => _newMessagesBelow = false);
    }
  }

  void _hubChanged() {
    if (!mounted) return;
    final avatarRecord = _hub.find(widget.sessionId);
    if (!_live ||
        avatarRecord == null ||
        !avatarRecord.activeAt(DateTime.now()) ||
        avatarRecord.peerUsername != _peerSharedUsername) {
      _closeAvatarPreview();
    }
    if (!mounted) return;
    if (_hub.find(widget.sessionId) == null &&
        !_serverEnded &&
        !_endingChat &&
        !_navigatingAfterEnd) {
      setState(() {
        _serverEnded = true;
        _sending = false;
        _status = 'Временный чат больше не доступен';
      });
      return;
    }
    final previousCount = _messages.length;
    final nearBottom =
        !_chatScrollController.hasClients ||
        (_chatScrollController.position.maxScrollExtent -
                _chatScrollController.position.pixels) <
            96;
    final previousPeerName = _peerSharedUsername;
    final previousAvatar = _peerAvatarBytes;
    final wasWaitingForProfile = _waitingForProfile;
    setState(_syncFromHub);
    _bindHdAvatarRecord();
    if (_live && previousPeerName == null && _peerSharedUsername != null) {
      unawaited(
        FenyvoSoundService.instance.playChat(
          FenyvoSound.enigmaReveal,
          scope: ChatMuteScope.enigma,
          chatId: widget.sessionId,
          eventCurrent: () => mounted && _live && !_endingChat,
        ),
      );
      _showEnigmaNotice('Собеседник открыл профиль');
    } else if (_live && previousAvatar == null && _peerAvatarBytes != null) {
      _showEnigmaNotice('Аватар получен');
    } else if (_live &&
        wasWaitingForProfile &&
        !_waitingForProfile &&
        _peerSharedUsername == null) {
      _showEnigmaNotice('Собеседник остался анонимным');
    }
    if (_messages.length > previousCount &&
        !nearBottom &&
        _messages
            .skip(previousCount)
            .any((item) => !item.outgoing && !item.system)) {
      setState(() => _newMessagesBelow = true);
    }
    if (_messages.length > previousCount &&
        (nearBottom || _messages.last.outgoing)) {
      _scrollToLatest();
    }
    // Capability can arrive just after the other person accepts the request.
    // Transfer the avatar automatically once the receiver supports it.
    if (_avatarSharePending &&
        _peerSupportsAvatar &&
        !_avatarSendInProgress &&
        !_sending) {
      unawaited(_sendPendingProfileAvatar());
    }
  }

  void _invalidate() {
    _hdBoundRecord?.consentedAvatarDigest = null;
    _hdLiveConsent = false;
    _consentedAvatarDigest = null;
    _closeAvatarPreview();
    if (!mounted || _closed) return;
    setState(() {
      _closed = true;
      _incomingRegularChatOffer = false;
      _waitingRegularChatReply = false;
      _regularChatAccepted = false;
      _serverConfirmedRegularPeer = null;
      _sending = false;
      // Keep already displayed text until the screen is closed.
      // No plaintext is written to disk.
      _incomingProfileRequest = false;
      _peerSharedUsername = null;
      _myAlias = null;
      _peerAlias = null;

      _serverConfirmedRegularPeer = null;
      _regularChatAccepted = false;
      _waitingRegularChatReply = false;
      _incomingRegularChatOffer = false;
      _peerAvatarBytes = null;
      _peerSupportsAvatar = false;
      _avatarSharePending = false;
      _sharedMyProfile = false;
      _waitingForProfile = false;
      _pausedUntilReply = false;
      _status = 'Соединение или аккаунт изменились. Откройте чат заново.';
    });
  }

  void _connectionChanged() {
    if (mounted && !_live) _invalidate();
  }

  void _languageChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _hdLiveConsent = false;
    _consentedAvatarDigest = null;
    _closeAvatarPreview();
    unawaited(
      ScreenSecurityService.releaseEnigmaProtection(_screenProtectionOwner)
          .catchError((Object _) {}),
    );
    AppLanguageService.instance.code.removeListener(_languageChanged);
    _hdBoundRecord?.onHdAvatarControl = null;
    _hdBoundRecord = null;
    _hub.removeListener(_hubChanged);
    _hub.viewing(widget.sessionId, false);
    SocketService.instance.connectionPhase.removeListener(_connectionChanged);
    SocketService.instance.removeMessageHandler(_handleMessage);
    _enigmaCountdownTicker?.cancel();
    _enigmaNoticeTimer?.cancel();
    _chatScrollController.removeListener(_onChatScrolled);
    _chatScrollController.dispose();
    _messageFocusNode.dispose();
    _messageController.dispose();
    _regularChatSheetTick.dispose();
    super.dispose();
  }

  void _handleMessage(Map<String, dynamic> message) {
    if (!mounted) return;
    final type = message['type']?.toString() ?? '';
    // An end notice remains terminal even when the local session was already
    // marked closed during a socket transition. Do not gate it on _live.
    if (type == 'temporary_contact_ended' &&
        message['data'] is Map &&
        (message['data'] as Map)['sessionId']?.toString().toLowerCase() ==
            widget.sessionId.toLowerCase() &&
        _accountId != null &&
        SocketService.instance.isAuthenticated &&
        SocketService.instance.currentAccountId == _accountId &&
        SocketService.instance.currentUser == _owner) {
      final account = _accountId;
      unawaited(
        TemporaryRecoveryStore()
            .remove(account, widget.sessionId)
            .catchError((_) {}),
      );
      final endData = message['data'] as Map;
      final regularPeer = endData['regularPeer']?.toString().trim() ?? '';
      if (endData['reason'] == 'regular_transition' &&
          regularPeer.isNotEmpty &&
          regularPeer.toLowerCase() != (_owner?.toLowerCase() ?? '') &&
          !_navigatingAfterEnd) {
        _navigatingAfterEnd = true;
        _serverEnded = true;
        _messages.clear();
        _peerAvatarBytes = null;
        final navigator = Navigator.of(context, rootNavigator: true);
        navigator.pushAndRemoveUntil<void>(
          MaterialPageRoute<void>(builder: (_) => const ChatListScreen()),
          (_) => false,
        );
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => ChatScreen(targetUser: regularPeer),
          ),
        );
        return;
      }
      _returnToChats(peerEnded: true);
      return;
    }
    if (_closed) return;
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

    if (data['sessionId']?.toString().toLowerCase() ==
        widget.sessionId.toLowerCase()) {
      if (type == 'enigma_regular_chat_offer') {
        setState(() {
          _incomingRegularChatOffer = true;
          _status = 'Получено предложение перейти в обычный чат';
        });
        _regularChatSheetTick.value++;
        return;
      }
      if (type == 'enigma_regular_chat_request_status') {
        setState(() {
          _waitingRegularChatReply =
              data['ok'] == true && data['pending'] == true;
          final peer = data['peer']?.toString().trim() ?? '';
          _regularChatAccepted =
              data['ok'] == true &&
              data['connected'] == true &&
              peer.isNotEmpty &&
              peer.toLowerCase() != (_owner?.toLowerCase() ?? '');
          _serverConfirmedRegularPeer = _regularChatAccepted ? peer : null;
          _status = data['ok'] == true
              ? (_regularChatAccepted
                    ? 'Постоянная связь подтверждена'
                    : 'Ожидаем согласие собеседника')
              : (data['reason']?.toString() ?? 'Запрос отклонён');
        });
        if (_regularChatAccepted) {
          _autoRegularPending = true;
          _tryAutoRegularChat();
        }
        _regularChatSheetTick.value++;
        return;
      }
      if (type == 'enigma_regular_chat_decision_status' ||
          type == 'enigma_regular_chat_result' ||
          type == 'enigma_regular_chat_cancel_status') {
        final record = _hub.find(widget.sessionId);
        if (record == null) return;
        setState(() {
          _incomingRegularChatOffer = record.regularChatOfferPending;
          _waitingRegularChatReply = record.regularOutgoingRequestId != null;
          _serverConfirmedRegularPeer = record.serverConfirmedRegularPeer;
          _regularChatAccepted = _serverConfirmedRegularPeer != null;
        });
        if (_regularChatAccepted) {
          _autoRegularPending = true;
          _tryAutoRegularChat();
        }
        _regularChatSheetTick.value++;
        return;
      }
    }

    if (type == 'temporary_message' &&
        TemporaryChatUiGuard.acceptsMessage(
          sessionId: widget.sessionId,
          role: widget.role,
          data: data,
        )) {
      // TemporaryChatHub receives the authenticated, decrypted event once.
      // It also keeps messages while this screen is not visible.
      return;
    } else if (type == 'temporary_message_error' &&
        data['sessionId'] == widget.sessionId) {
      setState(() {
        _status =
            data['reason']?.toString() ?? 'Не удалось расшифровать сообщение';
      });
    }
  }

  void _returnToChats({required bool peerEnded}) {
    _hdBoundRecord?.consentedAvatarDigest = null;
    _hdLiveConsent = false;
    _consentedAvatarDigest = null;
    _closeAvatarPreview();
    if (!mounted || _navigatingAfterEnd) return;
    // Terminal navigation is intentionally silent.
    // A server-confirmed end is terminal. A Back gesture is never terminal.
    _navigatingAfterEnd = true;
    _serverEnded = true;
    _peerAvatarBytes = null;
    TemporaryTrustEndNavigation.toChats(context, peerEnded: peerEnded);
  }

  Future<bool> _sendEncryptedText(
    String text, {
    bool showMessage = true,
  }) async {
    if (!_live || _sending || _endingChat || text.trim().isEmpty) return false;
    setState(() {
      _sending = true;
      _status = 'Шифрование и отправка...';
    });
    final socket = SocketService.instance;
    final queued = socket.usesTemporaryQueue(widget.sessionId);
    final retryId = queued
        ? _queueRetryIds.putIfAbsent(text.trim(), _newQueueMessageId)
        : null;
    final sent = await socket.sendTemporaryEncryptedMessage(
      sessionId: widget.sessionId,
      role: widget.role,
      text: text,
      messageId: retryId,
    );
    if (sent && queued) _queueRetryIds.remove(text.trim());
    if (!mounted) return false;
    if (!_live) {
      _invalidate();
      return false;
    }
    setState(() {
      _sending = false;
      _status = sent
          ? 'Сообщение отправлено • E2EE'
          : 'Сервер не подтвердил отправку. Повторите позже.' +
                (socket.enigmaSendDiagnostic == 'E00'
                    ? ''
                    : ' [' + socket.enigmaSendDiagnostic + ']');
    });
    if (sent && queued) {
      unawaited(_refreshDeliveryHistory());
    } else if (sent && showMessage) {
      _hub.outgoing(widget.sessionId, text);
    }
    return sent;
  }

  Future<void> _endChat() async {
    if (!_live || _endingChat || _sending) return;
    final approve = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const TemporaryTrustText('Завершить чат?'),
        content: const TemporaryTrustText(
          'Чат закроется для обоих. Старая ссылка не даст войти снова. '
          'Для обычного выхода используйте «Свернуть чат».',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const TemporaryTrustText('Отмена'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const TemporaryTrustText('Завершить для обоих'),
          ),
        ],
      ),
    );
    if (approve != true || !mounted || !_live || _endingChat) return;
    setState(() {
      _endingChat = true;
      _status = 'Подтверждаем завершение на сервере...';
    });
    final ended = await SocketService.instance.endConfirmedTemporarySession(
      widget.sessionId,
    );
    if (!mounted) return;
    if (ended) {
      _hub.removeServerEnded(widget.sessionId);
      final account = _accountId;
      if (account != null) {
        try {
          await TemporaryRecoveryStore().remove(account, widget.sessionId);
        } catch (_) {}
      }
    }
    if (ended) {
      _returnToChats(peerEnded: false);
      return;
    }
    setState(() {
      _endingChat = false;
      if (ended) _serverEnded = true;
      _status = ended
          ? 'Чат завершён для обоих участников'
          : 'Сервер не подтвердил завершение. Чат остаётся открытым.';
    });
  }

  Future<void> _send() async {
    final text = _messageController.text.trim();
    if (_pausedUntilReply || text.isEmpty) return;
    final sent = await _sendEncryptedText(text);
    if (sent && mounted && _live) {
      unawaited(
        FenyvoSoundService.instance.playChat(
          FenyvoSound.enigmaSent,
          scope: ChatMuteScope.enigma,
          chatId: widget.sessionId,
          eventCurrent: () => mounted && _live && !_endingChat,
        ),
      );
    }
    if (sent && mounted && _messageController.text.trim() == text) {
      _messageController.clear();
      if (_isWindows && _live && !_pausedUntilReply) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _live && !_sending && !_pausedUntilReply) {
            _messageFocusNode.requestFocus();
          }
        });
      }
    }
  }

  void _submitWithEnter() {
    if (!_isWindows ||
        !_live ||
        _sending ||
        _endingChat ||
        _pausedUntilReply ||
        _messageController.text.trim().isEmpty) {
      return;
    }
    unawaited(_send());
  }

  Future<void> _cancelProfileRequest() async {
    if (!_live ||
        _sending ||
        !_waitingForProfile ||
        _peerSharedUsername != null)
      return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          _aliasLabel(
            'Отменить запрос профиля?',
            'Скасувати запит профілю?',
            'Cancel profile request?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const TemporaryTrustText('Назад'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              _aliasLabel(
                'Отменить запрос',
                'Скасувати запит',
                'Cancel request',
              ),
            ),
          ),
        ],
      ),
    );
    if (!mounted ||
        !_live ||
        _sending ||
        ok != true ||
        !_waitingForProfile ||
        _peerSharedUsername != null)
      return;
    final sent = await _sendEncryptedText(
      TemporaryTrustMessage.cancelRequestText,
      showMessage: false,
    );
    if (!sent || !mounted || !_live) return;
    setState(() {
      _waitingForProfile = false;
      _pausedUntilReply = false;
      final record = _hub.find(widget.sessionId);
      if (record != null) record.profileWaiting = false;
    });
    _showEnigmaNotice(
      _aliasLabel(
        'Команда отмены отправлена',
        'Команду скасування надіслано',
        'Cancellation sent',
      ),
    );
  }

  Future<void> _askForProfile() async {
    if (!_live || _sending || _waitingForProfile) return;
    // Advertise support first. Old clients can still read the normal request.
    // A later capability acknowledgement also triggers queued photo delivery.
    await _sendEncryptedText(
      TemporaryTrustMessage.avatarCapabilityText,
      showMessage: false,
    );
    if (!mounted || !_live || _sending) return;
    final sent = await _sendEncryptedText(
      TemporaryTrustMessage.requestText,
      showMessage: false,
    );
    if (!sent || !mounted) return;
    setState(() {
      _waitingForProfile = true;
      _pausedUntilReply = false;
      final record = _hub.find(widget.sessionId);
      if (record != null) record.profileWaiting = true;
    });
    _showEnigmaNotice('Запрос профиля отправлен');
  }

  Future<Uint8List?> _prepareMyEncryptedAvatar(String username) async {
    final base64Avatar = StorageService.getAvatar(username);
    if (base64Avatar == null || base64Avatar.length > 8 * 1024 * 1024) {
      return null;
    }
    if (!_matchesConsentedAvatar(base64Avatar)) return null;
    ui.Codec? codec;
    ui.FrameInfo? frame;
    try {
      final raw = base64Decode(base64Avatar);
      if (raw.isEmpty || raw.length > 5 * 1024 * 1024) return null;
      // Strip EXIF and bound the E2EE payload independently of source size.
      codec = await ui.instantiateImageCodec(
        raw,
        targetWidth: 192,
        targetHeight: 192,
      );
      frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) return null;
      final png = Uint8List.fromList(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
      if (png.isEmpty || png.length > TemporaryTrustMessage.maxAvatarBytes) {
        return null;
      }
      return png;
    } catch (_) {
      return null;
    } finally {
      frame?.image.dispose();
      codec?.dispose();
    }
  }

  Future<void> _showPeerAvatar() async {
    final bytes = _peerAvatarBytes;
    final record = _hub.find(widget.sessionId);
    if (!mounted ||
        !_live ||
        !_screenProtectionReady ||
        _avatarPreview != null ||
        _peerSharedUsername == null ||
        record == null ||
        !record.activeAt(DateTime.now()) ||
        bytes == null ||
        bytes.isEmpty) {
      return;
    }

    final provider = MemoryImage(bytes);
    final preview = ValueNotifier<ImageProvider?>(provider);
    _avatarPreview = preview;

    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (_) => ValueListenableBuilder<ImageProvider?>(
        valueListenable: preview,
        builder: (_, image, __) => image == null
            ? const SizedBox.expand()
            : FenyvoCircularAvatarPreview(image: image),
      ),
    );

    _avatarPreviewRoute = route;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_avatarPreviewRoute, route) && route.isCurrent) {
        unawaited(_requestHdAvatar(record));
      }
    });

    try {
      await navigator.push(route);
      await route.completed;
    } finally {
      _hdAvatarGuard.cancel();
      final current = preview.value;

      if (identical(_avatarPreview, preview)) {
        _avatarPreview = null;
      }

      if (identical(_avatarPreviewRoute, route)) {
        _avatarPreviewRoute = null;
      }

      preview.dispose();
      await _clearHdPreviewImage();

      if (current != null && !identical(current, provider)) {
        await current.evict();
      }

      await provider.evict();
    }
  }

  Widget _peerAvatarWidget(double size) {
    final bytes = _peerAvatarBytes;
    return GestureDetector(
      onTap: bytes == null ? null : _showPeerAvatar,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: _gold, width: 2),
        ),
        child: ClipOval(
          child: bytes == null
              ? Image.asset(
                  'assets/images/fenyvo_enigma_hood.png',
                  width: size,
                  height: size,
                  fit: BoxFit.cover,
                )
              : Image.memory(
                  bytes,
                  width: size,
                  height: size,
                  cacheWidth: 128,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) =>
                      const Icon(Icons.person_outline, color: _gold),
                ),
        ),
      ),
    );
  }

  Future<void> _revealMyProfile() async {
    if (!_live ||
        _sending ||
        !_incomingProfileRequest ||
        _hub.find(widget.sessionId)?.profileRequested != true)
      return;
    final username = SocketService.instance.currentUser?.trim() ?? '';
    final text = TemporaryTrustMessage.revealTextFor(username);
    if (text == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: TemporaryTrustText(
            'Не удалось безопасно подготовить профиль',
          ),
        ),
      );
      return;
    }
    final approvedAvatarDigest = _avatarDigest(
      StorageService.getAvatar(username),
    );
    final hasAvatar = approvedAvatarDigest != null;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const TemporaryTrustText('Открыть мой профиль?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const TemporaryTrustText('Собеседник увидит:'),
            const SizedBox(height: 10),
            SelectableText(
              '@$username',
              style: const TextStyle(fontWeight: FontWeight.bold, color: _gold),
            ),
            const SizedBox(height: 8),
            TemporaryTrustText(
              hasAvatar
                  ? 'И вашу фотографию профиля (если приложение собеседника поддерживает E2EE-аватарки).'
                  : 'Фотография не установлена: будет открыт только ник.',
            ),
            const SizedBox(height: 12),
            const TemporaryTrustText(
              'Ник и фото можно сохранить. До вашего подтверждения ничего не раскрывается.',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const TemporaryTrustText('Остаться анонимным'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const TemporaryTrustText('Открыть профиль'),
          ),
        ],
      ),
    );
    if (!mounted ||
        approved != true ||
        !_live ||
        _sending ||
        !_incomingProfileRequest ||
        _hub.find(widget.sessionId)?.profileRequested != true)
      return;
    // Preserve the compatible, minimal nickname reveal for older clients.
    final sent = await _sendEncryptedText(text, showMessage: false);
    if (!sent || !mounted) return;
    setState(() {
      _incomingProfileRequest = false;
      _sharedMyProfile = true;
      _hdLiveConsent = hasAvatar;
      _consentedAvatarDigest = approvedAvatarDigest;
      final record = _hub.find(widget.sessionId);
      if (record != null) {
        record.myProfileShared = true;
        record.consentedAvatarDigest = approvedAvatarDigest;
        record.profileRequested = false;
      }
    });
    _showEnigmaNotice('Профиль открыт');
    if (!hasAvatar) {
      _showEnigmaNotice('Фото профиля отсутствует');
      return;
    }
    // Consent now covers both nickname and avatar; no secondary checkbox.
    // Hold the photo in memory only until peer E2EE support is confirmed.
    _avatarSharePending = true;
    if (_peerSupportsAvatar) {
      await _sendPendingProfileAvatar();
    } else {
      _showEnigmaNotice('Ожидаем поддержку E2EE-аватарки');
    }
  }

  Future<void> _sendPendingProfileAvatar() async {
    if (!_avatarSharePending ||
        _avatarSendInProgress ||
        _sending ||
        !_peerSupportsAvatar ||
        !_sharedMyProfile ||
        !_live)
      return;
    _avatarSharePending = false; // prevents duplicate sends on hub updates
    _avatarSendInProgress = true;
    try {
      final username = SocketService.instance.currentUser?.trim() ?? '';
      final png = await _prepareMyEncryptedAvatar(username);
      if (!mounted || !_live) return;
      if (!_matchesConsentedAvatar(StorageService.getAvatar(username))) {
        return;
      }
      final text = png == null
          ? null
          : TemporaryTrustMessage.avatarTextFor(username, png);
      if (text == null) {
        _hub.system(
          widget.sessionId,
          'Не удалось подготовить аватарку. Проверьте фото в обычном профиле.',
          outgoing: true,
        );
        return;
      }
      final sent = await _sendEncryptedText(text, showMessage: false);
      if (!mounted || !_live) return;
      if (sent) {
        _showEnigmaNotice('Аватар отправлен');
      } else {
        _hub.system(
          widget.sessionId,
          'Ник открыт, но отправка аватарки не удалась.',
          outgoing: true,
        );
      }
    } finally {
      _avatarSendInProgress = false;
    }
  }

  Future<void> _declineProfile() async {
    if (!_live || _sending) return;
    final sent = await _sendEncryptedText(
      TemporaryTrustMessage.declineText,
      showMessage: false,
    );
    if (!sent || !mounted) return;
    setState(() {
      _incomingProfileRequest = false;
      final r = _hub.find(widget.sessionId);
      if (r != null) r.profileRequested = false;
    });
    _showEnigmaNotice('Анонимность сохранена');
  }

  Future<void> _cancelRegularRequest() async {
    final id = _hub.find(widget.sessionId)?.regularOutgoingRequestId;
    if (!_live || id == null || _regularChatAccepted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          _aliasLabel(
            'Отменить запрос?',
            'Скасувати запит?',
            'Cancel request?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const TemporaryTrustText('Назад'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              _aliasLabel(
                'Отменить запрос',
                'Скасувати запит',
                'Cancel request',
              ),
            ),
          ),
        ],
      ),
    );
    if (!mounted ||
        !_live ||
        ok != true ||
        _regularChatAccepted ||
        _hub.find(widget.sessionId)?.regularOutgoingRequestId != id)
      return;
    final sent = SocketService.instance.cancelEnigmaRegularChat(
      widget.sessionId,
      id,
    );
    if (!sent)
      _showEnigmaNotice(
        _aliasLabel(
          'Не удалось отправить отмену',
          'Не вдалося надіслати скасування',
          'Could not send cancellation',
        ),
      );
  }

  void _tryAutoRegularChat() {
    if (!mounted ||
        !_live ||
        _endingChat ||
        _navigatingAfterEnd ||
        !_autoRegularPending ||
        _autoRegularOpened ||
        _autoRegularScheduled ||
        !AppVisibility.instance.foreground)
      return;
    _autoRegularScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoRegularScheduled = false;
      if (!mounted ||
          !_live ||
          _endingChat ||
          _navigatingAfterEnd ||
          !_autoRegularPending ||
          _autoRegularOpened ||
          !AppVisibility.instance.foreground)
        return;
      final record = _hub.find(widget.sessionId);
      final peer = _serverConfirmedRegularPeer;
      if (record == null ||
          !record.activeAt(DateTime.now()) ||
          !_regularChatAccepted ||
          peer == null ||
          peer.isEmpty ||
          peer.toLowerCase() == (_owner?.toLowerCase() ?? ''))
        return;
      final sheet = _regularProfileSheetRoute;
      if (sheet != null && sheet.isCurrent) {
        sheet.navigator?.pop();
        return;
      }
      if (ModalRoute.of(context)?.isCurrent != true) return;
      _autoRegularOpened = true;
      _autoRegularPending = false;
      _showEnigmaNotice(
        _aliasLabel(
          'Ожидаем завершение ENIGMA',
          'Очікуємо завершення ENIGMA',
          'Waiting for ENIGMA closure',
        ),
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _showPeerProfileDetails() {
    if (!_live) return;
    showDialog<void>(
      context: context,
      useRootNavigator: false,
      builder: (sheetContext) {
        _regularProfileSheetRoute = ModalRoute.of(sheetContext);
        return ValueListenableBuilder<int>(
          valueListenable: _regularChatSheetTick,
          builder: (_, __, ___) => Dialog(
            alignment: Alignment.center,
            backgroundColor: _background,
            insetPadding: const EdgeInsets.all(16),
            constraints: const BoxConstraints(maxWidth: 460),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: const BorderSide(color: _gold),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(child: _peerAvatarWidget(76)),
                  const SizedBox(height: 14),
                  Text(
                    _peerTitle,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Дані надав співрозмовник. Особу не перевірено.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  if (_peerSharedUsername == null && !_waitingForProfile) ...[
                    const SizedBox(height: 18),
                    FilledButton(
                      onPressed: () {
                        Navigator.of(sheetContext).pop();
                        _askForProfile();
                      },
                      child: const TemporaryTrustText('Запросить профиль'),
                    ),
                  ],
                  if (_sharedMyProfile && _peerSharedUsername != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: _gold,
                          side: const BorderSide(color: _gold),
                          padding: const EdgeInsets.symmetric(
                            vertical: 14,
                            horizontal: 12,
                          ),
                        ),
                        onPressed:
                            _live &&
                                !_sending &&
                                !_waitingRegularChatReply &&
                                !_regularChatAccepted
                            ? () async {
                                final approved = await showDialog<bool>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    title: Text(
                                      _aliasLabel(
                                        'Перейти в обычный чат?',
                                        'Перейти до звичайного чату?',
                                        'Switch to regular chat?',
                                      ),
                                    ),
                                    content: Text(
                                      _aliasLabel(
                                        'ENIGMA завершится у обоих. Переписка будет удалена.',
                                        'ENIGMA завершиться в обох. Листування буде видалено.',
                                        'ENIGMA will close for both. Temporary messages will be deleted.',
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, false),
                                        child: Text(
                                          _aliasLabel(
                                            'Отмена',
                                            'Скасувати',
                                            'Cancel',
                                          ),
                                        ),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, true),
                                        child: Text(
                                          _aliasLabel(
                                            'Продолжить',
                                            'Продовжити',
                                            'Continue',
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                                if (!mounted ||
                                    approved != true ||
                                    !_live ||
                                    _sending ||
                                    _waitingRegularChatReply ||
                                    _regularChatAccepted ||
                                    !_sharedMyProfile ||
                                    _peerSharedUsername == null)
                                  return;
                                SocketService.instance.requestEnigmaRegularChat(
                                  widget.sessionId,
                                );
                                setState(() => _waitingRegularChatReply = true);
                                _regularChatSheetTick.value++;
                              }
                            : null,
                        icon: const Icon(Icons.forum_outlined),
                        label: TemporaryTrustText(
                          _regularChatAccepted
                              ? 'Постоянная связь подтверждена'
                              : _waitingRegularChatReply
                              ? 'Ожидаем ответ собеседника'
                              : 'Предложить обычный чат',
                        ),
                      ),
                    ),
                  if (_regularChatAccepted &&
                      _serverConfirmedRegularPeer != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: _gold,
                          foregroundColor: _background,
                          padding: const EdgeInsets.symmetric(
                            vertical: 14,
                            horizontal: 12,
                          ),
                        ),
                        onPressed: _live
                            ? () {
                                final peer = _serverConfirmedRegularPeer;
                                if (peer == null || peer.isEmpty || !_live)
                                  return;
                                _autoRegularOpened = true;
                                _autoRegularPending = false;
                                Navigator.of(sheetContext).pop();
                                _showEnigmaNotice(
                                  _aliasLabel(
                                    'Ожидаем завершение ENIGMA',
                                    'Очікуємо завершення ENIGMA',
                                    'Waiting for ENIGMA closure',
                                  ),
                                );
                              }
                            : null,
                        icon: const Icon(Icons.chat_bubble_outline),
                        label: const TemporaryTrustText(
                          'Открыть обычный чат FENYVO',
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        );
      },
    ).whenComplete(() {
      _regularProfileSheetRoute = null;
      if (mounted) _tryAutoRegularChat();
    });
  }

  Widget _trustCard({required Widget child}) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    decoration: BoxDecoration(
      color: _surface,
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: _gold.withValues(alpha: .28)),
    ),
    child: child,
  );

  Widget _buildEnigmaMuteBell() {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;
    final sessionId = widget.sessionId;
    final hub = TemporaryChatHub.instance;
    final record = hub.find(sessionId);

    bool current() =>
        mounted &&
        _live &&
        _screenProtectionReady &&
        !_endingChat &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        record != null &&
        identical(hub.find(sessionId), record) &&
        record.activeAt(DateTime.now());

    if (account == null || account.isEmpty || !current()) {
      return const SizedBox.shrink();
    }

    return FutureBuilder<bool>(
      future: ChatMuteStore().isMuted(
        accountId: account,
        scope: ChatMuteScope.enigma,
        chatId: sessionId,
        now: DateTime.now(),
      ),
      builder: (context, snapshot) {
        final muted = snapshot.data == true;
        final ready =
            snapshot.connectionState == ConnectionState.done &&
            snapshot.hasData &&
            !snapshot.hasError &&
            current();

        return IconButton(
          tooltip: ready
              ? FenyvoChatMuteMenu.muteLabel(muted)
              : FenyvoChatMuteMenu.tr(
                  'Настройки звука',
                  'Налаштування звуку',
                  'Sound settings',
                ),
          icon: Icon(
            muted
                ? Icons.notifications_off_outlined
                : Icons.notifications_outlined,
            color: _gold,
          ),
          onPressed: !ready
              ? null
              : () async {
                  if (!current()) return;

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
                },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // Do not render conversation content until Android confirms FLAG_SECURE.
    if (!_screenProtectionReady) {
      return Scaffold(
        backgroundColor: _background,
        appBar: AppBar(
          leading: const BackButton(),
          title: const Text('ENIGMA'),
        ),
        body: Center(
          child: _screenProtectionFailed
              ? IconButton(
                  tooltip: TemporaryTrustL10n.text('Повторить защиту экрана'),
                  icon: const Icon(Icons.refresh, color: _gold),
                  onPressed: () {
                    setState(() => _screenProtectionFailed = false);
                    unawaited(_enableScreenProtection());
                  },
                )
              : const CircularProgressIndicator(color: _gold),
        ),
      );
    }
    return Scaffold(
      backgroundColor: _background,
      appBar: AppBar(
        leading: const BackButton(),
        title: Row(
          children: [
            _peerAvatarWidget(42),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  InkWell(
                    onTap: _showPeerProfileDetails,
                    child: Text(
                      _peerTitle,
                      style: const TextStyle(fontSize: 17),
                    ),
                  ),
                  Text(
                    _aliasSubtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: _gold),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          _buildEnigmaMuteBell(),
          PopupMenuButton<String>(
            onSelected: (value) {
              if (value == 'my_alias' && mounted) {
                showDialog<void>(
                  context: context,
                  builder: (dialogContext) => AlertDialog(
                    title: Text(
                      _aliasLabel(
                        'Ваш псевдоним',
                        'Ваш псевдонім',
                        'Your alias',
                      ),
                    ),
                    content: Text(
                      _myAlias ??
                          _aliasLabel(
                            'Не выбран',
                            'Не вибрано',
                            'Not selected',
                          ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(dialogContext).pop(),
                        child: const Text('OK'),
                      ),
                    ],
                  ),
                );
              }
              if (value == 'profile') _askForProfile();
              if (value == 'leave') Navigator.of(context).pop();
              if (value == 'end') _endChat();
            },
            itemBuilder: (_) => [
              PopupMenuItem<String>(
                value: 'my_alias',
                child: Text(
                  _aliasLabel('Мой псевдоним', 'Мій псевдонім', 'My alias'),
                ),
              ),
              PopupMenuItem(
                value: 'profile',
                child: TemporaryTrustText('Запросить профиль'),
              ),
              PopupMenuItem(
                value: 'leave',
                child: TemporaryTrustText('Свернуть чат (не завершать)'),
              ),
              PopupMenuItem(
                value: 'end',
                child: TemporaryTrustText('Завершить чат для обоих'),
              ),
            ],
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                child: _trustCard(
                  child: Row(
                    children: [
                      const Icon(Icons.timer_outlined, color: _gold),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TemporaryTrustText(
                          _enigmaRemainingLabel,
                          style: const TextStyle(
                            color: _gold,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const Icon(
                        Icons.lock_outline_rounded,
                        color: _gold,
                        size: 17,
                      ),
                      const SizedBox(width: 5),
                      const TemporaryTrustText(
                        'E2EE',
                        style: TextStyle(
                          color: _gold,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_waitingRegularChatReply &&
                  !_regularChatAccepted &&
                  _hub.find(widget.sessionId)?.regularOutgoingRequestId != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: _trustCard(
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _aliasLabel(
                              'Ожидаем согласие собеседника',
                              'Очікуємо згоду співрозмовника',
                              'Waiting for consent',
                            ),
                            style: const TextStyle(color: _gold),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, color: _gold),
                          tooltip: _aliasLabel(
                            'Отменить запрос',
                            'Скасувати запит',
                            'Cancel request',
                          ),
                          onPressed: _live ? _cancelRegularRequest : null,
                        ),
                      ],
                    ),
                  ),
                ),
              if (_waitingForProfile && _peerSharedUsername == null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: _trustCard(
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _aliasLabel(
                              'Ожидаем раскрытия профиля',
                              'Очікуємо розкриття профілю',
                              'Waiting for profile disclosure',
                            ),
                            style: const TextStyle(color: _gold),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, color: _gold),
                          tooltip: _aliasLabel(
                            'Отменить запрос',
                            'Скасувати запит',
                            'Cancel request',
                          ),
                          onPressed: _live && !_sending
                              ? _cancelProfileRequest
                              : null,
                        ),
                      ],
                    ),
                  ),
                ),
              if (_pausedUntilReply)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: _trustCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const TemporaryTrustText(
                          'Вы приостановили отправку сообщений',
                          style: TextStyle(color: Colors.white),
                        ),
                        TextButton(
                          onPressed: () =>
                              setState(() => _pausedUntilReply = false),
                          child: const TemporaryTrustText(
                            'Продолжить анонимно',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_status != 'Защищённое соединение' &&
                  _status != 'Сообщение отправлено • E2EE')
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 3,
                  ),
                  child: TemporaryTrustText(
                    _status,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ),
              if (_enigmaNotice != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 5, 12, 5),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: _surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: _gold),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.check_circle_outline, color: _gold),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            TemporaryTrustL10n.text(_enigmaNotice!),
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: _messages.isEmpty
                    ? const Center(
                        child: TemporaryTrustText(
                          'Начните общение. Ваш профиль пока скрыт.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white70),
                        ),
                      )
                    : ListView.builder(
                        controller: _chatScrollController,
                        padding: const EdgeInsets.all(12),
                        itemCount: _messages.length,
                        itemBuilder: (context, index) {
                          final item = _messages[index];
                          return Align(
                            alignment: item.outgoing
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 300),
                              margin: EdgeInsets.only(
                                bottom: item.system ? 12 : 7,
                              ),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: item.system ? _background : null,
                                gradient: item.system
                                    ? null
                                    : LinearGradient(
                                        colors: item.outgoing
                                            ? const [
                                                Color(0xFFE3C88B),
                                                Color(0xFFC39B53),
                                              ]
                                            : const [
                                                Color(0xFF23364D),
                                                Color(0xFF18283B),
                                              ],
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                      ),
                                border: Border.all(
                                  color: item.system
                                      ? _gold.withValues(alpha: .35)
                                      : item.outgoing
                                      ? _gold
                                      : _gold.withValues(alpha: .10),
                                ),
                                borderRadius: item.system
                                    ? BorderRadius.circular(12)
                                    : BorderRadius.only(
                                        topLeft: const Radius.circular(18),
                                        topRight: const Radius.circular(18),
                                        bottomLeft: Radius.circular(
                                          item.outgoing ? 18 : 5,
                                        ),
                                        bottomRight: Radius.circular(
                                          item.outgoing ? 5 : 18,
                                        ),
                                      ),
                              ),
                              child: Text(
                                item.system
                                    ? TemporaryTrustL10n.text(item.text)
                                    : item.text,
                                style: TextStyle(
                                  color: item.system
                                      ? _gold
                                      : (item.outgoing
                                            ? _background
                                            : Colors.white),
                                  fontSize: item.system ? 13 : 15,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (_newMessagesBelow)
                Center(
                  child: TextButton.icon(
                    onPressed: () {
                      setState(() => _newMessagesBelow = false);
                      _scrollToLatest();
                    },
                    icon: const Icon(Icons.arrow_downward_rounded),
                    label: const TemporaryTrustText('Новые сообщения'),
                    style: TextButton.styleFrom(
                      foregroundColor: _gold,
                      backgroundColor: _surface,
                    ),
                  ),
                ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: CallbackShortcuts(
                          bindings: _isWindows
                              ? <ShortcutActivator, VoidCallback>{
                                  const SingleActivator(
                                    LogicalKeyboardKey.enter,
                                    includeRepeats: false,
                                  ): _submitWithEnter,
                                  const SingleActivator(
                                    LogicalKeyboardKey.numpadEnter,
                                    includeRepeats: false,
                                  ): _submitWithEnter,
                                }
                              : const <ShortcutActivator, VoidCallback>{},
                          child: TextField(
                            controller: _messageController,
                            focusNode: _messageFocusNode,
                            enabled:
                                _live &&
                                !_pausedUntilReply &&
                                (!_sending || _isWindows),
                            readOnly: _isWindows && _sending,
                            style: const TextStyle(color: Colors.white),
                            maxLines: 4,
                            minLines: 1,
                            decoration: InputDecoration(
                              hintText: _pausedUntilReply
                                  ? TemporaryTrustL10n.text(
                                      'Ожидаем ответ на запрос',
                                    )
                                  : TemporaryTrustL10n.text('Сообщение'),

                              filled: true,
                              fillColor: const Color(0xFF162539),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 14,
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: const BorderSide(
                                  color: Color(0xFF786744),
                                  width: 1,
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: const BorderSide(
                                  color: _gold,
                                  width: 2,
                                ),
                              ),
                              disabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: const BorderSide(
                                  color: Colors.white24,
                                ),
                              ),
                            ),
                            onSubmitted: (_) => _send(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        style: IconButton.styleFrom(
                          backgroundColor: _gold,
                          foregroundColor: _background,
                          disabledBackgroundColor: const Color(0xFF344055),
                          disabledForegroundColor: Colors.white38,
                          minimumSize: const Size(48, 48),
                          shape: const CircleBorder(),
                        ),
                        onPressed: _live && !_sending && !_pausedUntilReply
                            ? _send
                            : null,
                        icon: const Icon(Icons.send_rounded),
                        tooltip: TemporaryTrustL10n.text('Отправить сообщение'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          if (_incomingRegularChatOffer &&
              !_incomingProfileRequest &&
              _live) ...[
            const ModalBarrier(dismissible: false, color: Colors.black54),
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                    child: _trustCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const TemporaryTrustText(
                            'Собеседник предлагает перейти в обычный чат FENYVO',
                            style: TextStyle(
                              color: _gold,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            _aliasLabel(
                              'После взаимного согласия ENIGMA завершится у обоих. Временная переписка будет удалена.',
                              'Після взаємної згоди ENIGMA завершиться в обох. Тимчасове листування буде видалено.',
                              'After mutual consent, ENIGMA will close for both participants. Temporary messages will be deleted.',
                            ),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton(
                                  onPressed: _live && !_waitingRegularChatReply
                                      ? () {
                                          SocketService.instance
                                              .respondEnigmaRegularChat(
                                                widget.sessionId,
                                                requestId: _hub
                                                    .find(widget.sessionId)
                                                    ?.regularIncomingRequestId,
                                                accepted: true,
                                              );
                                          setState(
                                            () =>
                                                _waitingRegularChatReply = true,
                                          );
                                        }
                                      : null,
                                  child: const TemporaryTrustText('Принять'),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OutlinedButton(
                                  onPressed: _live && !_waitingRegularChatReply
                                      ? () {
                                          SocketService.instance
                                              .respondEnigmaRegularChat(
                                                widget.sessionId,
                                                requestId: _hub
                                                    .find(widget.sessionId)
                                                    ?.regularIncomingRequestId,
                                                accepted: false,
                                              );
                                          setState(
                                            () =>
                                                _waitingRegularChatReply = true,
                                          );
                                        }
                                      : null,
                                  child: const TemporaryTrustText('Отклонить'),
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
            ),
          ],
          if (_incomingProfileRequest && _live) ...[
            const ModalBarrier(dismissible: false, color: Colors.black54),
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                    child: _trustCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.person_outline_rounded, color: _gold),
                              SizedBox(width: 10),
                              Expanded(
                                child: TemporaryTrustText(
                                  'Собеседник просит показать профиль',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton(
                                  onPressed: _live && !_sending
                                      ? _revealMyProfile
                                      : null,
                                  style: FilledButton.styleFrom(
                                    backgroundColor: _gold,
                                    foregroundColor: _background,
                                  ),
                                  child: const TemporaryTrustText(
                                    'Показать профиль',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OutlinedButton(
                                  onPressed: _live && !_sending
                                      ? _declineProfile
                                      : null,
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: _gold,
                                    side: const BorderSide(color: _gold),
                                  ),
                                  child: const TemporaryTrustText('Отклонить'),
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
            ),
          ],
        ],
      ),
    );
  }
}
