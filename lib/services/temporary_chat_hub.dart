import 'dart:io';

import 'fenyvo_sound_service.dart';
import 'enigma_hd_avatar_protocol.dart';
import 'enigma_hd_avatar_receipt.dart';
import 'temporary_recovery_store.dart';

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';

import 'socket_service.dart';
import 'app_visibility.dart';
import 'chat_mute_policy.dart';
import 'chat_mute_store.dart';
import 'notification_service.dart';
import 'temporary_chat_history_store.dart';
import 'crypto/temporary_signal_e2ee_service.dart';
import 'temporary_trust_message.dart';
import '../screens/temporary_chat_ui_guard.dart';

/// Short-lived in-memory UI state, never persistent plaintext storage.
/// Server access and E2EE keys remain authoritative. No auto-rejoin is sent.
class TemporaryChatHub extends ChangeNotifier {
  TemporaryChatHub._();
  static final TemporaryChatHub instance = TemporaryChatHub._();

  bool _subscribed = false;
  String? _accountId;
  String? _owner;
  int? _generation;
  final Map<String, TemporaryChatRecord> _records = {};
  final Set<String> _pendingApprovals = {};

  // Volatile notification receipts; never persisted or transmitted.
  final Map<String, DateTime> _enigmaNotificationReceipts = {};

  bool _claimEnigmaNotification(String kind, String id, DateTime expiry) {
    if (!_sameAccount) return false;

    final now = DateTime.now().toUtc();
    if (!expiry.isAfter(now)) return false;

    _enigmaNotificationReceipts.removeWhere((_, until) => !until.isAfter(now));

    final key = '$kind:$id';

    if (_enigmaNotificationReceipts.containsKey(key)) {
      return false;
    }

    if (_enigmaNotificationReceipts.length >= 1024) {
      return false;
    }

    _enigmaNotificationReceipts[key] = expiry.toUtc();
    return true;
  }

  final Map<String, DateTime> _directInvites = {};
  final Set<String> _closedDirectInviteTokens = {};
  final TemporaryChatHistoryStore _historyStore = TemporaryChatHistoryStore();
  final Map<String, Future<void>> _historyJobs = {};
  final Map<String, int> _historyEpoch = {};
  final Set<String> _restored = {};
  int _accountEpoch = 0;

  String _historyJobKey(String account, String id, String role) =>
      '$account/$id/$role';

  void _queue(String key, Future<void> Function() action) {
    final previous = _historyJobs[key] ?? Future<void>.value();
    final job = previous.catchError((Object _) {}).then((_) => action());
    _historyJobs[key] = job.catchError((Object _) {});
  }

  void _saveHistory(TemporaryChatRecord r) {
    if (!_sameAccount ||
        r.deliveryProtocolVersion == 2 ||
        !r.activeAt(DateTime.now()))
      return;
    final account = _accountId!;
    final key = _historyJobKey(account, r.sessionId, r.role);
    final epoch = _historyEpoch[key] ?? 0;
    final generation = _accountEpoch;
    final expiry = r.expiresAt;
    final lines = r.messages
        .where((m) => !m.system)
        .map(
          (m) => TemporaryHistoryLine(
            text: m.text,
            outgoing: m.outgoing,
            timestamp: m.timestamp ?? DateTime.now().toUtc(),
          ),
        )
        .toList(growable: false);
    _queue(key, () async {
      if (generation != _accountEpoch ||
          epoch != (_historyEpoch[key] ?? 0) ||
          !_sameAccount ||
          _records[r.sessionId] != r)
        return;
      await _historyStore.save(
        accountId: account,
        sessionId: r.sessionId,
        role: r.role,
        expiresAt: expiry,
        lines: lines,
      );
    });
  }

  void _restoreHistory(TemporaryChatRecord r) {
    if (r.deliveryProtocolVersion == 2) return;
    final account = _accountId;
    if (account == null || !_sameAccount) return;
    final key = _historyJobKey(account, r.sessionId, r.role);
    if (!_restored.add(key)) return;
    final generation = _accountEpoch;
    final epoch = _historyEpoch[key] ?? 0;
    _queue(key, () async {
      if (!_sameAccount ||
          generation != _accountEpoch ||
          epoch != (_historyEpoch[key] ?? 0) ||
          _records[r.sessionId] != r)
        return;
      // A server-accepted UI record alone cannot unlock old plaintext.
      // Require the pre-existing local Signal identity AND peer ratchet.
      final hasSignal = await TemporarySignalE2eeService(accountId: account)
          .hasExistingRecoveryState(r.sessionId, r.role);
      if (!hasSignal ||
          !_sameAccount ||
          generation != _accountEpoch ||
          epoch != (_historyEpoch[key] ?? 0) ||
          _records[r.sessionId] != r)
        return;
      final saved = await _historyStore.read(
        accountId: account,
        sessionId: r.sessionId,
        role: r.role,
      );
      if (!_sameAccount ||
          generation != _accountEpoch ||
          epoch != (_historyEpoch[key] ?? 0) ||
          _records[r.sessionId] != r ||
          !r.expiresAt.isAfter(DateTime.now()))
        return;
      if (saved.isEmpty) return;
      // Messages arriving while reading secure storage must not disappear.
      final live = List<TemporaryChatLine>.from(r.messages);
      r.messages
        ..clear()
        ..addAll(
          saved.map(
            (m) => TemporaryChatLine(
              text: m.text,
              outgoing: m.outgoing,
              timestamp: m.timestamp,
            ),
          ),
        )
        ..addAll(live);
      if (r.messages.length > 200) {
        r.messages.removeRange(0, r.messages.length - 200);
      }
      notifyListeners();
    });
  }

  void _deleteHistory(String id, String role) {
    final account = _accountId;
    if (account == null) return;
    final key = _historyJobKey(account, id, role);
    _historyEpoch[key] = (_historyEpoch[key] ?? 0) + 1;
    _restored.remove(key);
    _queue(
      key,
      () => _historyStore.delete(accountId: account, sessionId: id, role: role),
    );
  }

  void attach() {
    if (_subscribed) return;
    SocketService.instance.addMessageHandler(_receive);
    _subscribed = true;
    _scope();
  }

  final Set<String> _reconcilingV2 = <String>{};
  String? _completedV2Scope;

  Future<void> _reconcileV2Scope() async {
    const enabled = bool.fromEnvironment('FENYVO_ENIGMA_V2_TEST');
    if (!enabled || !_sameAccount) return;
    final account = _accountId!;
    final epoch = _accountEpoch;
    final key = account + ':' + epoch.toString();
    if (_completedV2Scope == key || !_reconcilingV2.add(key)) return;
    bool current() =>
        _sameAccount && _accountId == account && _accountEpoch == epoch;
    try {
      final socket = SocketService.instance;
      final sessions = await socket.fetchConfirmedTemporarySessions(
        includeV2: true,
      );
      if (sessions == null || !current()) return;
      final local = await TemporaryRecoveryStore().read(account);
      if (!current()) return;
      final confirmed = TemporaryRecoveryCodec.confirmedV2(
        local,
        sessions,
        DateTime.now().toUtc(),
      );
      var complete = true;
      for (final entry in confirmed) {
        if (!current()) return;
        if (!await restoreConfirmedV2(entry)) complete = false;
      }
      if (!current()) return;
      await socket.reconcileConfirmedEnigmaV2();
      if (!current()) return;
      socket.requestPendingTemporaryJoins(includeV2: true);
      if (complete) _completedV2Scope = key;
    } catch (_) {
      // Fail closed. Retain recovery metadata for the next attempt.
    } finally {
      _reconcilingV2.remove(key);
    }
  }

  void _scope() {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;
    if (account == null || owner == null || !socket.isAuthenticated) return;
    if (_accountId != null &&
        (_accountId != account ||
            _owner != owner ||
            _generation != generation)) {
      if (_accountId != account || _owner != owner) {
        _enigmaNotificationReceipts.clear();
      }
      _accountEpoch++;
      for (final record in _records.values) {
        record.clearSensitiveState();
      }
      _records.clear();
      _pendingApprovals.clear();
      _directInvites.clear();
      _closedDirectInviteTokens.clear();
      _restored.clear();
    }
    _accountId = account;
    _owner = owner;
    _generation = generation;
    unawaited(_reconcileV2Scope());
  }

  bool get _sameAccount {
    final s = SocketService.instance;
    return s.isAuthenticated &&
        _accountId != null &&
        _accountId == s.currentAccountId &&
        _owner == s.currentUser &&
        _generation == s.deviceTransferSessionGeneration;
  }

  Future<void> _clearTerminalMutePreference(String sessionId) async {
    final account = _accountId;

    if (!_sameAccount ||
        account == null ||
        account.isEmpty ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId)) {
      return;
    }

    try {
      await ChatMuteStore().clearEndedEnigmaSession(
        accountId: account,
        sessionId: sessionId,
      );
    } catch (_) {
      // Preference cleanup must never interrupt secure revocation.
      // Do not log account or session identifiers.
    }
  }

  List<TemporaryChatRecord> get active {
    _scope();
    if (!_sameAccount) return const [];
    final now = DateTime.now();
    final expired = _records.entries
        .where((entry) => !entry.value.activeAt(now))
        .toList();
    for (final entry in expired) {
      entry.value.clearSensitiveState();
      _records.remove(entry.key);
      _deleteHistory(entry.key, entry.value.role);
      unawaited(_clearTerminalMutePreference(entry.key));
    }
    return _records.values.where((record) => record.transportReady).toList()
      ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
  }

  List<Map<String, dynamic>> get incomingDirectInvites {
    _scope();
    if (!_sameAccount) return const [];
    _directInvites.removeWhere((_, d) => !d.isAfter(DateTime.now().toUtc()));
    return _directInvites.entries
        .map(
          (e) => <String, dynamic>{
            'token': e.key,
            'expiresAt': e.value.toIso8601String(),
          },
        )
        .toList();
  }

  bool wasDirectInviteClosed(String token) {
    _scope();
    return _sameAccount &&
        _closedDirectInviteTokens.contains(token.trim().toLowerCase());
  }

  void dismissDirectInvite(String token) {
    _scope();
    if (_sameAccount && _directInvites.remove(token) != null) notifyListeners();
  }

  int get activeCount => active.length;
  int get pendingCount {
    _scope();
    return _sameAccount ? _pendingApprovals.length : 0;
  }

  void clearPending() {
    _pendingApprovals.clear();
    notifyListeners();
  }

  int get unreadCount => active.fold(0, (sum, r) => sum + r.unread);

  // Generic push hints must never select an arbitrary conversation.
  TemporaryChatRecord? resolveUniqueUnreadNotificationTarget() {
    _scope();
    if (!_sameAccount) return null;

    final candidates = active
        .where((record) => record.unread > 0)
        .toList(growable: false);

    if (candidates.length != 1) return null;

    final candidate = candidates.single;
    final current = find(candidate.sessionId);

    if (!_sameAccount ||
        current == null ||
        !identical(current, candidate) ||
        current.unread <= 0) {
      return null;
    }

    return current;
  }

  TemporaryChatRecord? find(String id) {
    _scope();
    if (!_sameAccount) return null;
    final r = _records[id];
    if (r == null || !r.transportReady || !r.activeAt(DateTime.now()))
      return null;
    return r;
  }

  void register({
    required String sessionId,
    required String role,
    required DateTime expiresAt,
  }) {
    attach();
    _scope();
    if (!_sameAccount ||
        !TemporaryChatUiGuard.validSession(sessionId, role) ||
        !expiresAt.isAfter(DateTime.now()))
      return;
    final old = _records[sessionId];
    if (old != null) {
      if (old.role != role || old.deliveryProtocolVersion != 1) return;
      old.expiresAt = expiresAt;
    } else {
      _records[sessionId] = TemporaryChatRecord(sessionId, role, expiresAt);
    }
    _restoreHistory(_records[sessionId]!);
    notifyListeners();
  }

  /// Remove UI state only after a positive server revocation or its
  /// authenticated peer notification. Never use this for the Back button.
  void removeServerEnded(String sessionId) {
    _scope();
    if (!_sameAccount || !RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId)) return;
    final old = _records.remove(sessionId);
    unawaited(_clearTerminalMutePreference(sessionId));
    old?.clearSensitiveState();
    if (old != null) {
      _deleteHistory(sessionId, old.role);
      notifyListeners();
    }
  }

  final Set<String> _activatingV2 = <String>{};
  final Set<String> _aliasJobs = <String>{};
  Timer? _aliasRetryTimer;
  void _scheduleAliasRetry() {
    if (_aliasRetryTimer?.isActive == true) return;
    _aliasRetryTimer = Timer(const Duration(seconds: 15), () {
      _aliasRetryTimer = null;
      if (!_sameAccount) return;
      for (final record in _records.values.toList()) {
        if (record.transportReady &&
            record.activeAt(DateTime.now()) &&
            record.deliveryProtocolVersion == 2 &&
            record.myAlias != null &&
            !record.aliasHistoryConfirmed) {
          unawaited(syncSessionAlias(record.sessionId));
        }
      }
    });
  }

  Future<void> syncSessionAlias(String id) async {
    final record = find(id);
    final account = _accountId;
    final epoch = _accountEpoch;
    if (record == null ||
        account == null ||
        record.deliveryProtocolVersion != 2)
      return;
    final key = _historyJobKey(account, id, record.role);
    if (!_aliasJobs.add(key)) return;
    if (record.aliasHistoryConfirmed) {
      _aliasJobs.remove(key);
      return;
    }
    bool current() =>
        _sameAccount &&
        _accountEpoch == epoch &&
        identical(_records[id], record) &&
        record.transportReady &&
        record.activeAt(DateTime.now());
    try {
      var alreadySent = false;
      for (final outgoing in [false, true]) {
        final rows = await _historyStore.readDelivery(
          accountId: account,
          sessionId: id,
          role: record.role,
          expiresAt: record.actualExpiry,
          unlimited: record.unlimited,
          outgoing: outgoing,
          isCurrent: current,
        );
        if (!current()) return;
        for (final row in rows) {
          final control = TemporaryTrustMessage.parse(row['text'] ?? '');
          if (control?.kind != TemporaryTrustKind.alias) continue;
          if (outgoing) {
            record.myAlias ??= control!.username;
            if (record.myAlias == control!.username) alreadySent = true;
          } else {
            record.peerAlias ??= control!.username;
          }
        }
      }
      if (!current()) return;
      notifyListeners();
      final alias = record.myAlias;
      if (alreadySent) record.aliasHistoryConfirmed = true;
      if (alias == null || alreadySent) return;
      _scheduleAliasRetry();
      final text = TemporaryTrustMessage.aliasTextFor(alias);
      if (text == null || !current()) return;
      await SocketService.instance.sendTemporaryEncryptedMessage(
        sessionId: id,
        role: record.role,
        text: text,
        messageId: 'alias_v1_' + id + '_' + record.role,
      );
    } catch (_) {
      // Keep the saved selection for a later attempt.
      if (current()) _scheduleAliasRetry();
    } finally {
      _aliasJobs.remove(key);
    }
  }

  Future<void> _activateConfirmedV2Event(Map<String, dynamic> data) async {
    const enabled = bool.fromEnvironment('FENYVO_ENIGMA_V2_TEST');
    if (!enabled ||
        !_sameAccount ||
        data['deliveryProtocolVersion'] != 2 ||
        data['asyncVersion'] != 1)
      return;
    final id = data['sessionId'];
    final role = data['role'];
    if (id is! String ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
        (role != 'owner' && role != 'guest') ||
        _records.containsKey(id))
      return;
    final account = _accountId!;
    final epoch = _accountEpoch;
    final activationKey = account + ':' + id;
    if (!_activatingV2.add(activationKey)) return;
    bool current() =>
        _sameAccount && _accountId == account && _accountEpoch == epoch;
    try {
      final buffered = <Map<String, dynamic>>[];
      var registered = false;
      void receive(Map<String, dynamic> payload) {
        if (!current()) return;
        if (!registered) {
          if (buffered.length < 512)
            buffered.add(Map<String, dynamic>.from(payload));
          return;
        }
        _receive({
          'type': 'temporary_message',
          'data': {...payload, 'role': role},
        });
      }

      final socket = SocketService.instance;
      final activated = await socket.activateNewlyBootstrappedEnigmaV2(
        sessionId: id,
        onMessage: receive,
      );
      if (!activated || !current()) return;
      final local = await TemporaryRecoveryStore().read(account);
      if (!current()) return;
      final matches = local
          .where(
            (entry) =>
                entry.sessionId == id &&
                entry.role == role &&
                entry.deliveryProtocolVersion == 2 &&
                entry.validAt(DateTime.now().toUtc()),
          )
          .toList();
      if (matches.length != 1 || _records.containsKey(id)) return;
      final entry = matches.single;
      _records[id] = TemporaryChatRecord(
        id,
        entry.role,
        entry.expiresAt,
        deliveryProtocolVersion: 2,
        unlimited: entry.unlimited,
      );
      _records[id]!.myAlias = entry.localAlias;
      registered = true;
      for (final payload in buffered) {
        if (!current() || !_records.containsKey(id)) break;
        receive(payload);
      }
      buffered.clear();
      if (current()) {
        // Notify the guest only after secure activation and registration.
        if (Platform.isWindows &&
            role == 'guest' &&
            current() &&
            find(id) != null &&
            _claimEnigmaNotification(
              'ready',
              id,
              DateTime.now().toUtc().add(const Duration(hours: 24)),
            )) {
          unawaited(
            _notifyEnigmaInviteWithMute(
              kind: 'ready',
              eventCurrent: () =>
                  current() && (find(id)?.activeAt(DateTime.now()) ?? false),
            ),
          );
        }
        notifyListeners();
        unawaited(syncSessionAlias(id));
      }
    } catch (_) {
      // Retain secure recovery metadata. Never fall back to legacy keys.
    } finally {
      _activatingV2.remove(activationKey);
    }
  }

  Future<bool> restoreConfirmedV2(TemporaryRecoveryEntry entry) async {
    attach();
    _scope();
    if (!_sameAccount ||
        entry.deliveryProtocolVersion != 2 ||
        !entry.validAt(DateTime.now().toUtc()))
      return false;
    final account = _accountId!;
    final epoch = _accountEpoch;
    final socket = SocketService.instance;
    bool current() =>
        _sameAccount &&
        _accountId == account &&
        _accountEpoch == epoch &&
        entry.validAt(DateTime.now().toUtc());
    final existing = _records[entry.sessionId];
    if (existing != null)
      return existing.transportReady &&
          existing.deliveryProtocolVersion == 2 &&
          existing.role == entry.role &&
          existing.activeAt(DateTime.now());
    final local = await TemporaryRecoveryStore().read(account);
    if (!current()) return false;
    final matched = local
        .where(
          (item) =>
              item.sessionId == entry.sessionId &&
              item.role == entry.role &&
              item.deliveryProtocolVersion == 2 &&
              item.unlimited == entry.unlimited &&
              item.actualExpiry == entry.actualExpiry &&
              item.validAt(DateTime.now().toUtc()),
        )
        .toList();
    if (matched.length != 1 || _records.containsKey(entry.sessionId))
      return false;
    final record = TemporaryChatRecord(
      entry.sessionId,
      entry.role,
      entry.expiresAt,
      deliveryProtocolVersion: 2,
      unlimited: entry.unlimited,
    );
    record.myAlias = matched.single.localAlias;
    record.transportReady = false;
    final buffered = <Map<String, dynamic>>[];
    _records[entry.sessionId] = record;
    bool bound() => current() && identical(_records[entry.sessionId], record);
    try {
      final ready = await socket.activateConfirmedEnigmaV2(
        sessionId: entry.sessionId,
        role: entry.role,
        localConsentCurrent: bound,
        onMessage: (payload) {
          if (!bound()) return;
          if (!record.transportReady) {
            if (buffered.length < 512)
              buffered.add(Map<String, dynamic>.from(payload));
            return;
          }
          _receive({
            'type': 'temporary_message',
            'data': {...payload, 'role': entry.role},
          });
        },
      );
      if (!ready || !bound()) {
        if (identical(_records[entry.sessionId], record))
          _records.remove(entry.sessionId);
        return false;
      }
      record.transportReady = true;
      for (final payload in buffered) {
        if (!bound()) break;
        _receive({
          'type': 'temporary_message',
          'data': {...payload, 'role': entry.role},
        });
      }
      buffered.clear();
      notifyListeners();
      unawaited(syncSessionAlias(entry.sessionId));
      return true;
    } catch (_) {
      if (identical(_records[entry.sessionId], record))
        _records.remove(entry.sessionId);
      return false;
    }
  }

  void clearRegularChatOffer(String id) {
    final record = find(id);
    if (record == null || !record.regularChatOfferPending) return;
    record.regularChatOfferPending = false;
    notifyListeners();
  }

  void viewing(String id, bool isViewing) {
    final r = find(id);
    if (r == null) return;
    r.viewing = isViewing;
    if (isViewing) r.unread = 0;
    notifyListeners();
  }

  void outgoing(String id, String text, {bool system = false}) {
    final r = find(id);
    if (r == null) return;
    _append(r, TemporaryChatLine(text: text, outgoing: true, system: system));
  }

  void system(String id, String text, {bool outgoing = false}) {
    final r = find(id);
    if (r == null) return;
    _append(r, TemporaryChatLine(text: text, outgoing: outgoing, system: true));
  }

  void _append(TemporaryChatRecord r, TemporaryChatLine line) {
    if (!r.activeAt(DateTime.now())) return;
    r.messages.add(line);
    if (r.messages.length > 200) r.messages.removeAt(0);
    r.lastActivity = DateTime.now();
    if (!line.outgoing &&
        AppVisibility.shouldNotify(
          foreground: AppVisibility.instance.foreground,
          sameChat: r.viewing,
        ))
      r.unread++;
    if (!line.system) _saveHistory(r);
    notifyListeners();
  }

  Future<void> _notifyEnigmaInviteWithMute({
    required String kind,
    required bool Function() eventCurrent,
  }) async {
    final account = _accountId;
    final epoch = _accountEpoch;
    final generation = _generation;

    bool current() =>
        _sameAccount &&
        _accountId == account &&
        _accountEpoch == epoch &&
        _generation == generation &&
        eventCurrent();

    if (account == null || account.isEmpty || !current()) {
      return;
    }

    var silent = true;

    try {
      silent = await ChatMuteStore().globalSilent(
        accountId: account,
        enigma: true,
      );
    } catch (_) {
      // Preserve the visual alert without unexpected sound.
    }

    if (!current()) return;

    try {
      await NotificationService.instance.showEnigmaInviteNotification(
        kind: kind,
        silent: silent,
      );
    } catch (_) {
      // Notification failure must not interrupt delivery.
    }
  }

  Future<void> _notifyEnigmaMessageWithMute(TemporaryChatRecord record) async {
    final account = _accountId;
    final epoch = _accountEpoch;
    final generation = _generation;

    if (account == null) return;

    bool current() =>
        _sameAccount &&
        _accountId == account &&
        _accountEpoch == epoch &&
        _generation == generation &&
        identical(find(record.sessionId), record) &&
        record.activeAt(DateTime.now());

    if (!current()) return;

    bool silent = false;

    try {
      silent = !await ChatMuteStore().allowsSound(
        accountId: account,
        scope: ChatMuteScope.enigma,
        chatId: record.sessionId,
        now: DateTime.now(),
      );
    } catch (_) {
      // Preserve visual delivery without unexpected audio
      // when notification preferences cannot be read.
      silent = true;
    }

    if (!current()) return;

    final foreground = await AppVisibility.instance.actualForeground();

    if (!current()) return;

    if (!AppVisibility.shouldNotify(
      foreground: foreground,
      sameChat: record.viewing,
    )) {
      if (!silent) {
        unawaited(
          FenyvoSoundService.instance.playChat(
            FenyvoSound.enigmaIncoming,
            scope: ChatMuteScope.enigma,
            chatId: record.sessionId,
            eventCurrent: () => current() && record.viewing,
          ),
        );
      }
      return;
    }

    try {
      await NotificationService.instance.showEnigmaMessageNotification(
        silent: silent,
      );
    } catch (_) {
      // Notification failure must not interrupt messaging.
      // Never log message content or session identifiers.
    }
  }

  void _receive(Map<String, dynamic> event) {
    // No raw ciphertext is handled here: SocketService notifies only after decrypt.
    _scope();
    if (!_sameAccount) return;
    if (event['type'] == 'enigma_v2_activation_required') {
      final raw = event['data'];
      if (raw is Map) {
        unawaited(_activateConfirmedV2Event(Map<String, dynamic>.from(raw)));
      }
      return;
    }
    if (event['type'] == 'enigma_direct_invite_closed') {
      final data = event['data'];
      if (data is! Map) return;
      final token = data['token']?.toString().trim().toLowerCase() ?? '';
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(token)) return;
      _closedDirectInviteTokens.add(token);
      if (_closedDirectInviteTokens.length > 128) {
        _closedDirectInviteTokens.remove(_closedDirectInviteTokens.first);
      }
      _directInvites.remove(token);
      notifyListeners();
      return;
    }
    if (event['type'] == 'enigma_direct_invite_pending_list') {
      final raw = event['data'];
      if (raw is! Map || raw['requests'] is! List) return;
      final next = <String, DateTime>{};
      for (final item in raw['requests'] as List) {
        if (item is! Map) continue;
        final token = item['token']?.toString().trim().toLowerCase() ?? '';
        final expiry = DateTime.tryParse(item['expiresAt']?.toString() ?? '')
            ?.toUtc();
        if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(token) ||
            expiry == null ||
            !expiry.isAfter(DateTime.now().toUtc()))
          continue;
        next[token] = expiry;
        if (next.length >= 30) break;
      }
      _directInvites
        ..clear()
        ..addAll(next);
      notifyListeners();
      return;
    }
    if (event['type'] == 'enigma_direct_invite_received') {
      final data = event['data'];
      if (data is! Map) return;
      final token = data['token']?.toString().toLowerCase() ?? '';
      final expiry = DateTime.tryParse(data['expiresAt']?.toString() ?? '')
          ?.toUtc();
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(token) ||
          expiry == null ||
          !expiry.isAfter(DateTime.now().toUtc()))
        return;
      if (_closedDirectInviteTokens.contains(token)) return;
      final isNewInvite = !_directInvites.containsKey(token);
      _directInvites[token] = expiry;
      if (Platform.isWindows &&
          isNewInvite &&
          _claimEnigmaNotification('invite', token, expiry)) {
        unawaited(
          _notifyEnigmaInviteWithMute(
            kind: 'invite',
            eventCurrent: () =>
                _directInvites[token] == expiry &&
                expiry.isAfter(DateTime.now()) &&
                !_closedDirectInviteTokens.contains(token),
          ),
        );
      }
      if (_directInvites.length > 30)
        _directInvites.remove(_directInvites.keys.first);
      notifyListeners();
      return;
    }
    if (event['type'] == 'temporary_contact_join_request') {
      final data = event['data'];
      if (data is Map) {
        final id = data['requestId']?.toString() ?? '';
        if (RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
          final isNewApproval = _pendingApprovals.add(id);
          final token = data['token']?.toString() ?? '';
          final expiry = DateTime.tryParse(data['expiresAt']?.toString() ?? '');
          if (Platform.isWindows &&
              isNewApproval &&
              RegExp(r'^[a-f0-9]{64}$').hasMatch(token) &&
              expiry != null &&
              expiry.isAfter(DateTime.now()) &&
              _claimEnigmaNotification('approval', id, expiry)) {
            unawaited(
              _notifyEnigmaInviteWithMute(
                kind: 'approval',
                eventCurrent: () =>
                    _pendingApprovals.contains(id) &&
                    expiry.isAfter(DateTime.now()),
              ),
            );
          }
          notifyListeners();
        }
      }
      return;
    }
    if (event['type'] == 'temporary_contact_pending_list') {
      final data = event['data'];
      if (data is Map && data['requests'] is List) {
        _pendingApprovals.clear();

        for (final request in data['requests'] as List) {
          if (request is! Map) continue;
          final id = request['requestId']?.toString() ?? '';
          if (RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) _pendingApprovals.add(id);
        }
        notifyListeners();
      }
      return;
    }
    if (event['type'] == 'temporary_contact_ended') {
      final raw = event['data'];
      if (raw is! Map) return;
      final id = raw['sessionId']?.toString() ?? '';
      // Transported by the authenticated WebSocket, not guest-supplied text.
      removeServerEnded(id);
      return;
    }
    if (event['type'] == 'enigma_regular_chat_offer') {
      final raw = event['data'];
      if (raw is! Map) return;
      final id = raw['sessionId']?.toString() ?? '';
      final record = find(id);
      if (record == null) return;
      record.regularIncomingRequestId = raw['requestId']?.toString();
      record.regularChatOfferPending = true;
      notifyListeners();
      return;
    }
    if (event['type'] == 'enigma_regular_chat_cancel_status') {
      final raw = event['data'];
      if (raw is! Map) return;
      final record = find(raw['sessionId']?.toString() ?? '');
      if (record != null &&
          raw['ok'] == true &&
          raw['cancelled'] == true &&
          record.regularOutgoingRequestId != null &&
          raw['requestId'] == record.regularOutgoingRequestId) {
        record.regularOutgoingRequestId = null;
        notifyListeners();
      }
      return;
    }
    if (event['type'] == 'enigma_regular_chat_request_status' ||
        event['type'] == 'enigma_regular_chat_decision_status' ||
        event['type'] == 'enigma_regular_chat_result') {
      final raw = event['data'];
      if (raw is! Map) return;
      final id = raw['sessionId']?.toString() ?? '';
      final record = find(id);
      if (record == null) return;
      if (event['type'] == 'enigma_regular_chat_request_status' &&
          raw['ok'] == true &&
          raw['pending'] == true) {
        record.regularOutgoingRequestId = raw['requestId']?.toString();
        notifyListeners();
      }
      final responseId = raw['requestId']?.toString();
      final isDecision =
          event['type'] == 'enigma_regular_chat_decision_status' ||
          event['type'] == 'enigma_regular_chat_result';
      if (isDecision && raw['ok'] != false && raw['accepted'] is bool) {
        if (responseId != null &&
            responseId != record.regularIncomingRequestId &&
            responseId != record.regularOutgoingRequestId)
          return;
        if (responseId == null &&
            (record.regularIncomingRequestId != null ||
                record.regularOutgoingRequestId != null))
          return;
      }
      if (raw['ok'] != false &&
          raw['accepted'] is bool &&
          raw['requestId'] != null) {
        if (raw['requestId'] == record.regularOutgoingRequestId)
          record.regularOutgoingRequestId = null;
        if (raw['requestId'] == record.regularIncomingRequestId)
          record.regularIncomingRequestId = null;
      }
      final peer = raw['peer']?.toString().trim() ?? '';
      final confirmed =
          raw['ok'] != false &&
          ((event['type'] == 'enigma_regular_chat_request_status' &&
                  raw['ok'] == true &&
                  raw['connected'] == true) ||
              ((event['type'] == 'enigma_regular_chat_decision_status' ||
                      event['type'] == 'enigma_regular_chat_result') &&
                  raw['accepted'] == true)) &&
          peer.isNotEmpty &&
          peer.toLowerCase() != (_owner?.toLowerCase() ?? '');
      if (confirmed) {
        record.serverConfirmedRegularPeer = peer;
        notifyListeners();
      }
      if (raw['ok'] != false && raw['accepted'] is bool) {
        clearRegularChatOffer(id);
      }
      return;
    }
    if (event['type'] != 'temporary_message') return;
    final raw = event['data'];
    if (raw is! Map) return;
    final data = Map<String, dynamic>.from(raw);
    final id = data['sessionId']?.toString() ?? '';
    final r = find(id);
    if (r == null ||
        !TemporaryChatUiGuard.acceptsMessage(
          sessionId: r.sessionId,
          role: r.role,
          data: data,
        ))
      return;
    final mid = data['messageId']?.toString() ?? '';
    if (mid.isEmpty || !r.seenMessageIds.add(mid)) return;
    if (r.seenMessageIds.length > 500)
      r.seenMessageIds.remove(r.seenMessageIds.first);
    final text = data['text'] as String;

    if (EnigmaHdAvatarReceipt.isReceipt(text)) return;

    if (EnigmaHdAvatarProtocol.isControl(text)) {
      if (r.deliveryProtocolVersion != 2 || !r.activeAt(DateTime.now())) {
        return;
      }

      if (text == EnigmaHdAvatarProtocol.capability) {
        r.peerSupportsHdAvatar = true;
        notifyListeners();
        return;
      }

      if (!r.peerSupportsHdAvatar) return;

      r.onHdAvatarControl?.call(text);
      return;
    }
    final control = TemporaryTrustMessage.parse(text);
    if (control == null) {
      if (TemporaryTrustMessage.looksLikeAliasFrame(text)) return;
      if (TemporaryTrustMessage.looksLikeAvatarFrame(text)) {
        system(id, 'Некорректная E2EE-аватарка отклонена');
        return;
      }
      _append(r, TemporaryChatLine(text: text, outgoing: false));
      unawaited(_notifyEnigmaMessageWithMute(r));
    } else if (control.kind == TemporaryTrustKind.alias) {
      r.peerAlias ??= control.username;
      notifyListeners();
    } else if (control.kind == TemporaryTrustKind.avatarCapability) {
      r.peerSupportsAvatar = true;
      notifyListeners();
    } else if (control.kind == TemporaryTrustKind.avatar) {
      if (r.peerUsername != null &&
          control.username != null &&
          r.peerUsername!.toLowerCase() == control.username!.toLowerCase()) {
        r.peerAvatarBytes = Uint8List.fromList(control.avatarBytes!);
        system(id, 'Собеседник добровольно показал E2EE-аватарку');
      }
    } else if (control.kind == TemporaryTrustKind.request) {
      r.profileRequested = true;
      system(id, 'Собеседник просит показать профиль');
    } else if (control.kind == TemporaryTrustKind.cancelRequest) {
      r.profileRequested = false;
      notifyListeners();
    } else if (control.kind == TemporaryTrustKind.decline) {
      r.profileWaiting = false;
      system(id, 'Собеседник предпочёл остаться анонимным');
    } else if (control.kind == TemporaryTrustKind.reveal) {
      r.peerUsername = control.username;
      r.profileWaiting = false;
      system(id, 'Собеседник добровольно показал имя профиля');
    }
  }

  /// Hides an expired or explicitly ended session in the UI.
  /// This is not a server revoke: no local UI action can pretend to revoke access.
  void hideExpired(String id) {
    final r = _records[id];
    if (r == null || r.activeAt(DateTime.now())) return;
    r.clearSensitiveState();
    _records.remove(id);
    _deleteHistory(id, r.role);
    unawaited(_clearTerminalMutePreference(id));
    notifyListeners();
  }
}

class TemporaryChatRecord {
  TemporaryChatRecord(
    this.sessionId,
    this.role,
    this.expiresAt, {
    this.deliveryProtocolVersion = 1,
    this.unlimited = false,
  });
  final String sessionId;
  final String role;
  DateTime expiresAt;
  final int deliveryProtocolVersion;
  final bool unlimited;
  DateTime? get actualExpiry => unlimited ? null : expiresAt;
  bool activeAt(DateTime now) =>
      !_ended && (unlimited || expiresAt.isAfter(now));
  DateTime lastActivity = DateTime.now();
  final List<TemporaryChatLine> messages = [];
  final Set<String> seenMessageIds = {};
  // Scoped to this live record; durable incoming and outgoing IDs are separate.
  final Set<String> seenDeliveryControls = {};
  int unread = 0;
  bool viewing = false;
  bool profileRequested = false;
  bool profileWaiting = false;
  String? regularIncomingRequestId;
  String? regularOutgoingRequestId;
  bool regularChatOfferPending = false;
  String? serverConfirmedRegularPeer;
  bool myProfileShared = false;
  String? consentedAvatarDigest;
  bool peerSupportsAvatar = false;
  bool peerSupportsHdAvatar = false;
  void Function(String)? onHdAvatarControl;
  String? peerUsername;
  String? myAlias;
  bool aliasHistoryConfirmed = false;
  String? peerAlias;
  String get shortCode => sha256
      .convert(utf8.encode('fenyvo-enigma-display-v1:' + sessionId))
      .toString()
      .substring(0, 6)
      .toUpperCase();
  Uint8List? peerAvatarBytes; // In-memory only: never saved to chat history.

  bool transportReady = true;
  bool _ended = false;

  void clearSensitiveState() {
    _ended = true;
    messages.clear();
    seenMessageIds.clear();
    seenDeliveryControls.clear();
    final avatar = peerAvatarBytes;
    if (avatar != null) avatar.fillRange(0, avatar.length, 0);
    peerAvatarBytes = null;
    peerUsername = null;
    myAlias = null;
    aliasHistoryConfirmed = false;
    peerAlias = null;
    serverConfirmedRegularPeer = null;
    profileRequested = false;
    profileWaiting = false;
    regularIncomingRequestId = null;
    regularOutgoingRequestId = null;
    regularChatOfferPending = false;
    myProfileShared = false;
    peerSupportsAvatar = false;
    consentedAvatarDigest = null;
    peerSupportsHdAvatar = false;
    onHdAvatarControl = null;
    unread = 0;
    viewing = false;
  }
}

class TemporaryChatLine {
  const TemporaryChatLine({
    required this.text,
    required this.outgoing,
    this.system = false,
    this.timestamp,
  });
  final String text;
  final bool outgoing;
  final bool system;
  final DateTime? timestamp;
}
