import 'background_push_account_binding.dart';
import 'background_push_receipt_store.dart';
import 'fenyvo_sound_service.dart';

import 'dart:ui' as push_ui;

import 'package:fenyvo/services/app_language_service.dart' as push_lang;

import 'temporary_recovery_store.dart';
import 'enigma_session_lifetime.dart';

import 'package:synchronized/synchronized.dart' as enigma_sync;

import 'device_transfer_hint_dispatcher.dart';
import 'device_transfer_ack.dart';
import 'crypto/contact_continuity_router.dart';
import 'new_device_transfer_v2_client.dart';

import 'package:fenyvo/services/crypto/private_e2ee_edit_protocol.dart';

import 'dart:math';

import 'package:fenyvo/services/crypto/private_e2ee_edit_delivery_policy.dart';

import 'crypto/e2ee_inbound_policy.dart';
import 'crypto/e2ee_delivery_policy.dart';
import 'socket_login_continuation_guard.dart';
import 'account_identity_state.dart';
import 'crypto/device_transfer_request.dart';
import 'socket_event_generation_guard.dart';
import '../features/messages/domain/message_id_generator.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'firebase_messaging_service.dart';
import 'media_transfer_service.dart';
import 'notification_service.dart';
import 'storage_service.dart';
import 'app_visibility.dart';
import 'chat_mute_policy.dart';
import 'chat_mute_store.dart';
import 'system_call_service.dart';
import 'turn_credential_service.dart';
import 'e2ee_settings_service.dart';
import 'crypto/signal_e2ee_service.dart';
import 'crypto/temporary_signal_e2ee_service.dart' as temp_e2ee;
import 'temporary_e2ee_scope_guard.dart';
import 'temporary_delivery_protocol.dart';
import 'temporary_chat_history_store.dart';
import 'temporary_delivery_receiver.dart';
import 'temporary_receive_transaction.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

enum FenyvoConnectionPhase {
  disconnected,
  connecting,
  authenticating,
  connected,
}

typedef _TemporaryScope = ({
  int generation,
  WebSocketChannel channel,
  String owner,
  String accountId,
});

class SocketService {
  // null means the server did not provide recovery status.
  bool? recoveryConfigured;
  static final SocketService _instance = SocketService._internal();

  static SocketService get instance => _instance;

  SocketService._internal() {
    AppVisibility.instance.changes.addListener(_syncPresence);
    push_lang.AppLanguageService.instance.code.addListener(
      _refreshPushLanguage,
    );
    AppVisibility.instance.changes.addListener(_refreshPushLanguageOnResume);
  }

  void _syncPresence() {
    if (!_authenticated || !_isConnected || _channel == null) {
      return;
    }

    final active = AppVisibility.instance.foreground;
    print('[PRESENCE_SEND] foreground=$active');
    _send('presence_update', <String, dynamic>{'foreground': active});
    if (active) requestPendingEnigmaInvites();
  }

  // A push is only a wake-up hint; the authenticated server owns the list.
  bool requestPendingEnigmaInvites() {
    if (!isAuthenticated || currentAccountId == null) return false;
    return _send('enigma_direct_invite_pending_get', const {});
  }

  WebSocketChannel? _channel;
  int _connectionGeneration = 0;
  int get deviceTransferSessionGeneration => _connectionGeneration;

  final List<void Function(Map<String, dynamic>)> _messageHandlers = [];

  final Map<String, Map<String, dynamic>> _communicationStates =
      <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _userProfiles =
      <String, Map<String, dynamic>>{};

  String? currentUser;
  final AccountIdentityState _accountIdentity = AccountIdentityState();
  String? get currentAccountId =>
      isAuthenticated ? _accountIdentity.accountIdFor(currentUser) : null;

  final ValueNotifier<DeviceTransferRequest?> pendingDeviceTransfer =
      ValueNotifier<DeviceTransferRequest?>(null);
  int _deviceTransferGeneration = -1;
  final DeviceTransferAck _transferAck = DeviceTransferAck();
  Object? _transferAckScope;
  final Map<
    String,
    ({String id, int epoch, Completer<Map<String, dynamic>> result})
  >
  _continuityRequests = {};
  late final DeviceTransferHintDispatcher _continuityHintDispatcher =
      DeviceTransferHintDispatcher(
        readTrustedHead: (peer, current) => SignalE2eeService.instance
            .contactContinuityHead(peer, isSessionCurrent: current),
        refreshBundle: (peer) async {
          await _requestE2eeBundle(peer);
        },
      );

  bool _transferIsCurrent(DeviceTransferRequest request) =>
      identical(pendingDeviceTransfer.value, request) &&
      isAuthenticated &&
      _deviceTransferGeneration == _connectionGeneration &&
      currentUser == request.username &&
      currentAccountId == request.accountId &&
      request.validAt(DateTime.now().millisecondsSinceEpoch);

  Future<bool> approveDeviceTransfer(
    DeviceTransferRequest request, {
    required bool userConfirmed,
  }) async {
    if (!userConfirmed || !_transferIsCurrent(request) || _transferAck.waiting)
      return false;
    final generation = _connectionGeneration, channel = _channel;
    bool current() =>
        _transferIsCurrent(request) &&
        generation == _connectionGeneration &&
        identical(channel, _channel);
    try {
      final proof = await SignalE2eeService.instance
          .signConfirmedDeviceTransfer(
            request,
            userConfirmed: userConfirmed,
            isSessionCurrent: current,
          );
      if (!current()) return false;
      Future<bool>? acknowledgement;
      if (request.fromEpoch != null) {
        if (_transferAck.waiting) return false;
        final scope = Object();
        _transferAckScope = scope;
        final remaining =
            request.expiresAt - DateTime.now().millisecondsSinceEpoch;
        acknowledgement = _transferAck.begin(
          scope: scope,
          nonce: request.nonce,
          timeout: Duration(milliseconds: min(10000, remaining)),
        );
      }
      final sent = _send(
        request.fromEpoch == null
            ? 'device_transfer_proof'
            : 'device_transfer_proof_v2',
        proof,
      );
      if (!sent) _transferAck.cancel();
      final accepted =
          sent && (acknowledgement == null || await acknowledgement);
      final valid = accepted && current();
      if (valid) pendingDeviceTransfer.value = null;
      return valid;
    } catch (_) {
      _transferAck.cancel();
      return false;
    }
  }

  void rejectDeviceTransfer(DeviceTransferRequest request) {
    if (!identical(pendingDeviceTransfer.value, request)) return;
    _transferAck.cancel();
    _transferAckScope = null;
    if (isAuthenticated &&
        _deviceTransferGeneration == _connectionGeneration &&
        currentUser == request.username &&
        currentAccountId == request.accountId) {
      if (request.fromEpoch == null) {
        _send('device_transfer_cancel', {'nonce': request.nonce});
      } else {
        _send('device_transfer_cancel_v2', {'transferNonce': request.nonce});
      }
    }
    pendingDeviceTransfer.value = null;
  }

  String? _activeChatUser;
  String? activeGroupId;
  void registerCurrentFcmToken() => _sendFcmToken();

  bool _isConnected = false;
  bool _authenticated = false;
  bool get isAuthenticated => _isConnected && _authenticated;

  final ValueNotifier<FenyvoConnectionPhase> connectionPhase =
      ValueNotifier<FenyvoConnectionPhase>(FenyvoConnectionPhase.disconnected);

  bool _manualDisconnect = false;

  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;

  bool _isReconnecting = false;

  bool _receivingOfflineMessages = false;

  bool _needsResyncAfterLogin = false;

  bool _flushingOutbox = false;

  bool _e2eeEnabled = false;
  Set<String> _e2eeActivePeers = <String>{};
  final Map<String, Completer<Map<String, dynamic>>> _e2eeBundleRequests = {};
  final Set<String> _e2eeSendingIds = <String>{};
  final Set<String> _e2eeRecoveryPeers = <String>{};
  // Limits repeated recovery attempts without changing Signal identities.
  final Map<String, DateTime> _e2eeRecoveryAttempts = <String, DateTime>{};
  Completer<bool>? _e2eePublishRequest;

  // Temporary contact state is connection-local. No Signal keys are deleted.
  final Map<String, String> _temporaryRoles = <String, String>{};
  // Receive transport is wired but admission remains closed until the staged
  // sender, key exchange, history UI and recovery are wired as well.
  static const bool _temporaryQueueClientReady =
      bool.fromEnvironment('FENYVO_ENIGMA_QUEUE_TEST') &&
      String.fromEnvironment('FENYVO_SERVER_URL') == 'wss://fenyvo.com/ws';
  final Map<String, TemporaryDeliveryReceiver> _temporaryQueueReceivers = {};
  _TemporaryScope? _enigmaV2VerifiedScope;
  static const bool _enigmaV2ClientReady = bool.fromEnvironment(
    'FENYVO_ENIGMA_V2_TEST',
  );
  final Map<String, Future<void> Function(String, Map<String, dynamic>)>
  _enigmaV2Routes = {};

  Future<void> Function(String, Map<String, dynamic>) enigmaV2IncomingRoute({
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime? expiresAt,
    required bool unlimited,
    required TemporaryReceiveTransaction transaction,
    required bool Function() current,
    required void Function(Map<String, dynamic>) onMessage,
  }) {
    if (unlimited != (expiresAt == null))
      throw const FormatException('Invalid V2 lifetime');
    final identity = temp_e2ee.TemporarySignalE2eeService.identityForSession(
      sessionId,
      role,
    );
    final expected =
        temp_e2ee.TemporarySignalE2eeService.storageIdentityForLocalIdentity(
          accountId,
          identity,
        );
    if (transaction.scope != expected)
      throw const FormatException('Wrong V2 scope');
    final service = temp_e2ee.TemporarySignalE2eeService(accountId: accountId);
    final history = TemporaryChatHistoryStore();
    final lock = enigma_sync.Lock();
    int? awaiting;
    bool active() =>
        current() &&
        (unlimited ||
            (expiresAt != null && expiresAt.isAfter(DateTime.now().toUtc())));
    void pull() {
      if (active()) _send('enigma_v2_pull', {'sessionId': sessionId});
    }

    Future<void> persistAndConfirm(Map<String, dynamic> payload) async {
      if (!active()) return;
      final sequence = payload['sequence'];
      if (payload['sessionId'] != sessionId ||
          !TemporaryDeliveryProtocol.validV2Sequence(sequence))
        throw const FormatException('Invalid V2 payload');
      await history.persistDelivery(
        compactHd: true,
        accountId: accountId,
        sessionId: sessionId,
        role: role,
        expiresAt: expiresAt,
        unlimited: unlimited,
        payload: payload,
        isCurrent: active,
      );
      if (!active()) return;
      awaiting = sequence as int;
      // Publish verified metadata only after staged E2EE
      // processing and durable incoming history persistence.
      onMessage(<String, dynamic>{
        ...payload,
        'role': role,
        'e2ee': true,
        'e2eeVersion': 2,
        'e2eeProtocol': 'signal',
      });
      if (active())
        _send('enigma_v2_receiver_confirm', {
          'sessionId': sessionId,
          'sequence': sequence,
        });
    }

    Future<void> resume() async {
      if (!active()) return;
      final pending = await transaction.pendingIncoming();
      if (!active()) return;
      if (pending.isEmpty) {
        awaiting = null;
        pull();
        return;
      }
      final ids = pending.keys.toList()..sort();
      final id = ids.first;
      if (!RegExp(r'^v2seq_[0-9]{16}$').hasMatch(id))
        throw const FormatException('Unexpected V2 receipt');
      final saved = jsonDecode(pending[id]!);
      if (saved is! Map || saved['payload'] is! Map)
        throw const FormatException('Invalid V2 receipt');
      final payload = Map<String, dynamic>.from(saved['payload'] as Map);
      final sequence = int.parse(id.substring(6));
      if (payload['sequence'] != sequence)
        throw const FormatException('V2 receipt sequence mismatch');
      await persistAndConfirm(payload);
    }

    return (type, data) => lock.synchronized(() async {
      if (!active() || data['sessionId'] != sessionId) return;
      if (type == 'enigma_v2_available') {
        await resume();
        return;
      }
      if (type == 'enigma_v2_message') {
        if (!TemporaryDeliveryProtocol.validV2Envelope(
          data,
          sessionId: sessionId,
          role: role,
        ))
          return;
        final sequence = data['sequence'] as int;
        if (awaiting != null && awaiting != sequence) return;
        final payload = await service.receiveStaged(
          sessionId: sessionId,
          role: role,
          messageId: data['messageId'] as String,
          envelope: data,
          transaction: transaction,
          sequence: sequence,
        );
        if (active()) await persistAndConfirm(payload);
        return;
      }
      if (type == 'enigma_v2_confirmed') {
        final sequence = awaiting;
        if (sequence == null ||
            !TemporaryDeliveryProtocol.confirmedV2(
              data,
              sessionId: sessionId,
              sequence: sequence,
              side: 'receiver',
            ))
          return;
        if (!await transaction.retireDeliveryV2(
          sequence: sequence,
          outgoing: false,
        ))
          return;
        if (!active()) return;
        awaiting = null;
        await resume();
      }
    });
  }

  ({
    Future<bool> Function(String, String, String) send,
    Future<void> Function(String, Map<String, dynamic>) route,
    Future<void> Function() resume,
  })
  enigmaV2OutgoingRoute({
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime? expiresAt,
    required bool unlimited,
    required TemporaryReceiveTransaction transaction,
    required bool Function() current,
  }) {
    if (unlimited != (expiresAt == null))
      throw const FormatException('Invalid V2 lifetime');
    final identity = temp_e2ee.TemporarySignalE2eeService.identityForSession(
      sessionId,
      role,
    );
    final expected =
        temp_e2ee.TemporarySignalE2eeService.storageIdentityForLocalIdentity(
          accountId,
          identity,
        );
    if (transaction.scope != expected)
      throw const FormatException('Wrong V2 scope');
    final service = temp_e2ee.TemporarySignalE2eeService(accountId: accountId);
    final history = TemporaryChatHistoryStore();
    final lock = enigma_sync.Lock();
    bool active() =>
        current() &&
        (unlimited ||
            (expiresAt != null && expiresAt.isAfter(DateTime.now().toUtc())));
    Future<Map<String, dynamic>?> pending() async {
      final rows = await transaction.pendingOutgoingReceipts();
      if (rows.isEmpty) return null;
      final values = rows.values.toList();
      final decoded = <Map<String, dynamic>>[];
      for (final raw in values) {
        final saved = jsonDecode(raw);
        if (saved is! Map ||
            saved['payload'] is! Map ||
            saved['envelope'] is! Map)
          throw const FormatException('Invalid V2 outgoing receipt');
        final payload = Map<String, dynamic>.from(saved['payload'] as Map);
        final envelope = Map<String, dynamic>.from(saved['envelope'] as Map);
        if (!TemporaryDeliveryProtocol.validV2Sequence(payload['sequence']) ||
            payload['sessionId'] != sessionId ||
            envelope['sessionId'] != sessionId ||
            envelope['sequence'] != payload['sequence'] ||
            envelope['messageId'] != payload['messageId'] ||
            envelope['time'] != payload['time'])
          throw const FormatException('V2 outgoing receipt conflict');
        decoded.add({'payload': payload, 'envelope': envelope});
      }
      decoded.sort(
        (a, b) => ((a['payload'] as Map)['sequence'] as int).compareTo(
          (b['payload'] as Map)['sequence'] as int,
        ),
      );
      return decoded.first;
    }

    Future<void> resumeUnlocked() async {
      if (!active()) return;
      final saved = await pending();
      if (saved == null || !active()) return;
      final envelope = Map<String, dynamic>.from(saved['envelope'] as Map);
      _send('enigma_v2_enqueue', {
        'sessionId': sessionId,
        'sequence': envelope['sequence'],
        'messageId': envelope['messageId'],
        'time': envelope['time'],
        'cipherType': envelope['cipherType'],
        'ciphertext': envelope['ciphertext'],
      });
    }

    Future<bool> send(String messageId, String time, String text) =>
        lock.synchronized(() async {
          if (!active()) return false;
          final existing = await pending();
          if (!active()) return false;
          if (existing != null) {
            final payload = existing['payload'] as Map;
            if (payload['messageId'] != messageId ||
                payload['time'] != time ||
                payload['text'] != text)
              return false;
            await resumeUnlocked();
            return active();
          }
          final sequence =
              (await transaction.deliveryWatermarkV2(outgoing: true)) + 1;
          if (!active() || !TemporaryDeliveryProtocol.validV2Sequence(sequence))
            return false;
          await service.sendStaged(
            sessionId: sessionId,
            role: role,
            messageId: messageId,
            time: time,
            text: text,
            transaction: transaction,
            sequence: sequence,
          );
          if (!active()) return false;
          await resumeUnlocked();
          return active();
        });
    Future<void> route(
      String type,
      Map<String, dynamic> data,
    ) => lock.synchronized(() async {
      if (!active() || data['sessionId'] != sessionId) return;
      if (type != 'enigma_v2_status' && type != 'enigma_v2_confirmed') return;
      final saved = await pending();
      if (saved == null || !active()) return;
      final payload = Map<String, dynamic>.from(saved['payload'] as Map);
      final sequence = payload['sequence'] as int;
      if (type == 'enigma_v2_status') {
        if (!TemporaryDeliveryProtocol.acceptedV2Send(
          data,
          sessionId: sessionId,
          sequence: sequence,
        ))
          return;
        await history.persistDelivery(
          compactHd: true,
          accountId: accountId,
          sessionId: sessionId,
          role: role,
          expiresAt: expiresAt,
          unlimited: unlimited,
          payload: payload,
          outgoing: true,
          isCurrent: active,
        );
        if (active())
          _send('enigma_v2_sender_confirm', {
            'sessionId': sessionId,
            'sequence': sequence,
          });
        return;
      }
      if (!TemporaryDeliveryProtocol.confirmedV2(
        data,
        sessionId: sessionId,
        sequence: sequence,
        side: 'sender',
      ))
        return;
      await history.persistDelivery(
        compactHd: true,
        accountId: accountId,
        sessionId: sessionId,
        role: role,
        expiresAt: expiresAt,
        unlimited: unlimited,
        payload: payload,
        outgoing: true,
        isCurrent: active,
      );
      if (!active()) return;
      await transaction.retireDeliveryV2(sequence: sequence, outgoing: true);
      if (active()) await resumeUnlocked();
    });
    return (
      send: send,
      route: route,
      resume: () => lock.synchronized(resumeUnlocked),
    );
  }

  final Map<String, Future<bool> Function(String, String, String)>
  _enigmaV2Senders = {};
  final Map<
    String,
    ({
      String role,
      TemporaryReceiveTransaction transaction,
      bool Function() current,
    })
  >
  _enigmaV2Keys = {};
  final Map<String, Future<void> Function()> _enigmaV2Resumers = {};

  bool bindEnigmaV2Transport({
    required String sessionId,
    required String role,
    required DateTime? expiresAt,
    required bool unlimited,
    required TemporaryReceiveTransaction transaction,
    required bool Function() sessionCurrent,
    required void Function(Map<String, dynamic>) onMessage,
  }) {
    final scope = _temporaryScope();
    final verified = _enigmaV2VerifiedScope;
    if (scope == null ||
        verified == null ||
        !_temporaryCurrent(scope) ||
        !_temporaryCurrent(verified) ||
        !sessionCurrent())
      return false;
    if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId) ||
        (role != 'owner' && role != 'guest'))
      return false;
    if (unlimited != (expiresAt == null) ||
        (expiresAt != null && !expiresAt.isAfter(DateTime.now().toUtc())))
      return false;
    if (_temporaryRoles.containsKey(sessionId) ||
        _temporaryQueueKeys.containsKey(sessionId) ||
        _temporaryUncertainSessions.contains(sessionId) ||
        _enigmaV2Routes.containsKey(sessionId))
      return false;
    late final Future<void> Function(String, Map<String, dynamic>) route;
    bool current() =>
        _temporaryCurrent(scope) &&
        _temporaryCurrent(verified) &&
        sessionCurrent() &&
        identical(_enigmaV2Routes[sessionId], route) &&
        (unlimited ||
            (expiresAt != null && expiresAt.isAfter(DateTime.now().toUtc())));
    final incoming = enigmaV2IncomingRoute(
      accountId: scope.accountId,
      sessionId: sessionId,
      role: role,
      expiresAt: expiresAt,
      unlimited: unlimited,
      transaction: transaction,
      current: current,
      onMessage: onMessage,
    );
    final outgoing = enigmaV2OutgoingRoute(
      accountId: scope.accountId,
      sessionId: sessionId,
      role: role,
      expiresAt: expiresAt,
      unlimited: unlimited,
      transaction: transaction,
      current: current,
    );
    route = (type, data) async {
      if (!current() || data['sessionId'] != sessionId) return;
      if (type == 'enigma_v2_status' ||
          (type == 'enigma_v2_confirmed' && data['side'] == 'sender')) {
        await outgoing.route(type, data);
      } else {
        await incoming(type, data);
      }
    };
    _enigmaV2Routes[sessionId] = route;
    _enigmaV2Keys[sessionId] = (
      role: role,
      transaction: transaction,
      current: current,
    );
    _enigmaV2Senders[sessionId] = outgoing.send;
    if (expiresAt != null) {
      _temporaryQueueExpiryTimers.remove(sessionId)?.cancel();
      _temporaryQueueExpiryTimers[sessionId] = Timer(
        expiresAt.difference(DateTime.now().toUtc()),
        () {
          if (!_temporaryCurrent(scope) ||
              !identical(_enigmaV2Routes[sessionId], route))
            return;
          unawaited(_purgeEndedTemporaryQueue(sessionId, scope));
        },
      );
    }
    _enigmaV2Resumers[sessionId] = () async {
      if (!current()) return;
      await incoming('enigma_v2_available', {'sessionId': sessionId});
      if (current()) await outgoing.resume();
    };
    return true;
  }

  Future<bool> sendBoundEnigmaV2(
    String sessionId,
    String messageId,
    String time,
    String text,
  ) async {
    final sender = _enigmaV2Senders[sessionId];
    if (sender == null) return false;
    return sender(messageId, time, text);
  }

  Future<void> resumeBoundEnigmaV2(String sessionId) async {
    final resume = _enigmaV2Resumers[sessionId];
    if (resume != null) await resume();
  }

  Future<void> _routeEnigmaV2(String type, Map<String, dynamic> data) async {
    final scope = _temporaryScope();
    final verified = _enigmaV2VerifiedScope;
    final id = data['sessionId'];
    if (scope == null ||
        verified == null ||
        !_temporaryCurrent(scope) ||
        !_temporaryCurrent(verified) ||
        id is! String ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id))
      return;
    final route = _enigmaV2Routes[id];
    if (route == null) return;
    await route(type, Map<String, dynamic>.from(data));
  }

  final Set<String> _temporaryQueuePublished = {};
  final Map<String, Timer> _temporaryQueueExpiryTimers = {};
  final Map<
    String,
    ({
      String role,
      TemporaryReceiveTransaction transaction,
      bool Function() current,
      DateTime expiresAt,
    })
  >
  _temporaryQueueKeys = {};

  bool _temporaryKeyScopeCurrent(
    String id,
    String role,
    _TemporaryScope scope,
  ) {
    if (!_temporaryCurrent(scope)) return false;
    final v2 = _enigmaV2Keys[id];
    if (v2 != null) return v2.role == role && v2.current();
    final queued = _temporaryQueueKeys[id];
    return queued == null
        ? _temporaryRoles[id] == role
        : queued.role == role && queued.current();
  }

  Future<bool> _startTemporaryQueueKeys(
    String id,
    String role,
    TemporaryDeliveryReceiver receiver,
    _TemporaryScope scope,
  ) async {
    try {
      if (await _prepareTemporaryE2ee(id, role) &&
          _temporaryKeyScopeCurrent(id, role, scope) &&
          identical(_temporaryQueueReceivers[id], receiver)) {
        _temporaryQueuePublished.add(id);
        await receiver.resume();
        await _resumeTemporaryOutgoing(id, role, scope);
        return _temporaryKeyScopeCurrent(id, role, scope);
      }
    } catch (_) {
      // No legacy fallback on a failed queued bootstrap.
    }
    return false;
  }

  Future<bool> _installTemporaryQueueReceiver(
    Map<String, dynamic> data,
    _TemporaryScope scope, {
    bool recovering = false,
  }) async {
    if (!_temporaryCurrent(scope) ||
        !TemporaryDeliveryProtocol.admitsQueuedSession(
          data,
          clientReady: _temporaryQueueClientReady,
        ))
      return false;
    final id = data['sessionId'];
    final role = data['role'];
    final expiry = DateTime.tryParse(data['expiresAt']?.toString() ?? '');
    if (id is! String ||
        role is! String ||
        expiry == null ||
        !expiry.isAfter(DateTime.now()) ||
        _temporaryRoles.containsKey(id) ||
        _temporaryUncertainSessions.contains(id))
      return false;
    final identity = temp_e2ee.TemporarySignalE2eeService.identityForSession(
      id,
      role,
    );
    final storageIdentity =
        temp_e2ee.TemporarySignalE2eeService.storageIdentityForLocalIdentity(
          scope.accountId,
          identity,
        );
    const storage = FlutterSecureStorage();
    final transaction = TemporaryReceiveTransaction(
      scope: storageIdentity,
      read: (key) => storage.read(key: key),
      write: (key, value) => storage.write(key: key, value: value),
    );
    if (recovering) {
      final service = _temporaryService(id, role, scope);
      if (!await service.hasExistingStagedRecoveryState(
            sessionId: id,
            role: role,
            transaction: transaction,
          ) ||
          !_temporaryCurrent(scope) ||
          !expiry.isAfter(DateTime.now()) ||
          _temporaryRoles.containsKey(id) ||
          _temporaryUncertainSessions.contains(id))
        return false;
    }
    final existing = _temporaryQueueReceivers[id];
    if (existing != null) return false;
    late final TemporaryDeliveryReceiver receiver;
    bool current() =>
        _temporaryCurrent(scope) &&
        identical(_temporaryQueueReceivers[id], receiver) &&
        expiry.isAfter(DateTime.now());
    receiver = TemporaryDeliveryReceiver.staged(
      accountId: scope.accountId,
      sessionId: id,
      role: role,
      expiresAt: expiry,
      isCurrent: current,
      transaction: transaction,
      sendAck: (mid) async {
        if (!current() ||
            !_send('temporary_delivery_ack_v1', {
              'sessionId': id,
              'messageId': mid,
            })) {
          throw StateError('ENIGMA queue ACK unavailable');
        }
      },
      pull: () async {
        if (!current() ||
            !_send('temporary_delivery_pull_v1', {'sessionId': id})) {
          throw StateError('ENIGMA queue pull unavailable');
        }
      },
    );
    _temporaryQueueReceivers[id] = receiver;
    _temporaryQueueKeys[id] = (
      role: role,
      transaction: transaction,
      current: current,
      expiresAt: expiry,
    );
    _temporaryQueueExpiryTimers.remove(id)?.cancel();
    _temporaryQueueExpiryTimers[id] = Timer(
      expiry.difference(DateTime.now()),
      () {
        if (!_temporaryCurrent(scope) ||
            !identical(_temporaryQueueReceivers[id], receiver))
          return;
        unawaited(_purgeEndedTemporaryQueue(id, scope));
      },
    );
    if (recovering) {
      final ready = await _startTemporaryQueueKeys(id, role, receiver, scope);
      if (!ready && identical(_temporaryQueueReceivers[id], receiver)) {
        _temporaryQueueExpiryTimers.remove(id)?.cancel();
        _temporaryQueueReceivers.remove(id);
        _temporaryQueueKeys.remove(id);
        _temporaryQueuePublished.remove(id);
      }
      return ready;
    }
    unawaited(
      _startTemporaryQueueKeys(id, role, receiver, scope).then<void>((_) {}),
    );
    return true;
  }

  Future<void> _purgeEndedTemporaryQueue(
    String id,
    _TemporaryScope scope,
  ) async {
    _temporaryUncertainSessions.add(id);
    final v2 = _enigmaV2Keys[id];
    _enigmaV2Routes.remove(id);
    _enigmaV2Senders.remove(id);
    _enigmaV2Keys.remove(id);
    _enigmaV2Resumers.remove(id);
    _temporaryQueueExpiryTimers.remove(id)?.cancel();
    final queued = _temporaryQueueKeys.remove(id);
    _temporaryQueueReceivers.remove(id);
    _temporaryQueuePublished.remove(id);
    if (queued == null && v2 == null) return;
    final transaction = queued?.transaction ?? v2!.transaction;
    final role = queued?.role ?? v2!.role;
    const storage = FlutterSecureStorage();
    try {
      await transaction.revoke((key) => storage.delete(key: key));
    } catch (_) {
      // Still attempt history deletion if key deletion fails.
    }
    try {
      await TemporaryChatHistoryStore().deleteDelivery(
        accountId: scope.accountId,
        sessionId: id,
        role: role,
      );
    } catch (_) {
      // Server revocation remains authoritative even if local storage fails.
    }
  }

  Future<void> _routeTemporaryQueue(
    String type,
    Map<String, dynamic> data,
  ) async {
    final scope = _temporaryScope();
    final id = data['sessionId'];
    if (!_temporaryQueueClientReady || scope == null || id is! String) return;
    final receiver = _temporaryQueueReceivers[id];
    if (receiver == null ||
        !_temporaryQueuePublished.contains(id) ||
        !_temporaryCurrent(scope))
      return;
    if (type == 'temporary_message') {
      await receiver.accept(data);
    } else if (type == 'temporary_delivery_ack_status_v1') {
      await receiver.acknowledge(data);
    } else if (type == 'temporary_delivery_available_v1') {
      await receiver.resume();
    }
    // Empty and error events cannot advance the ratchet or retire receipts.
  }

  // A legacy server must never bypass required owner consent. This proof is
  // bound to the authenticated WebSocket generation/account, not stored.
  _TemporaryScope? _temporaryApprovalVerifiedScope;
  final Map<String, temp_e2ee.TemporarySignalE2eeService>
  _temporaryE2eeServices = {};
  final Map<String, Completer<bool>> _temporaryPublishRequests = {};
  final Map<String, Completer<bool>> _temporarySendRequests = {};
  final Map<String, Completer<Map<String, dynamic>>> _temporaryBundleRequests =
      {};
  // The server does not echo request IDs for temporary key operations.
  // After a timeout, a late reply could match a retry on the same socket.
  // Fail closed until a fresh authenticated connection.
  final Set<String> _temporaryUncertainSessions = <String>{};

  _TemporaryScope? _temporaryScope() {
    final owner = currentUser?.trim() ?? '';
    final accountId = currentAccountId?.trim() ?? '';
    final channel = _channel;
    if (!isAuthenticated ||
        owner.isEmpty ||
        accountId.isEmpty ||
        channel == null) {
      return null;
    }
    return (
      generation: _connectionGeneration,
      channel: channel,
      owner: owner,
      accountId: accountId,
    );
  }

  bool _temporaryCurrent(_TemporaryScope scope) =>
      TemporaryE2eeScopeGuard.isCurrent(
        eventGeneration: scope.generation,
        currentGeneration: _connectionGeneration,
        eventChannel: scope.channel,
        currentChannel: _channel,
        isAuthenticated: isAuthenticated,
        expectedOwner: scope.owner,
        activeOwner: currentUser,
        expectedAccountId: scope.accountId,
        activeAccountId: currentAccountId,
      );

  temp_e2ee.TemporarySignalE2eeService _temporaryService(
    String sessionId,
    String role,
    _TemporaryScope scope,
  ) => _temporaryE2eeServices.putIfAbsent(
    '${scope.accountId}:$sessionId:$role',
    () => temp_e2ee.TemporarySignalE2eeService(accountId: scope.accountId),
  );

  final Set<String> _enigmaCleanupRunning = <String>{};

  Future<void> _retryEnigmaCleanup() async {
    final scope = _temporaryScope();
    if (scope == null || !_enigmaV2ClientReady) return;
    final account = scope.accountId;
    if (!_enigmaCleanupRunning.add(account)) return;
    try {
      final store = TemporaryRecoveryStore();
      final pending = await store.pendingConfirmedRevocations(account);
      for (final id in pending) {
        if (!_temporaryCurrent(scope)) return;
        _temporaryUncertainSessions.add(id);
        try {
          await _purgeEndedTemporaryQueue(id, scope);
          final cleaned = await store.retryConfirmedRevocation(account, id);
          if (cleaned && _temporaryCurrent(scope)) {
            _send('enigma_session_cleanup_ack_v2', {'sessionId': id});
          }
        } catch (_) {
          // Retain pending cleanup for another authenticated attempt.
        }
      }
    } catch (_) {
      // Never authorize recovery using an unreadable cleanup journal.
    } finally {
      _enigmaCleanupRunning.remove(account);
    }
  }

  void _clearTemporaryRuntime() {
    _enigmaV2VerifiedScope = null;
    _enigmaV2Routes.clear();
    _enigmaV2Senders.clear();
    _enigmaV2Keys.clear();
    _enigmaV2Resumers.clear();
    _temporaryApprovalVerifiedScope = null;
    _temporaryRoles.clear();
    for (final timer in _temporaryQueueExpiryTimers.values) {
      timer.cancel();
    }
    _temporaryQueueExpiryTimers.clear();
    _temporaryQueueReceivers.clear();
    _temporaryQueueKeys.clear();
    _temporaryQueuePublished.clear();
    _temporaryE2eeServices.clear();
    _temporaryUncertainSessions.clear();
    for (final request in _temporaryPublishRequests.values) {
      if (!request.isCompleted) request.complete(false);
    }
    _temporaryPublishRequests.clear();
    for (final request in _temporarySendRequests.values) {
      if (!request.isCompleted) request.complete(false);
    }
    _temporarySendRequests.clear();
    for (final request in _temporaryBundleRequests.values) {
      if (!request.isCompleted) {
        request.completeError(StateError('Temporary E2EE connection closed'));
      }
    }
    _temporaryBundleRequests.clear();
  }

  bool get e2eeEnabled => _e2eeEnabled;

  bool isE2eeActiveWith(String username) =>
      _e2eeEnabled && _e2eeActivePeers.contains(username.trim());

  Future<bool> isE2eeReadyWith(String username) async {
    final user = currentUser?.trim() ?? '';
    final peer = username.trim();

    if (user.isEmpty || peer.isEmpty) return false;
    if (_e2eeActivePeers.contains(peer)) return true;

    // Capture the account and the active transport before loading.
    // Preferences may complete after logout or reconnection.
    final readGeneration = _connectionGeneration;
    final readChannel = _channel;

    final stored = await E2eeSettingsService.instance.activePeers(user);

    if (currentUser?.trim() != user ||
        !isAuthenticated ||
        !SocketEventGenerationGuard.isCurrent(
          eventGeneration: readGeneration,
          currentGeneration: _connectionGeneration,
          eventChannel: readChannel,
          currentChannel: _channel,
        )) {
      return false;
    }

    _e2eeActivePeers = stored;
    return stored.contains(peer);
  }

  String? _serverUrl;

  String? _lastPassword;

  bool get isConnected => _isConnected;

  String? get activeChatUser => _activeChatUser;

  // ========================================
  // АКТИВНЫЙ ЧАТ
  // ========================================

  void setActiveChatUser(String username) {
    final user = username.trim();

    if (user.isEmpty) {
      _activeChatUser = null;
      return;
    }

    _activeChatUser = user;

    print('💬 Активный чат: $user');
  }

  void clearActiveChatUser([String? username]) {
    final user = username?.trim() ?? '';

    if (user.isNotEmpty && _activeChatUser != user) {
      return;
    }

    if (_activeChatUser != null) {
      print(
        '💬 Активный чат закрыт: '
        '$_activeChatUser',
      );
    }

    _activeChatUser = null;
  }

  // ========================================
  // ОБРАБОТЧИКИ
  // ========================================

  void addMessageHandler(void Function(Map<String, dynamic>) handler) {
    if (!_messageHandlers.contains(handler)) {
      _messageHandlers.add(handler);
    }
  }

  void removeMessageHandler(void Function(Map<String, dynamic>) handler) {
    _messageHandlers.remove(handler);
  }

  void _notifyHandlers(Map<String, dynamic> message) {
    final handlers = List<void Function(Map<String, dynamic>)>.from(
      _messageHandlers,
    );

    for (final handler in handlers) {
      try {
        handler(message);
      } catch (error) {
        print('❌ Ошибка обработчика: $error');
      }
    }
  }

  // ========================================
  // ПОДКЛЮЧЕНИЕ
  // ========================================

  /// Adopts an already verified transfer socket without a second login/listener.
  Future<void> adoptTransferredConnection(
    TransferredDeviceConnection connection, {
    required String password,
  }) async {
    if (_isConnected ||
        _authenticated ||
        _channel != null ||
        currentUser != null && currentUser != connection.username) {
      await connection.abort();
      throw StateError('Ordinary connection must be stopped before handoff');
    }
    final channel = connection.channel;
    final generation = ++_connectionGeneration;
    _channel = channel;
    _serverUrl = connection.server.toString();
    currentUser = connection.username;
    _lastPassword = password;
    _manualDisconnect = false;
    _isConnected = true;
    _authenticated = false;
    _isReconnecting = false;
    _reconnectTimer?.cancel();
    connectionPhase.value = FenyvoConnectionPhase.authenticating;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (generation == _connectionGeneration &&
          identical(channel, _channel) &&
          _isConnected)
        _send('ping', const {});
    });
    unawaited(() async {
      try {
        await connection.drain((raw) async {
          if (generation != _connectionGeneration ||
              !identical(channel, _channel))
            throw StateError('Transfer handoff superseded');
          unawaited(
            _handleRawMessage(raw, generation: generation, channel: channel),
          );
        });
      } catch (_) {
        /* Same generation disconnect below handles recovery. */
      } finally {
        _handleDisconnect(
          reason: 'Transfer connection closed',
          generation: generation,
          channel: channel,
        );
      }
    }());
  }

  Future<bool> connect(String url) async {
    _e2eeEnabled = await E2eeSettingsService.instance.isEnabled();
    if (_isConnected && _serverUrl == url && _channel != null) {
      return true;
    }

    _serverUrl = url;

    _manualDisconnect = false;

    _reconnectTimer?.cancel();

    _isReconnecting = false;

    connectionPhase.value = FenyvoConnectionPhase.connecting;

    try {
      print('🔌 Подключение к серверу: $url');

      if (_channel != null) {
        try {
          await _channel!.sink.close();
        } catch (_) {}

        _channel = null;
      }

      final uri = Uri.parse(url);

      final generation = ++_connectionGeneration;
      final channel = WebSocketChannel.connect(uri);
      _channel = channel;

      channel.stream.listen(
        (rawMessage) {
          if (!SocketEventGenerationGuard.isCurrent(
            eventGeneration: generation,
            currentGeneration: _connectionGeneration,
            eventChannel: channel,
            currentChannel: _channel,
          )) {
            return;
          }

          unawaited(
            _handleRawMessage(
              rawMessage,
              generation: generation,
              channel: channel,
            ),
          );
        },
        onError: (Object error) {
          print('❌ Ошибка WebSocket: $error');

          _handleDisconnect(
            reason: 'Ошибка подключения к серверу',
            generation: generation,
            channel: channel,
          );
        },
        onDone: () {
          print('🔴 WebSocket отключён');

          _handleDisconnect(
            reason: 'Соединение с сервером закрыто',
            generation: generation,
            channel: channel,
          );
        },
        cancelOnError: false,
      );

      await channel.ready;
      if (_connectionGeneration != generation || !identical(_channel, channel))
        return false;
      _isConnected = true;

      // Keep mobile WebSocket connections alive during quiet call periods.
      // Some Android vendors/NATs silently expire an otherwise idle socket.
      _heartbeatTimer?.cancel();
      _heartbeatTimer = Timer.periodic(const Duration(seconds: 20), (_) {
        if (_isConnected && _channel != null) {
          _send('ping', const {});

          if (_authenticated && AppVisibility.instance.foreground) {
            _syncPresence();
          }
        }
      });

      connectionPhase.value = FenyvoConnectionPhase.authenticating;

      print('✅ WebSocket подключён');

      return true;
    } catch (error) {
      print('❌ Не удалось подключиться: $error');

      _isConnected = false;

      _channel = null;

      connectionPhase.value = FenyvoConnectionPhase.disconnected;

      _scheduleReconnect();

      return false;
    }
  }

  // ========================================
  // ПОЛУЧЕНИЕ СООБЩЕНИЙ
  // ========================================

  Future<void> _handleRawMessage(
    dynamic rawMessage, {
    required int generation,
    required WebSocketChannel channel,
  }) async {
    if (!SocketEventGenerationGuard.isCurrent(
      eventGeneration: generation,
      currentGeneration: _connectionGeneration,
      eventChannel: channel,
      currentChannel: _channel,
    )) {
      return;
    }

    try {
      final decoded = jsonDecode(rawMessage.toString());

      if (decoded is! Map) {
        return;
      }

      final message = Map<String, dynamic>.from(decoded);

      final type = message['type']?.toString() ?? '';

      final rawData = message['data'];

      final data = rawData is Map
          ? Map<String, dynamic>.from(rawData)
          : <String, dynamic>{};

      print('📨 ПОЛУЧЕНО: $type');

      // ======================================
      // УСПЕШНЫЙ ВХОД
      // ======================================

      if (type == 'device_transfer_approved_v2') {
        final pending = pendingDeviceTransfer.value, scope = _transferAckScope;
        if (pending != null && scope != null && _transferIsCurrent(pending))
          _transferAck.receive(data, scope: scope);
        return;
      }
      if (type == 'device_transfer_check_v2') {
        final owner = currentUser;
        final eventGeneration = generation;
        final eventChannel = channel;
        unawaited(
          _continuityHintDispatcher.handle(
            username: data['username'],
            owner: owner,
            enabled:
                const bool.fromEnvironment(
                  'FENYVO_CONTACT_CONTINUITY_ENABLED',
                ) &&
                isAuthenticated,
            isCurrent: () =>
                isAuthenticated &&
                currentUser == owner &&
                eventGeneration == _connectionGeneration &&
                identical(eventChannel, _channel),
          ),
        );
        return;
      }
      if (type == 'device_transfer_certificates_v2') {
        final peer = data['username'], pending = _continuityRequests[peer];
        if (pending != null &&
            isAuthenticated &&
            data['requestId'] == pending.id &&
            data['fromEpoch'] == pending.epoch) {
          _continuityRequests.remove(peer);
          final copy = Map<String, dynamic>.from(data)..remove('requestId');
          if (!pending.result.isCompleted) pending.result.complete(copy);
        }
        return;
      }
      if (type == 'device_transfer_requested' ||
          type == 'device_transfer_requested_v2') {
        if (type == 'device_transfer_requested_v2' &&
            !(const bool.fromEnvironment('FENYVO_DEVICE_TRANSFER_UI_ENABLED')))
          return;
        final accountId = currentAccountId, username = currentUser;
        if (!isAuthenticated || accountId == null || username == null) return;
        final parser = type == 'device_transfer_requested_v2'
            ? DeviceTransferRequest.parseV2
            : DeviceTransferRequest.parse;
        final request = parser(
          data,
          accountId: accountId,
          username: username,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
        if (request != null) {
          _transferAck.cancel();
          _transferAckScope = null;
          _deviceTransferGeneration = _connectionGeneration;
          pendingDeviceTransfer.value = request;
        }
        return;
      }

      if (type == 'login_success') {
        _clearTemporaryRuntime();
        _authenticated = true;
        recoveryConfigured = data['recoveryConfigured'] is bool
            ? data['recoveryConfigured'] as bool
            : null;
        connectionPhase.value = FenyvoConnectionPhase.connected;
        final username = data['username']?.toString();

        if (username != null && username.isNotEmpty) {
          currentUser = username;

          // Reject an obsolete login continuation after an await.
          bool loginStillCurrent() {
            return SocketLoginContinuationGuard.isCurrent(
              eventGeneration: generation,
              currentGeneration: _connectionGeneration,
              eventChannel: channel,
              currentChannel: _channel,
              isAuthenticated: _authenticated,
              expectedOwner: username,
              activeOwner: currentUser,
            );
          }

          if (!loginStillCurrent()) return;
          _accountIdentity.bind(
            username: username,
            accountId: data['accountId'],
          );
          _syncPresence();

          // Authentication is already complete. Let the UI continue before
          // platform and Signal bootstrap so secure-store/network latency does
          // not make a valid login appear frozen.
          _notifyHandlers(message);

          unawaited(_retryEnigmaCleanup());

          // Fetch anonymous invitations after authenticated login.
          _send('enigma_direct_invite_pending_get', const {});

          final mediaToken = data['mediaToken']?.toString().trim() ?? '';
          final mediaPort =
              int.tryParse(data['mediaPort']?.toString() ?? '') ?? 8081;
          final serverUrl = _serverUrl?.trim() ?? '';
          final turnData = data['turn'];
          TurnCredentialService.configure(
            turnData is Map ? Map<String, dynamic>.from(turnData) : null,
          );
          if (mediaToken.isNotEmpty && serverUrl.isNotEmpty) {
            MediaTransferService.configure(
              webSocketUrl: serverUrl,
              token: mediaToken,
              mediaPort: mediaPort,
            );
            print('📦 Медиа-сервер готов: порт $mediaPort');
          }

          print(
            '👤 Текущий пользователь: '
            '$currentUser',
          );

          if (!loginStillCurrent()) return;
          _sendFcmToken();

          await SystemCallService.configure(serverUrl, username, mediaPort);

          // The user might have logged out during call initialization.
          if (!loginStillCurrent()) return;

          // Mandatory Signal E2EE. Preserve existing sessions.
          _e2eeEnabled = true;
          await E2eeSettingsService.instance.setEnabled(true);
          if (!loginStillCurrent()) return;

          final loginPeers = await E2eeSettingsService.instance.activePeers(
            username,
          );
          if (!loginStillCurrent()) return;
          _e2eeActivePeers = loginPeers;

          // Authentication must not wait for crypto bootstrap. Publishing the
          // Signal bundle can legitimately take several seconds (or time out
          // while the server is recovering), but the accepted login and the
          // initial state sync must remain responsive. Private delivery still
          // fails closed: the outbox is flushed only after E2EE is ready.
          unawaited(() async {
            final ready = await _prepareE2ee(username);
            if (!ready || !loginStillCurrent()) return;
            await _flushOutbox();
          }());

          if (_needsResyncAfterLogin) {
            _needsResyncAfterLogin = false;
            _receivingOfflineMessages = true;
            _send('get_offline_messages', const {});
            _send('get_communication_requests', const {});
            _send('get_groups', const {});
            _send('get_users', const {});
            print('🔄 RELAY: состояние после переподключения синхронизировано');
          }
          // login_success was delivered before asynchronous bootstrap.
          return;
        }
      }

      if (type == 'communication_state') {
        final contact = data['contact']?.toString().trim() ?? '';
        if (contact.isNotEmpty) {
          _communicationStates[contact.toLowerCase()] =
              Map<String, dynamic>.from(data);
        }
      }

      if (type == 'communication_request_status') {
        final to = data['to']?.toString().trim() ?? '';
        if (to.isNotEmpty) {
          final previous = _communicationStates[to.toLowerCase()];
          final accepted = data['accepted'] == true;
          final pending = data['pending'] == true;
          _communicationStates[to.toLowerCase()] = <String, dynamic>{
            if (previous != null) ...previous,
            'contact': to,
            'status': accepted
                ? 'accepted'
                : pending
                ? 'pending'
                : (previous?['status'] ?? 'none'),
            'from': currentUser,
            'to': to,
            'incoming': false,
            'outgoing': pending,
            ...data,
          };
        }
      }
      if (type == 'communication_request_response') {
        final me = currentUser?.trim().toLowerCase() ?? '';
        final from = data['from']?.toString().trim() ?? '';
        final to = data['to']?.toString().trim() ?? '';
        final peer = from.toLowerCase() == me ? to : from;
        if (peer.isNotEmpty) {
          final previousStatus =
              _communicationStates[peer.toLowerCase()]?['status'];
          if (me.isNotEmpty &&
              from.isNotEmpty &&
              to.isNotEmpty &&
              (from.toLowerCase() == me || to.toLowerCase() == me) &&
              from.toLowerCase() != to.toLowerCase() &&
              data['status'] == 'accepted' &&
              previousStatus == 'pending' &&
              !_receivingOfflineMessages) {
            unawaited(
              FenyvoSoundService.instance.playChat(
                FenyvoSound.invitationAccepted,
                scope: ChatMuteScope.privateChat,
                chatId: peer,
              ),
            );
          }

          _communicationStates[peer.toLowerCase()] = {'contact': peer, ...data};
        }
      }

      if (type == 'communication_request') {
        final from = data['from']?.toString().trim() ?? '';
        if (from.isNotEmpty) {
          _communicationStates[from.toLowerCase()] = {'contact': from, ...data};
        }
      }

      if (type == 'user_profile' || type == 'user_profile_updated') {
        final username = data['username']?.toString().trim() ?? '';
        if (username.isNotEmpty) {
          _userProfiles[username.toLowerCase()] = Map<String, dynamic>.from(
            data,
          );
        }
      }
      // ======================================
      // ОФЛАЙН-СООБЩЕНИЯ ПОЛУЧЕНЫ
      // ======================================

      // Persist deletion before acknowledging it to the server.
      if (type == 'message_deleted') {
        final owner = currentUser?.trim() ?? '';
        final id = data['messageId']?.toString().trim() ?? '';
        final from = data['from']?.toString().trim() ?? '';
        final to = data['to']?.toString().trim() ?? '';
        final peer = from == owner ? to : from;
        if (isAuthenticated &&
            owner.isNotEmpty &&
            id.isNotEmpty &&
            from.isNotEmpty &&
            to.isNotEmpty &&
            from != to &&
            (owner == from || owner == to) &&
            peer.isNotEmpty) {
          final generation = _connectionGeneration;
          final channel = _channel;
          unawaited(() async {
            try {
              final persisted = await StorageService.deleteForEveryoneDurably(
                currentUser: owner,
                peer: peer,
                messageId: id,
                from: from,
                to: to,
              );
              if (data['enigmaInviteDeletion'] == true &&
                  persisted &&
                  isAuthenticated &&
                  currentUser?.trim() == owner &&
                  _connectionGeneration == generation &&
                  identical(_channel, channel)) {
                _send('enigma_invite_delete_ack', {
                  'messageId': id,
                  'from': from,
                  'to': to,
                });
              }
            } catch (error) {
              print('ENIGMA: deletion persistence failed: $error');
            }
          }());
        }
      }

      if (type == 'offline_messages_complete') {
        _receivingOfflineMessages = false;

        print('📭 Получение офлайн-сообщений завершено');
      }

      if (type == 'pinned_message_updated') {
        final user = currentUser?.trim() ?? '';
        final peer = data['peer']?.toString().trim() ?? '';
        final messageId = data['messageId']?.toString().trim() ?? '';
        if (user.isNotEmpty && peer.isNotEmpty && messageId.isNotEmpty) {
          if (data['pinned'] == true) {
            StorageService.addPinnedMessage(user, peer, {
              'messageId': messageId,
              'updatedAt': data['updatedAt']?.toString() ?? '',
            });
          } else {
            StorageService.removePinnedMessage(user, peer, messageId);
          }
          StorageService.updateMessagePinnedState(
            user,
            peer,
            messageId,
            data['pinned'] == true,
          );
        }
      }

      if (type == 'e2ee_decrypt_failure') {
        // Notification only: never reset trust or resend from this event.
        if (!SocketEventGenerationGuard.isCurrent(
              eventGeneration: generation,
              currentGeneration: _connectionGeneration,
              eventChannel: channel,
              currentChannel: _channel,
            ) ||
            !isAuthenticated) {
          return;
        }

        final owner = currentUser?.trim() ?? '';
        final eventSender = data['from']?.toString().trim() ?? '';
        final peer = data['to']?.toString().trim() ?? '';
        final messageId = data['messageId']?.toString().trim() ?? '';

        if (owner.isEmpty ||
            eventSender != owner ||
            peer.isEmpty ||
            peer == owner ||
            !RegExp(r'^[A-Za-z0-9_-]{6,120}$').hasMatch(messageId)) {
          return;
        }

        final originalMessage = StorageService.getOutboxMessages(owner)
            .where(
              (item) =>
                  item['id']?.toString().trim() == messageId &&
                  item['from']?.toString().trim() == owner &&
                  item['to']?.toString().trim() == peer &&
                  item['e2ee'] == true &&
                  item['status']?.toString() == 'server_accepted',
            )
            .toList();

        if (originalMessage.length != 1) {
          return;
        }

        // Preserve plaintext locally for a controlled future re-encryption.
        // Do not send again or reset Signal trust here.
        StorageService.updateOutboxStatus(owner, messageId, 'decrypt_failed');
        // Confirmed failure: refresh the same trusted Signal identity.
        // Never reset keys, delete history or automatically resend.
        final recoveryKey = '$owner:$peer';
        final recoveryNow = DateTime.now().toUtc();

        // Expire old attempt records and bound memory usage.
        _e2eeRecoveryAttempts.removeWhere(
          (_, attemptedAt) =>
              recoveryNow.difference(attemptedAt) >=
              const Duration(minutes: 10),
        );

        final previousAttempt = _e2eeRecoveryAttempts[recoveryKey];
        final cooldownActive =
            previousAttempt != null &&
            recoveryNow.difference(previousAttempt) <
                const Duration(minutes: 10);

        if (!cooldownActive && _e2eeRecoveryPeers.add(peer)) {
          _e2eeRecoveryAttempts[recoveryKey] = recoveryNow;
          if (_e2eeRecoveryAttempts.length > 128) {
            _e2eeRecoveryAttempts.remove(_e2eeRecoveryAttempts.keys.first);
          }
          final recoveryGeneration = _connectionGeneration;
          final recoveryChannel = _channel;
          unawaited(() async {
            try {
              final refreshed = await requestFreshE2eeSession(peer);
              if (!refreshed ||
                  !SocketEventGenerationGuard.isCurrent(
                    eventGeneration: recoveryGeneration,
                    currentGeneration: _connectionGeneration,
                    eventChannel: recoveryChannel,
                    currentChannel: _channel,
                  ) ||
                  !isAuthenticated ||
                  currentUser?.trim() != owner) {
                return;
              }
              // Bundle refresh alone does not prove E2EE recovery.
            } catch (_) {
              // The original failed message stays available for recovery.
            } finally {
              _e2eeRecoveryPeers.remove(peer);
            }
          }());
        }

        _notifyHandlers({
          'type': 'e2ee_decrypt_failure',
          'data': {'messageId': messageId, 'from': owner, 'to': peer},
        });
        return;
      }
      if (type == 'e2ee_prekey_bundle') {
        // Reject responses from an obsolete socket or account.
        // This does not replace server-side request correlation.
        if (!SocketEventGenerationGuard.isCurrent(
              eventGeneration: generation,
              currentGeneration: _connectionGeneration,
              eventChannel: channel,
              currentChannel: _channel,
            ) ||
            !isAuthenticated ||
            currentUser?.trim().isNotEmpty != true) {
          return;
        }
        final username = data['username']?.toString().trim() ?? '';
        final expectedRequestId = _e2eeBundleRequestIds[username];
        final responseRequestId = data['requestId']?.toString() ?? '';
        // Reject a mismatched echo. Empty echoes remain supported until
        // the public server is updated and verified.
        if ((_e2eePreviewPeers.contains(username) &&
                responseRequestId != expectedRequestId) ||
            (responseRequestId.isNotEmpty &&
                responseRequestId != expectedRequestId)) {
          return;
        }
        _e2eeBundleRequestIds.remove(username);
        final request = _e2eeBundleRequests.remove(username);
        if (request != null && !request.isCompleted) {
          if (data['available'] == true) {
            if (_e2eePreviewPeers.remove(username)) {
              // Never accept an identity while merely fetching a preview.
              request.complete(data);
            } else {
              try {
                var updated = false;
                if (const bool.fromEnvironment(
                  'FENYVO_CONTACT_CONTINUITY_ENABLED',
                )) {
                  final owner = currentUser;
                  bool current() =>
                      isAuthenticated &&
                      currentUser == owner &&
                      generation == _connectionGeneration &&
                      identical(channel, _channel);
                  final service = SignalE2eeService.instance;
                  updated = await ContactContinuityRouter(
                    readHead: (peer) => service.contactContinuityHead(
                      peer,
                      isSessionCurrent: current,
                    ),
                    fetchDirectory: _requestContinuityDirectory,
                    applyVerified:
                        (peer, bundle, account, certificates, check) =>
                            service.acceptContinuityVerifiedRemoteBundle(
                              peer,
                              bundle,
                              expectedAccountId: account,
                              certificates: certificates,
                              isSessionCurrent: check,
                            ),
                  ).applyIfChanged(username, data, isCurrent: current);
                }
                if (!updated) {
                  if (!isAuthenticated ||
                      generation != _connectionGeneration ||
                      !identical(channel, _channel))
                    throw StateError('E2EE response connection changed');
                  await SignalE2eeService.instance.processRemoteBundle(
                    username,
                    data,
                  );
                }
                request.complete(data);
              } catch (error) {
                request.completeError(error);
              }
            }
          } else {
            request.completeError(
              StateError(data['reason']?.toString() ?? 'E2EE keys unavailable'),
            );
          }
        }
        return;
      }

      if (type == 'e2ee_bundle_published') {
        final request = _e2eePublishRequest;
        _e2eePublishRequest = null;
        if (request != null && !request.isCompleted) {
          request.complete(data['ok'] == true);
        }
        return;
      }

      if (type == 'e2ee_invite_response') {
        final peer = data['from']?.toString().trim() ?? '';
        final accepted = data['accepted'] == true;
        final user = currentUser?.trim() ?? '';
        if (peer.isNotEmpty && user.isNotEmpty) {
          if (accepted) {
            _e2eeActivePeers.add(peer);
          } else {
            _e2eeActivePeers.remove(peer);
          }
          await E2eeSettingsService.instance.setPeerActive(
            user,
            peer,
            accepted,
          );
          if (!accepted) {
            // Preserve Signal session and remote identity on legacy invite rejection.
            await E2eeSettingsService.instance.clearFingerprintVerification(
              user,
              peer,
            );
          }
        }
      }

      // Temporary messages are never forwarded to UI as raw ciphertext or
      // plaintext. Only successfully decrypted, session-bound payloads pass.
      if (type == 'enigma_session_cleanup_ack_status_v2') {
        final scope = _temporaryScope();
        final id = data['sessionId'];
        if (scope != null &&
            _enigmaV2ClientReady &&
            data['success'] == true &&
            id is String &&
            RegExp(r'^[a-f0-9]{48}$').hasMatch(id)) {
          try {
            await TemporaryRecoveryStore().confirmCleanupAcknowledged(
              scope.accountId,
              id,
            );
          } catch (_) {
            // Retain the journal until acknowledgement persistence succeeds.
          }
        }
        return;
      }

      if (type == 'temporary_contact_ended') {
        final endedScope = _temporaryScope();
        if (endedScope == null) return;
        final id = data['sessionId']?.toString().trim().toLowerCase() ?? '';
        if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(id)) return;
        // Server authenticates the recipient and authorizes this revocation.
        // A restored guest may already have lost the in-memory role, so
        // suppressing the event here would leave their chat screen open.
        _temporaryRoles.remove(id);
        _temporaryUncertainSessions.add(id);
        if (_enigmaV2ClientReady) {
          try {
            await TemporaryRecoveryStore().rememberConfirmedRevocation(
              endedScope.accountId,
              id,
            );
          } catch (_) {
            // Continue best-effort immediate cleanup.
          }
        }
        await _purgeEndedTemporaryQueue(id, endedScope);
        try {
          final store = TemporaryRecoveryStore();
          if (_enigmaV2ClientReady) {
            final cleaned = await store.retryConfirmedRevocation(
              endedScope.accountId,
              id,
            );
            if (cleaned &&
                _temporaryCurrent(endedScope) &&
                data['deliveryProtocolVersion'] == 2) {
              _send('enigma_session_cleanup_ack_v2', {'sessionId': id});
            }
          } else {
            await store.purgeConfirmedEndedSession(endedScope.accountId, id);
          }
        } catch (_) {
          // Keep recovery metadata when secure cleanup cannot be confirmed.
        }
        if (!_temporaryCurrent(endedScope)) return;
        _temporaryE2eeServices.remove(id);
        _temporaryE2eeServices.remove(
          endedScope.accountId + ':' + id + ':owner',
        );
        _temporaryE2eeServices.remove(
          endedScope.accountId + ':' + id + ':guest',
        );
        _notifyHandlers(message);
        return;
      }

      if (type == 'temporary_contact_joined' &&
          (data['deliveryProtocolVersion'] == 2 || data['asyncVersion'] == 1)) {
        final scope = _temporaryScope();
        if (scope == null ||
            !_enigmaV2ClientReady ||
            !_temporaryQueueClientReady)
          return;
        if (!TemporaryDeliveryProtocol.admitsV2Session(
          data,
          clientReady: _enigmaV2ClientReady,
        ))
          return;
        final lifetime = EnigmaSessionLifetime.fromServer(
          data,
          DateTime.now().toUtc(),
        );
        final id = data['sessionId'];
        final role = data['role'];
        if (lifetime == null ||
            id is! String ||
            role is! String ||
            _temporaryUncertainSessions.contains(id))
          return;
        if (_enigmaV2Keys.containsKey(id) ||
            _temporaryQueueKeys.containsKey(id) ||
            _temporaryRoles.containsKey(id))
          return;
        _notifyHandlers({
          'type': 'enigma_v2_activation_required',
          'data': Map<String, dynamic>.from(data),
        });
        return;
      }

      if (type == 'temporary_contact_joined') {
        final scope = _temporaryScope();
        if (scope == null) return;
        if (data['success'] == false) {
          _notifyHandlers(message);
          return;
        }
        if (TemporaryDeliveryProtocol.admitsQueuedSession(
          data,
          clientReady: _temporaryQueueClientReady,
        )) {
          final installed = await _installTemporaryQueueReceiver(data, scope);
          if (!_temporaryCurrent(scope)) return;
          final id = data['sessionId'];
          final role = data['role'];
          if (installed &&
              id is String &&
              role is String &&
              _temporaryKeyScopeCurrent(id, role, scope)) {
            _notifyHandlers(message);
          } else {
            // Duplicate confirmations must not invalidate a live session.
            final existing = id is String ? _temporaryQueueKeys[id] : null;
            if (existing != null && existing.role == role && existing.current())
              return;
            _notifyHandlers({
              'type': 'temporary_contact_joined',
              'data': <String, dynamic>{
                'success': false,
                'code': 'queue_session_unavailable',
              },
            });
          }
          return;
        }
        if (!TemporaryDeliveryProtocol.admitsLegacySession(data)) {
          _notifyHandlers({
            'type': 'temporary_contact_joined',
            'data': <String, dynamic>{
              'success': false,
              'code': 'delivery_mode_mismatch',
            },
          });
          return;
        }
        final sessionId =
            data['sessionId']?.toString().trim().toLowerCase() ?? '';
        final role = data['role']?.toString().trim().toLowerCase() ?? '';
        try {
          temp_e2ee.TemporarySignalE2eeService.identityForSession(
            sessionId,
            role,
          );
        } catch (_) {
          return;
        }
        if (_temporaryQueueKeys.containsKey(sessionId)) return;
        _temporaryRoles[sessionId] = role;
        _notifyHandlers(message);
        unawaited(_prepareTemporaryE2ee(sessionId, role));
        return;
      }

      if (type == 'temporary_e2ee_bundle_published') {
        final scope = _temporaryScope();
        if (scope == null) return;
        final sessionId =
            data['sessionId']?.toString().trim().toLowerCase() ?? '';
        final request = _temporaryPublishRequests.remove(sessionId);
        if (request != null && !request.isCompleted) {
          request.complete(data['ok'] == true);
        }
        return;
      }

      if (type == 'temporary_e2ee_prekey_bundle') {
        final scope = _temporaryScope();
        if (scope == null) return;
        final sessionId =
            data['sessionId']?.toString().trim().toLowerCase() ?? '';
        final request = _temporaryBundleRequests.remove(sessionId);
        if (request != null && !request.isCompleted) {
          if (data['available'] == true &&
              data['version'] == 2 &&
              data['protocol'] == 'signal-pqxdh-double-ratchet') {
            request.complete(Map<String, dynamic>.from(data));
          } else {
            request.completeError(
              StateError('Temporary E2EE keys unavailable'),
            );
          }
        }
        return;
      }

      if (type == 'temporary_message_status') {
        if (_temporaryScope() == null) return;
        final id = data['sessionId']?.toString() ?? '';
        final mid = data['messageId']?.toString() ?? '';
        final request = _temporarySendRequests['$id/$mid'];
        if (request != null && !request.isCompleted) {
          request.complete(
            _temporaryQueueKeys.containsKey(id)
                ? TemporaryDeliveryProtocol.acceptedQueuedSend(data)
                : TemporaryDeliveryProtocol.acceptedSend(data),
          );
        }
        return;
      }

      if (TemporaryDeliveryProtocol.isV2Control(type)) {
        await _routeEnigmaV2(type, data);
        return;
      }
      if (TemporaryDeliveryProtocol.isQueueControl(type)) {
        await _routeTemporaryQueue(type, data);
        return;
      }

      if (type == 'temporary_message') {
        // Queue traffic must never reach the legacy Signal ratchet.
        if (!TemporaryDeliveryProtocol.isLegacyEnvelope(data)) {
          await _routeTemporaryQueue(type, data);
          return;
        }
        final scope = _temporaryScope();
        if (scope == null) return;
        final sessionId =
            data['sessionId']?.toString().trim().toLowerCase() ?? '';
        final role = data['role']?.toString().trim().toLowerCase() ?? '';
        final messageId = data['messageId']?.toString().trim() ?? '';
        final outerTime = data['time']?.toString() ?? '';
        if (messageId.isEmpty ||
            outerTime.isEmpty ||
            _temporaryRoles[sessionId] != role ||
            data['e2ee'] != true ||
            data['e2eeVersion'] != 2 ||
            data['e2eeProtocol'] != 'signal')
          return;
        try {
          final localId = temp_e2ee
              .TemporarySignalE2eeService.identityForSession(sessionId, role);
          final peerId =
              temp_e2ee.TemporarySignalE2eeService.peerIdentityForSession(
                sessionId,
                role,
              );
          final service = _temporaryService(sessionId, role, scope);
          await service.initializeForIdentity(localId);
          if (!_temporaryCurrent(scope)) return;
          final decrypted = await service.decrypt(peerId, data);
          if (!_temporaryCurrent(scope)) return;
          if (decrypted['sessionId']?.toString() != sessionId ||
              decrypted['messageId']?.toString() != messageId ||
              decrypted['time']?.toString() != outerTime ||
              (decrypted['text']?.toString() ?? '').isEmpty) {
            throw const FormatException('Temporary E2EE envelope mismatch');
          }
          _notifyHandlers({
            'type': 'temporary_message',
            'data': <String, dynamic>{
              'sessionId': sessionId,
              'role': role,
              'messageId': messageId,
              'time': outerTime,
              'text': decrypted['text'],
              'e2ee': true,
              'e2eeVersion': 2,
              'e2eeProtocol': 'signal',
            },
          });
          if (data['cipherType'] == 3) {
            unawaited(_prepareTemporaryE2ee(sessionId, role));
          }
        } catch (_) {
          if (_temporaryCurrent(scope)) {
            _notifyHandlers({
              'type': 'temporary_message_error',
              'data': <String, dynamic>{
                'sessionId': sessionId,
                'messageId': messageId,
                'reason': 'Не удалось расшифровать временное сообщение',
              },
            });
          }
        }
        return;
      }

      if (type == 'e2ee_message_error') {
        final id = data['id']?.toString().trim() ?? '';
        final user = currentUser?.trim() ?? '';
        if (id.isNotEmpty && user.isNotEmpty) {
          _e2eeSendingIds.remove(id);
          final retryable =
              data['retryable'] == true ||
              data['code']?.toString() == 'e2ee_keys_pending';
          final status = retryable ? 'queued' : 'failed';
          StorageService.updateOutboxStatus(user, id, status);
          final local = StorageService.getOutboxMessages(user)
              .where((item) => item['id']?.toString() == id)
              .cast<Map<String, dynamic>?>()
              .firstWhere((item) => item != null, orElse: () => null);
          _notifyHandlers({
            'type': retryable ? 'outbox_queued' : 'outbox_failed',
            'data': {
              ...?local,
              'id': id,
              'status': status,
              if (retryable) 'waitingForE2ee': true,
              'reason':
                  data['reason']?.toString() ??
                  'Защищённое сообщение не отправлено',
            },
          });
        }
        return;
      }

      // ======================================
      // ВХОДЯЩЕЕ СООБЩЕНИЕ
      // ======================================

      if (type == 'message') {
        // Never accept a live private message as plaintext.
        // Existing local message history is not modified here.
        if (!const E2eeInboundPolicy().allowsNetworkMessage(
          e2eeMarker: data['e2ee'],
        )) {
          print('E2EE: plaintext private delivery rejected');
          return;
        }
        if (data['e2ee'] == true) {
          final from = data['from']?.toString().trim() ?? '';
          try {
            if (currentUser?.trim().isNotEmpty != true || from.isEmpty) {
              throw StateError('E2EE sender or local identity is missing');
            }
            await SignalE2eeService.instance.initializeForUser(currentUser!);
            final decrypted = await SignalE2eeService.instance.decrypt(
              from,
              data,
            );
            final outerId = data['id']?.toString() ?? '';
            final outerTo = data['to']?.toString() ?? '';
            if (decrypted['id']?.toString() != outerId ||
                decrypted['from']?.toString() != from ||
                decrypted['to']?.toString() != outerTo) {
              throw const FormatException('E2EE envelope mismatch');
            }
            data
              ..addAll(decrypted)
              ..['e2ee'] = true
              ..['e2eeVersion'] = 2;
            message['data'] = data;
            if (data['cipherType'] == 3) {
              unawaited(_prepareE2ee(currentUser!));
            }
            if (decrypted['kind'] == 'private_edit_v1') {
              // Signal decrypt and envelope identity checks succeeded.
              // Do not treat an edit as a new chat message.
              // The chat consumer will validate the target and persist it.
              // Signal decryption may outlive the WebSocket or account.
              // Never deliver a stale edit into another active session.
              if (!SocketEventGenerationGuard.isCurrent(
                    eventGeneration: generation,
                    currentGeneration: _connectionGeneration,
                    eventChannel: channel,
                    currentChannel: _channel,
                  ) ||
                  !isAuthenticated ||
                  currentUser?.trim() != outerTo.trim() ||
                  from == outerTo ||
                  outerTo.trim().isEmpty) {
                return;
              }
              // Persist the verified edit even when ChatScreen is closed.
              // No UI listener is required for the durable mutation.
              final owner = outerTo.trim();
              final peer = from;
              final targetId =
                  decrypted['targetMessageId']?.toString().trim() ?? '';
              final editId = decrypted['id']?.toString().trim() ?? '';
              if (targetId.isEmpty || editId.isEmpty) return;

              bool saved = false;
              try {
                saved = await StorageService.mutateMessagesDurably(
                  owner,
                  peer,
                  (current) {
                    Map<String, dynamic>? original;
                    for (final item in current) {
                      if (item['id']?.toString().trim() == targetId &&
                          item['from']?.toString().trim() == peer &&
                          item['to']?.toString().trim() == owner) {
                        original = Map<String, dynamic>.from(item);
                        break;
                      }
                    }

                    if (original == null ||
                        !PrivateE2eeEditProtocol.canApply(
                          payload: decrypted,
                          original: original,
                          authenticatedFrom: from,
                          localUser: owner,
                          peer: peer,
                        )) {
                      return null;
                    }

                    for (final item in current) {
                      if (item['id']?.toString().trim() == targetId &&
                          item['from']?.toString().trim() == peer &&
                          item['to']?.toString().trim() == owner) {
                        item['text'] = decrypted['newText'];
                        item['isEdited'] = true;
                        item['editedAt'] = decrypted['editedAt'];
                        item['lastEditEventId'] = editId;
                      }

                      final reply = item['replyTo'];
                      if (reply is Map &&
                          reply['id']?.toString().trim() == targetId) {
                        item['replyTo'] = {
                          ...Map<String, dynamic>.from(reply),
                          'text': decrypted['newText'],
                        };
                      }
                    }
                    return current;
                  },
                );
              } catch (_) {
                // Do not disclose edited text or Signal session details.
              }

              // Duplicate delivery is safe if this exact edit was saved.
              if (!saved) {
                saved = StorageService.getMessagesVisibleForOwner(owner, peer)
                    .any(
                      (item) =>
                          item['id']?.toString().trim() == targetId &&
                          item['from']?.toString().trim() == peer &&
                          item['to']?.toString().trim() == owner &&
                          item['e2ee'] == true &&
                          item['lastEditEventId']?.toString().trim() == editId,
                    );
              }

              if (!saved ||
                  !SocketEventGenerationGuard.isCurrent(
                    eventGeneration: generation,
                    currentGeneration: _connectionGeneration,
                    eventChannel: channel,
                    currentChannel: _channel,
                  ) ||
                  !isAuthenticated ||
                  currentUser?.trim() != owner) {
                return;
              }

              // Notify the open chat only after durable persistence.
              _notifyHandlers({
                'type': 'private_e2ee_edit',
                'data': {...decrypted, 'authenticatedFrom': from},
              });
              return;
            }
          } catch (error) {
            final signalFailure = error.toString().toLowerCase();
            final signalCategory = signalFailure.contains('identity')
                ? 'IDENTITY'
                : signalFailure.contains('session')
                ? 'SESSION'
                : signalFailure.contains('duplicate')
                ? 'DUPLICATE'
                : signalFailure.contains('mac') ||
                      signalFailure.contains('authentication')
                ? 'AUTHENTICATION'
                : signalFailure.contains('prekey') ||
                      signalFailure.contains('pre-key')
                ? 'PREKEY'
                : signalFailure.contains('cipher') ||
                      signalFailure.contains('decrypt')
                ? 'CIPHER'
                : 'OTHER';
            final signalDetail =
                signalFailure.contains('untrusted identity') ||
                    signalFailure.contains('identity changed')
                ? 'IDENTITY_CHANGED'
                : signalFailure.contains('invalid mac') ||
                      signalFailure.contains('bad mac') ||
                      signalFailure.contains('mac verification')
                ? 'MAC_FAILURE'
                : signalFailure.contains('duplicate')
                ? 'DUPLICATE_MESSAGE'
                : signalFailure.contains('invalid prekey') ||
                      signalFailure.contains('invalid pre-key')
                ? 'INVALID_PREKEY'
                : signalFailure.contains('no session') ||
                      signalFailure.contains('session not found')
                ? 'MISSING_SESSION'
                : signalFailure.contains('invalid message') ||
                      signalFailure.contains('invalidmessage')
                ? 'INVALID_MESSAGE'
                : signalFailure.contains('invalid key')
                ? 'INVALID_KEY'
                : signalFailure.contains('decrypt')
                ? 'GENERIC_DECRYPT'
                : 'UNCLASSIFIED';
            final messageTime = DateTime.tryParse(
              data['time']?.toString() ?? '',
            );
            final messageAge = messageTime == null
                ? 'UNKNOWN'
                : DateTime.now().toUtc().difference(messageTime.toUtc()) >
                      const Duration(minutes: 5)
                ? 'OLDER_THAN_5_MIN'
                : 'RECENT_OR_FUTURE';
            print(
              'FENYVO_E2EE_RX category=$signalCategory '
              'detail=$signalDetail age=$messageAge '
              'type=${error.runtimeType}',
            );
            data
              ..['text'] = '🔒 Не удалось расшифровать сообщение'
              ..['e2eeError'] = true;
            message['data'] = data;
            // Report only a verified connection and the failed message ID.
            // No plaintext, ciphertext or key material leaves this handler.
            final failureId = data['id']?.toString().trim() ?? '';
            final failureTo = data['to']?.toString().trim() ?? '';
            final failureOwner = currentUser?.trim() ?? '';
            if (SocketEventGenerationGuard.isCurrent(
                  eventGeneration: generation,
                  currentGeneration: _connectionGeneration,
                  eventChannel: channel,
                  currentChannel: _channel,
                ) &&
                isAuthenticated &&
                failureOwner.isNotEmpty &&
                failureOwner == failureTo &&
                from.isNotEmpty &&
                from != failureOwner &&
                data['e2ee'] == true &&
                RegExp(r'^[A-Za-z0-9_-]{6,120}$').hasMatch(failureId)) {
              _send('e2ee_decrypt_failed', {
                'messageId': failureId,
                'from': from,
              });
            }
            // A local diagnostic UI event only; no key material, ciphertext,
            // plaintext, or unverified recovery instruction is emitted.
            if (from.isNotEmpty &&
                from != (currentUser?.trim() ?? '') &&
                SocketEventGenerationGuard.isCurrent(
                  eventGeneration: generation,
                  currentGeneration: _connectionGeneration,
                  eventChannel: channel,
                  currentChannel: _channel,
                ) &&
                isAuthenticated) {
              _notifyHandlers({
                'type': 'e2ee_local_decrypt_failure',
                'data': {'peer': from},
              });
            }
            print('🔒 E2EE: сообщение не расшифровано');
            return;
          }
        }

        final from = data['from']?.toString().trim() ?? '';

        final text = data['text']?.toString().trim() ?? '';

        final messageType =
            data['messageType']?.toString().trim().toLowerCase() ?? 'text';

        final voiceDurationMs = int.tryParse(
          data['voiceDurationMs']?.toString() ?? '',
        );

        final fileName = data['fileName']?.toString().trim();

        // Уведомление показываем только если:
        // 1. сообщение не от самого себя;
        // 2. это не повтор офлайн-сообщений;
        // 3. чат с этим человеком НЕ открыт.
        if (from.isNotEmpty &&
            text.isNotEmpty &&
            from != currentUser &&
            !_receivingOfflineMessages &&
            AppVisibility.instance.foreground &&
            from == _activeChatUser) {
          unawaited(
            FenyvoSoundService.instance.playChat(
              FenyvoSound.incoming,
              scope: ChatMuteScope.privateChat,
              chatId: from,
              eventCurrent: () => _activeChatUser == from,
            ),
          );
        }

        if (from.isNotEmpty &&
            text.isNotEmpty &&
            from != currentUser &&
            AppVisibility.shouldNotify(
              foreground: AppVisibility.instance.foreground,
              sameChat: from == _activeChatUser,
            ) &&
            !_receivingOfflineMessages) {
          unawaited(() async {
            final account = currentAccountId;
            final owner = currentUser;
            final generation = deviceTransferSessionGeneration;

            bool current() =>
                isAuthenticated &&
                currentAccountId == account &&
                currentUser == owner &&
                deviceTransferSessionGeneration == generation;

            bool silent = false;

            if ((Platform.isWindows || Platform.isAndroid) && account != null) {
              try {
                silent = !await ChatMuteStore().allowsSound(
                  accountId: account,
                  scope: ChatMuteScope.privateChat,
                  chatId: from,
                  now: DateTime.now(),
                );
              } catch (_) {
                silent = true;
              }

              if (!current()) return;
            }

            try {
              await NotificationService.instance.showMessageNotification(
                from: from,
                message: text,
                messageType: messageType,
                voiceDurationMs: voiceDurationMs,
                fileName: fileName,
                silent: silent,
              );
            } catch (_) {
              // Notification failure must not interrupt messaging.
            }
          }());

          print(
            '🔔 Уведомление о сообщении: '
            '$from',
          );
        } else if (from.isNotEmpty && from == _activeChatUser) {
          print(
            '💬 Чат с $from открыт — '
            'уведомление не показываем',
          );
        }
      }

      // ======================================
      // ПОДТВЕРЖДЕНИЕ ДОСТАВКИ
      // ======================================

      if (type == 'message_delivered') {
        final messageId = data['messageId']?.toString().trim() ?? '';
        // Only a validated recipient acknowledgement can retire
        // an accepted, encrypted message from the recovery outbox.
        if (SocketEventGenerationGuard.isCurrent(
              eventGeneration: generation,
              currentGeneration: _connectionGeneration,
              eventChannel: channel,
              currentChannel: _channel,
            ) &&
            isAuthenticated) {
          final owner = currentUser?.trim() ?? '';
          final ackFrom = data['from']?.toString().trim() ?? '';
          final ackTo = data['to']?.toString().trim() ?? '';

          if (owner.isNotEmpty &&
              ackFrom == owner &&
              ackTo.isNotEmpty &&
              ackTo != owner &&
              messageId.isNotEmpty) {
            final matching = StorageService.getOutboxMessages(owner)
                .where(
                  (item) =>
                      item['id']?.toString().trim() == messageId &&
                      item['from']?.toString().trim() == owner &&
                      item['to']?.toString().trim() == ackTo &&
                      item['e2ee'] == true &&
                      (item['status']?.toString() == 'server_accepted' ||
                          item['status']?.toString() == 'decrypt_failed'),
                )
                .toList();

            if (matching.length == 1) {
              StorageService.removeOutboxMessage(owner, messageId);
            }
          }
        }

        if (messageId.isNotEmpty) {
          print(
            '✓✓ Сообщение доставлено: '
            '$messageId',
          );
        }
      }

      // ======================================
      // ПОДТВЕРЖДЕНИЕ ПРОЧТЕНИЯ
      // ======================================

      if (type == 'message_read') {
        final messageId = data['messageId']?.toString().trim() ?? '';

        if (messageId.isNotEmpty) {
          print(
            '👁️ Сообщение прочитано: '
            '$messageId',
          );
        }
      }

      // ======================================
      // УВЕДОМЛЕНИЕ О СЕРДЕЧКЕ
      // ======================================

      if (type == 'group_message') {
        final groupId = data['groupId']?.toString() ?? '';
        final from = data['from']?.toString() ?? '';
        final callScoped = data['scope']?.toString() == 'group_call';
        if (groupId.isNotEmpty &&
            from.isNotEmpty &&
            from != currentUser &&
            !callScoped &&
            !_receivingOfflineMessages &&
            AppVisibility.instance.foreground &&
            activeGroupId == groupId) {
          unawaited(
            FenyvoSoundService.instance.playChat(
              FenyvoSound.incoming,
              scope: ChatMuteScope.groupChat,
              chatId: groupId,
              eventCurrent: () => activeGroupId == groupId,
            ),
          );
        }

        if (groupId.isNotEmpty &&
            from.isNotEmpty &&
            from != currentUser &&
            !callScoped &&
            AppVisibility.shouldNotify(
              foreground: AppVisibility.instance.foreground,
              sameChat: activeGroupId == groupId,
            )) {
          unawaited(() async {
            final account = currentAccountId;
            final owner = currentUser;
            final generation = deviceTransferSessionGeneration;
            final message = data['text']?.toString() ?? 'Новое сообщение';

            bool current() =>
                isAuthenticated &&
                currentAccountId == account &&
                currentUser == owner &&
                deviceTransferSessionGeneration == generation;

            bool silent = false;

            if ((Platform.isWindows || Platform.isAndroid) && account != null) {
              try {
                silent = !await ChatMuteStore().allowsSound(
                  accountId: account,
                  scope: ChatMuteScope.groupChat,
                  chatId: groupId,
                  now: DateTime.now(),
                );
              } catch (_) {
                silent = true;
              }

              if (!current()) return;
            }

            try {
              await NotificationService.instance.showGroupMessageNotification(
                groupId: groupId,
                from: from,
                message: message,
                silent: silent,
              );
            } catch (_) {
              // Notification failure must not interrupt messaging.
            }
          }());
        }
      }

      if (type == 'reaction_update') {
        final changedBy = data['changedBy']?.toString().trim() ?? '';

        final reactionAdded = data['reactionAdded'] == true;

        if (reactionAdded && changedBy.isNotEmpty && changedBy != currentUser) {
          if (AppVisibility.instance.foreground &&
              changedBy == _activeChatUser &&
              !_receivingOfflineMessages) {
            unawaited(
              FenyvoSoundService.instance.playChat(
                FenyvoSound.reactionReceived,
                scope: ChatMuteScope.privateChat,
                chatId: changedBy,
                eventCurrent: () => _activeChatUser == changedBy,
              ),
            );
          } else {
            unawaited(() async {
              final account = currentAccountId;
              final owner = currentUser;
              final generation = deviceTransferSessionGeneration;

              bool current() =>
                  isAuthenticated &&
                  currentAccountId == account &&
                  currentUser == owner &&
                  deviceTransferSessionGeneration == generation;

              if (account == null || account.isEmpty || !current()) {
                return;
              }

              var silent = true;

              try {
                silent = !await ChatMuteStore().allowsSound(
                  accountId: account,
                  scope: ChatMuteScope.privateChat,
                  chatId: changedBy,
                  now: DateTime.now(),
                );
              } catch (_) {
                // Keep the visual notification without unexpected audio.
              }

              if (!current()) return;

              try {
                await NotificationService.instance.showReactionNotification(
                  from: changedBy,
                  silent: silent,
                );
              } catch (_) {
                // Notification failure must not interrupt messaging.
              }
            }());
          }

          print(
            '❤️ Уведомление о реакции: '
            '$changedBy',
          );
        }
      }

      // ======================================
      // АВАТАРКА ОТ СЕРВЕРА
      // ======================================

      if (type == 'avatar_data') {
        final username = data['username']?.toString() ?? '';

        final avatar = data['avatar']?.toString() ?? '';

        if (username.isNotEmpty) {
          if (avatar.isNotEmpty) {
            StorageService.saveAvatar(username, avatar);

            print(
              '🖼️ Аватарка получена и сохранена: '
              '$username',
            );
          } else {
            StorageService.removeAvatar(username);

            print(
              '🗑️ У пользователя нет аватарки: '
              '$username',
            );
          }
        }
      }

      // ======================================
      // АВАТАРКА ОБНОВЛЕНА
      // ======================================

      if (type == 'avatar_updated') {
        final username = data['username']?.toString() ?? '';

        if (username.isNotEmpty) {
          requestAvatar(username);
        }
      }

      // V621: медиа больше не декодируем в WebSocket-обработчике.
      // Сервер присылает только mediaId; загрузка выполняется лениво.

      if (type == 'message_sent') {
        final id = data['id']?.toString().trim() ?? '';
        final user = currentUser?.trim() ?? '';
        if (id.isNotEmpty && user.isNotEmpty) {
          final editPolicy = const PrivateE2eeEditDeliveryPolicy();
          final pending = StorageService.getOutboxMessages(user)
              .where((item) => item['id']?.toString() == id)
              .cast<Map<String, dynamic>?>()
              .firstWhere((item) => item != null, orElse: () => null);

          if (pending != null && editPolicy.isEditOperation(pending)) {
            final peer = pending['to']?.toString().trim() ?? '';
            final validAck =
                data['e2ee'] == true &&
                data['from']?.toString().trim() == user &&
                data['to']?.toString().trim() == peer &&
                editPolicy.suppressOrdinaryMessageForAck(
                  queued: pending,
                  acknowledgedId: id,
                );

            if (!validAck ||
                !editPolicy.isValidEditOperation(pending) ||
                peer.isEmpty ||
                peer == user ||
                pending['from']?.toString().trim() != user) {
              _e2eeSendingIds.remove(id);
              StorageService.updateOutboxStatus(user, id, 'failed');
              return;
            }

            // Discard ACK from a replaced connection/account.
            if (!SocketEventGenerationGuard.isCurrent(
                  eventGeneration: generation,
                  currentGeneration: _connectionGeneration,
                  eventChannel: channel,
                  currentChannel: _channel,
                ) ||
                currentUser?.trim() != user) {
              return;
            }

            bool saved = false;
            try {
              saved = await StorageService.mutateMessagesDurably(user, peer, (
                current,
              ) {
                Map<String, dynamic>? originalMessage;
                final targetId =
                    pending['targetMessageId']?.toString().trim() ?? '';

                for (final item in current) {
                  if (item['id']?.toString().trim() == targetId &&
                      item['from']?.toString().trim() == user &&
                      item['to']?.toString().trim() == peer) {
                    originalMessage = Map<String, dynamic>.from(item);
                    break;
                  }
                }

                if (originalMessage == null ||
                    !PrivateE2eeEditProtocol.canApply(
                      payload: pending,
                      original: originalMessage,
                      authenticatedFrom: user,
                      localUser: user,
                      peer: peer,
                    )) {
                  return null;
                }

                for (final item in current) {
                  if (item['id']?.toString().trim() == targetId &&
                      item['from']?.toString().trim() == user &&
                      item['to']?.toString().trim() == peer) {
                    item['text'] = pending['newText'];
                    item['isEdited'] = true;
                    item['editedAt'] = pending['editedAt'];
                    item['lastEditEventId'] = id;
                  }

                  final reply = item['replyTo'];
                  if (reply is Map &&
                      reply['id']?.toString().trim() == targetId) {
                    item['replyTo'] = {
                      ...Map<String, dynamic>.from(reply),
                      'text': pending['newText'],
                    };
                  }
                }
                return current;
              });
            } catch (_) {
              // Do not log edited text or encrypted session data.
            }

            // Persistence may already have completed on an earlier ACK.
            // An already-applied event is a successful idempotent result.
            if (!saved) {
              saved = StorageService.getMessagesVisibleForOwner(user, peer).any(
                (item) =>
                    item['id']?.toString().trim() ==
                        pending['targetMessageId']?.toString().trim() &&
                    item['from']?.toString().trim() == user &&
                    item['to']?.toString().trim() == peer &&
                    item['e2ee'] == true &&
                    item['lastEditEventId']?.toString().trim() == id,
              );
            }

            // An asynchronous write must not finish against another login.
            if (!SocketEventGenerationGuard.isCurrent(
                  eventGeneration: generation,
                  currentGeneration: _connectionGeneration,
                  eventChannel: channel,
                  currentChannel: _channel,
                ) ||
                currentUser?.trim() != user) {
              return;
            }

            _e2eeSendingIds.remove(id);

            if (!saved) {
              // Retain pending operation rather than lose confirmed edit.
              StorageService.updateOutboxStatus(user, id, 'queued');
              return;
            }

            StorageService.removeOutboxMessage(user, id);

            if (!SocketEventGenerationGuard.isCurrent(
                  eventGeneration: generation,
                  currentGeneration: _connectionGeneration,
                  eventChannel: channel,
                  currentChannel: _channel,
                ) ||
                currentUser?.trim() != user) {
              return;
            }

            _notifyHandlers({
              'type': 'private_e2ee_edit_sent',
              'data': {
                'id': id,
                'to': peer,
                'operation': Map<String, dynamic>.from(pending),
              },
            });
            return;
          }

          _e2eeSendingIds.remove(id);
          if (data['e2ee'] == true) {
            final local = StorageService.getOutboxMessages(user)
                .where((item) => item['id']?.toString() == id)
                .cast<Map<String, dynamic>?>()
                .firstWhere((item) => item != null, orElse: () => null);
            if (local != null) {
              final confirmedTime = data['time'];
              data.addAll(Map<String, dynamic>.from(local));
              if (confirmedTime != null) data['time'] = confirmedTime;
              data
                ..remove('requiresE2ee')
                ..remove('status');
              message['data'] = data;
            }
          }
          if (data['e2ee'] == true) {
            // Server acceptance is not proof of successful decryption.
            StorageService.updateOutboxStatus(user, id, 'server_accepted');
          } else {
            StorageService.removeOutboxMessage(user, id);
          }
          _notifyHandlers({'type': 'outbox_sent', 'data': data});
        }
      }

      if (const <String>{
            'call_offer',
            'call_answer',
            'call_ice_candidate',
          }.contains(type) &&
          data['e2eeCall'] is Map) {
        final from = data['from']?.toString().trim() ?? '';
        final to = data['to']?.toString().trim() ?? '';
        final id = data['callId']?.toString().trim() ?? '';
        final active = currentUser != null && await isE2eeReadyWith(from);
        if (!active) {
          print('🔒 E2EE CALL: защищённый сигнал отклонён');
          return;
        }
        try {
          await SignalE2eeService.instance.initializeForUser(currentUser!);
          final clear = await SignalE2eeService.instance.decrypt(
            from,
            Map<String, dynamic>.from(data['e2eeCall'] as Map),
          );
          if (clear['kind']?.toString() != type ||
              clear['callId']?.toString() != id ||
              clear['from']?.toString() != from ||
              clear['to']?.toString() != to) {
            throw const FormatException('E2EE call envelope mismatch');
          }
          data
            ..addAll(clear)
            ..remove('e2eeCall')
            ..['callE2ee'] = true;
          message['data'] = data;
        } catch (error) {
          print('🔒 E2EE CALL: сигнал не расшифрован ($error)');
          // Do not leave the caller ringing forever when the peer has a
          // stale/missing Signal session. The caller receives a clear end
          // event and can recreate the session instead.
          if (from.isNotEmpty && id.isNotEmpty) {
            _send('call_reject', {
              'to': from,
              'callId': id,
              'reason': 'e2ee_signal_error',
            });
          }
          return;
        }
      }

      // ======================================
      // ПЕРЕДАЁМ СОБЫТИЕ ЭКРАНАМ
      // ======================================

      // Async E2EE/media work may have run during a reconnect.
      // Do not deliver a completed event from an obsolete connection.
      if (!SocketEventGenerationGuard.isCurrent(
        eventGeneration: generation,
        currentGeneration: _connectionGeneration,
        eventChannel: channel,
        currentChannel: _channel,
      )) {
        return;
      }

      // Refresh anonymous invitations after server-side decline.
      // The refreshed list, not the outgoing frame, controls the UI.
      if (type == 'enigma_direct_invite_decline_status' &&
          isAuthenticated &&
          data['processed'] == true) {
        _send('enigma_direct_invite_pending_get', const {});
      }
      // Never trust an externally supplied internal edit event.
      // Genuine edits are dispatched directly after Signal decryption.
      // Internal edit acknowledgements originate only from the validated
      // local outbox and an authenticated message_sent response.
      if (type == 'private_e2ee_edit_sent') {
        print('E2EE: unverified private edit ACK rejected');
        return;
      }
      if (type == 'private_e2ee_edit') {
        print('E2EE: unverified private edit event rejected');
        return;
      }
      _notifyHandlers(message);
    } catch (error) {
      print('❌ Ошибка обработки сообщения: $error');
    }
  }

  // ========================================
  // FCM TOKEN
  // ========================================

  void _refreshPushLanguageOnResume() {
    if (AppVisibility.instance.foreground) _refreshPushLanguage();
  }

  void _refreshPushLanguage() {
    if (Platform.isAndroid && isAuthenticated) _sendFcmToken();
  }

  static const bool _backgroundPushBindingEnabled = bool.fromEnvironment(
    'FENYVO_BACKGROUND_PUSH_BINDING_TEST',
    defaultValue: false,
  );

  int _backgroundPushRevision = 0;

  Future<void> _clearBackgroundPushBinding() async {
    ++_backgroundPushRevision;

    if (!_backgroundPushBindingEnabled || !Platform.isAndroid) {
      return;
    }

    await BackgroundPushAccountStore().clear();
    await BackgroundPushReceiptStore().clear();
  }

  Future<void> _prepareBackgroundPushBinding(String token) async {
    if (!_backgroundPushBindingEnabled ||
        !Platform.isAndroid ||
        !isAuthenticated) {
      return;
    }

    final account = currentAccountId;
    final owner = currentUser;
    final generation = _connectionGeneration;
    final channel = _channel;

    if (account == null || owner == null || channel == null || token.isEmpty) {
      return;
    }

    final revision = ++_backgroundPushRevision;

    bool current() =>
        revision == _backgroundPushRevision &&
        isAuthenticated &&
        currentAccountId == account &&
        currentUser == owner &&
        generation == _connectionGeneration &&
        identical(channel, _channel) &&
        FirebaseMessagingService.instance.token?.trim() == token;

    try {
      final store = BackgroundPushAccountStore();

      final restored = await store.restoreForAccount(
        accountId: account,
        token: token,
        isCurrent: current,
      );

      if (!current()) return;

      final binding =
          restored ??
          BackgroundPushAccountBinding.create(account, token: token);

      if (!current()) return;

      if (restored == null) {
        await store.clear();

        if (!current()) return;

        await BackgroundPushReceiptStore().clear();

        if (!current()) return;
      } else {
        await BackgroundPushReceiptStore().prune(DateTime.now());

        if (!current()) return;
      }

      await BackgroundPushAccountStore().bind(binding, isCurrent: current);

      if (!current()) return;

      _send('register_fcm_token', {
        'token': token,
        'pushChannelsVersion': 2,
        'pushLanguage':
            push_lang.AppLanguageService.instance.locale?.languageCode ??
            push_ui.PlatformDispatcher.instance.locale.languageCode,
        'localPushVersion': 1,
        'registrationId': binding.registrationId,
      });
    } catch (_) {
      // Do not advertise an unverified registration.
    }
  }

  void _sendFcmToken() {
    if (!isAuthenticated) return;
    final username = currentUser?.trim() ?? '';

    final token = FirebaseMessagingService.instance.token?.trim() ?? '';

    if (username.isEmpty) {
      print(
        '⚠️ FCM token не отправлен: '
        'нет пользователя',
      );

      return;
    }

    if (token.isEmpty) {
      print(
        '⚠️ FCM token не отправлен: '
        'token пустой',
      );

      return;
    }

    if (_backgroundPushBindingEnabled && Platform.isAndroid) {
      unawaited(_prepareBackgroundPushBinding(token));
    }

    _send('register_fcm_token', {
      'token': token,
      if (Platform.isAndroid) 'pushChannelsVersion': 2,
      'pushLanguage':
          push_lang.AppLanguageService.instance.locale?.languageCode ??
          push_ui.PlatformDispatcher.instance.locale.languageCode,
    });

    print(
      '🔥 FCM token отправлен на сервер '
      'для $username',
    );
  }

  // ========================================
  // ПОТЕРЯ СОЕДИНЕНИЯ
  // ========================================

  void _handleDisconnect({
    required String reason,
    int? generation,
    WebSocketChannel? channel,
  }) {
    if (generation != null && generation != _connectionGeneration) {
      print('ℹ️ Игнорировано отключение старого WebSocket');
      return;
    }
    if (channel != null && !identical(channel, _channel)) {
      print('ℹ️ Игнорировано событие заменённого WebSocket');
      return;
    }
    _transferAck.cancel();
    _transferAckScope = null;
    for (final request in _continuityRequests.values) {
      if (!request.result.isCompleted)
        request.result.completeError(
          StateError('Continuity connection closed'),
        );
    }
    _continuityRequests.clear();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _isConnected = false;
    pendingDeviceTransfer.value = null;
    _authenticated = false;
    _clearTemporaryRuntime();
    _e2eeSendingIds.clear();
    final publishRequest = _e2eePublishRequest;
    _e2eePublishRequest = null;
    if (publishRequest != null && !publishRequest.isCompleted) {
      publishRequest.complete(false);
    }
    for (final request in _e2eeBundleRequests.values) {
      if (!request.isCompleted) {
        request.completeError(StateError('Соединение с сервером потеряно'));
      }
    }
    _e2eeBundleRequests.clear();

    _channel = null;

    _receivingOfflineMessages = false;

    _needsResyncAfterLogin = currentUser?.isNotEmpty == true;

    connectionPhase.value = FenyvoConnectionPhase.disconnected;

    if (_manualDisconnect) {
      print(
        '⛔ Ручной выход. '
        'Переподключение запрещено.',
      );

      return;
    }

    _notifyHandlers({
      'type': 'disconnected',
      'data': {'reason': reason},
    });

    _scheduleReconnect();
  }

  // ========================================
  // ПЕРЕПОДКЛЮЧЕНИЕ
  // ========================================

  void _scheduleReconnect() {
    if (_manualDisconnect) {
      return;
    }

    if (_isReconnecting) {
      return;
    }

    if (_serverUrl == null || _serverUrl!.isEmpty) {
      return;
    }

    if (currentUser == null ||
        currentUser!.isEmpty ||
        _lastPassword == null ||
        _lastPassword!.isEmpty) {
      return;
    }

    _isReconnecting = true;

    _reconnectTimer?.cancel();

    _reconnectTimer = Timer(const Duration(seconds: 5), () async {
      _isReconnecting = false;

      if (_manualDisconnect) {
        return;
      }

      final url = _serverUrl;

      final username = currentUser;

      final password = _lastPassword;

      if (url == null || username == null || password == null) {
        return;
      }

      print('🔄 Попытка переподключения...');

      connectionPhase.value = FenyvoConnectionPhase.connecting;

      final connected = await connect(url);

      if (connected && !_manualDisconnect) {
        login(username, password);
      }
    });
  }

  // ========================================
  // ОТПРАВКА НА СЕРВЕР
  // ========================================

  bool _send(String type, Map<String, dynamic> data) {
    if (!_isConnected || _channel == null) {
      print(
        '⚠️ Нет подключения. '
        'Не отправлено: $type',
      );

      return false;
    }

    final message = {'type': type, 'data': data};

    try {
      final json = jsonEncode(message);

      print('📤 Отправлено: $type');

      _channel!.sink.add(json);
      return true;
    } catch (error) {
      print('❌ Ошибка отправки: $error');
      return false;
    }
  }

  Future<void> _flushOutbox() async {
    final user = currentUser?.trim() ?? '';
    if (_flushingOutbox || user.isEmpty || !_isConnected || _channel == null) {
      return;
    }
    _flushingOutbox = true;
    try {
      final queued = StorageService.getOutboxMessages(user);
      for (final item in queued) {
        if (!_isConnected || _channel == null) break;
        final id = item['id']?.toString().trim() ?? '';
        final target = item['to']?.toString().trim() ?? '';
        if (id.isEmpty || target.isEmpty) continue;
        final recoveryStatus = item['status']?.toString() ?? '';
        if (recoveryStatus == 'server_accepted' ||
            recoveryStatus == 'decrypt_failed') {
          continue;
        }
        final editPolicy = const PrivateE2eeEditDeliveryPolicy();
        if (editPolicy.needsDedicatedRetry(item)) {
          if (!editPolicy.isValidEditOperation(item)) {
            StorageService.updateOutboxStatus(user, id, 'failed');
            continue;
          }
          StorageService.updateOutboxStatus(user, id, 'sending');
          unawaited(_sendE2eeMessage(Map<String, dynamic>.from(item)));
          continue;
        }
        StorageService.updateOutboxStatus(user, id, 'sending');
        _notifyHandlers({'type': 'outbox_sending', 'data': item});
        if (const E2eeDeliveryPolicy().mustEncryptOutboxMessage(item)) {
          unawaited(_sendE2eeMessage(Map<String, dynamic>.from(item)));
          continue;
        }
      }
    } finally {
      _flushingOutbox = false;
    }
  }

  // ========================================
  // РЕГИСТРАЦИЯ
  // ========================================

  void register(
    String username,
    String password, {
    required bool termsAccepted,
    required bool ageConfirmed,
  }) {
    _send('register', {
      'username': username.trim(),
      'password': password,
      'termsAccepted': termsAccepted,
      'ageConfirmed': ageConfirmed,
      'termsVersion': '2026-10-01',
      'privacyVersion': '2026-10-01',
    });
  }

  // ========================================
  // ВХОД
  // ========================================

  void login(String username, String password) {
    final user = username.trim();

    if (user.isEmpty || password.isEmpty) {
      return;
    }

    _manualDisconnect = false;

    pendingDeviceTransfer.value = null;
    _clearTemporaryRuntime();

    if (_backgroundPushBindingEnabled && Platform.isAndroid) {
      if (currentUser != null && currentUser != user) {
        unawaited(_clearBackgroundPushBinding().catchError((Object _) {}));
      } else {
        ++_backgroundPushRevision;
      }
    }

    _accountIdentity.clear();
    currentUser = user;

    _lastPassword = password;

    connectionPhase.value = FenyvoConnectionPhase.authenticating;

    _send('login', {'username': user, 'password': password});
  }

  // Explicit consent for accounts registered under older legal versions.
  bool acceptLegal({
    required bool termsAccepted,
    required bool ageConfirmed,
    required String termsVersion,
    required String privacyVersion,
  }) {
    if (!isAuthenticated) return false;
    return _send('accept_legal', {
      'termsAccepted': termsAccepted,
      'ageConfirmed': ageConfirmed,
      'termsVersion': termsVersion,
      'privacyVersion': privacyVersion,
    });
  }

  // ========================================
  // ПОЛЬЗОВАТЕЛИ
  // ========================================

  bool registerRecoveryKey({
    required String publicKeyHex,
    required String password,
  }) {
    if (!_isConnected ||
        !_authenticated ||
        password.isEmpty ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(publicKeyHex)) {
      return false;
    }
    return _send('recovery_key_register', {
      'publicKeyHex': publicKeyHex,
      'password': password,
    });
  }

  bool requestRecoveryChallenge(String username) {
    final user = username.trim();
    if (user.isEmpty || !_isConnected) return false;
    return _send('recovery_challenge_request', {'username': user});
  }

  bool submitRecoveryPassword({
    required String username,
    required String challengeId,
    required String signatureHex,
    required String newPassword,
  }) {
    final user = username.trim();
    if (user.isEmpty ||
        !_isConnected ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(challengeId) ||
        !RegExp(r'^[0-9a-f]{128}$').hasMatch(signatureHex) ||
        newPassword.length < 8 ||
        newPassword.length > 128) {
      return false;
    }
    return _send('recovery_password_submit', {
      'username': user,
      'challengeId': challengeId,
      'signatureHex': signatureHex,
      'newPassword': newPassword,
    });
  }

  /// Fetch this authenticated account's presence privacy settings.
  void getPresencePrivacy({String? requestId}) {
    if (!isAuthenticated) return;
    _send('get_presence_privacy', <String, dynamic>{
      if (requestId != null) 'requestId': requestId,
    });
  }

  /// Update only the provided presence visibility fields.
  /// The server remains authoritative for validation and persistence.
  void updatePresencePrivacy({
    String? onlineVisibility,
    String? lastSeenVisibility,
    String? requestId,
  }) {
    if (!isAuthenticated) return;

    const valid = <String>{'all', 'contacts', 'nobody'};
    final settings = <String, dynamic>{};

    if (onlineVisibility != null) {
      if (!valid.contains(onlineVisibility)) {
        throw ArgumentError.value(onlineVisibility, 'onlineVisibility');
      }
      settings['onlineVisibility'] = onlineVisibility;
    }

    if (lastSeenVisibility != null) {
      if (!valid.contains(lastSeenVisibility)) {
        throw ArgumentError.value(lastSeenVisibility, 'lastSeenVisibility');
      }
      settings['lastSeenVisibility'] = lastSeenVisibility;
    }

    if (settings.isEmpty) return;
    _send('set_presence_privacy', <String, dynamic>{
      'settings': settings,
      if (requestId != null) 'requestId': requestId,
    });
  }

  void getUsers() {
    _send('get_users', {});
  }
  // ========================================
  // GROUPS — STAGE 24
  // SPARTAN_STAGE24_GROUPS
  // ========================================

  void getRegisteredUsers() {
    _send('get_registered_users', {});
  }

  void getGroups() {
    _send('get_groups', {});
  }

  void createGroup(String name, List<String> members) {
    final groupName = name.trim();
    final cleanMembers = members
        .map((user) => user.trim())
        .where((user) => user.isNotEmpty)
        .toSet()
        .toList();

    if (groupName.isEmpty || cleanMembers.isEmpty) {
      return;
    }

    _send('create_group', {'name': groupName, 'members': cleanMembers});
  }

  // SPARTAN_STAGE24_1_ADD_MEMBERS
  void addGroupMembers(String groupId, List<String> members) {
    final id = groupId.trim();
    final cleanMembers = members
        .map((user) => user.trim())
        .where((user) => user.isNotEmpty)
        .toSet()
        .toList();

    if (id.isEmpty || cleanMembers.isEmpty) {
      return;
    }

    _send('add_group_members', {'groupId': id, 'members': cleanMembers});
  }

  // ========================================
  // GROUP MESSAGES - STAGE 25
  // SPARTAN_STAGE25_GROUP_MESSAGES
  // ========================================

  void getGroupMessages(
    String groupId, {
    String? before,
    int limit = 60,
    String? callId,
  }) {
    final id = groupId.trim();
    if (id.isEmpty) return;

    final data = <String, dynamic>{
      'groupId': id,
      'limit': limit.clamp(20, 100),
    };
    final cursor = before?.trim() ?? '';
    if (cursor.isNotEmpty) data['before'] = cursor;
    final scopedCallId = callId?.trim() ?? '';
    if (scopedCallId.isNotEmpty) data['callId'] = scopedCallId;

    _send('get_group_messages', data);
  }

  // ========================================
  // GROUP TYPING - STAGE 30
  // ========================================

  void sendGroupTyping(String groupId, bool isTyping) {
    final id = groupId.trim();

    if (id.isEmpty) {
      return;
    }

    final user = currentUser?.trim() ?? '';

    if (user.isEmpty) {
      return;
    }

    _send('group_typing', {'groupId': id, 'isTyping': isTyping});
  }

  void sendGroupMessage(
    String groupId,
    String text, {
    Map<String, dynamic>? replyTo,
    String? callId,
  }) {
    final id = groupId.trim();

    final messageText = text.trim();

    if (id.isEmpty || messageText.isEmpty) {
      return;
    }

    final data = <String, dynamic>{
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'groupId': id,
      'text': messageText,
      'time': DateTime.now().toIso8601String(),
      if (callId?.trim().isNotEmpty == true) ...{
        'scope': 'group_call',
        'callId': callId!.trim(),
      },
    };

    if (replyTo != null) {
      data['replyTo'] = Map<String, dynamic>.from(replyTo);
    }

    _send('group_message', data);
  }

  // ========================================
  // GROUP MEDIA - STAGE 28
  // SPARTAN_STAGE28_GROUP_MEDIA
  // ========================================

  void sendGroupMediaMessage(
    String groupId, {
    required String messageType,
    required String mediaId,
    required String fileName,
    required int fileSize,
    required String mimeType,
    required String text,
    int? voiceDurationMs,
    Map<String, dynamic>? replyTo,
    String? callId,
  }) {
    final id = groupId.trim();
    final type = messageType.trim().toLowerCase();
    final remoteId = mediaId.trim();
    final name = fileName.trim();
    final mediaMime = mimeType.trim();
    final label = text.trim();

    const supported = <String>{'image', 'video', 'file', 'voice'};
    if (id.isEmpty ||
        !supported.contains(type) ||
        remoteId.isEmpty ||
        name.isEmpty ||
        fileSize <= 0) {
      return;
    }

    final data = <String, dynamic>{
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'groupId': id,
      'text': label.isEmpty ? '📎 Вложение' : label,
      'time': DateTime.now().toIso8601String(),
      'messageType': type,
      'mediaId': remoteId,
      'fileName': name,
      'fileSize': fileSize,
      'mimeType': mediaMime,
      if (callId?.trim().isNotEmpty == true) ...{
        'scope': 'group_call',
        'callId': callId!.trim(),
      },
    };

    if (type == 'voice' && voiceDurationMs != null && voiceDurationMs > 0) {
      data['voiceDurationMs'] = voiceDurationMs;
    }
    if (replyTo != null) {
      data['replyTo'] = Map<String, dynamic>.from(replyTo);
    }
    _send('group_message', data);
  }

  // ========================================
  // GROUP MESSAGE ACTIONS - STAGE 26
  // SPARTAN_STAGE26_GROUP_ACTIONS
  // ========================================

  void editGroupMessage({
    required String groupId,
    required String messageId,
    required String text,
  }) {
    final id = groupId.trim();
    final targetMessageId = messageId.trim();
    final messageText = text.trim();

    if (id.isEmpty || targetMessageId.isEmpty || messageText.isEmpty) {
      return;
    }

    _send('group_edit_message', {
      'groupId': id,
      'messageId': targetMessageId,
      'text': messageText,
    });
  }

  void deleteGroupMessage({
    required String groupId,
    required String messageId,
  }) {
    final id = groupId.trim();
    final targetMessageId = messageId.trim();

    if (id.isEmpty || targetMessageId.isEmpty) {
      return;
    }

    _send('group_delete_message', {
      'groupId': id,
      'messageId': targetMessageId,
    });
  }

  void sendGroupReaction({
    required String groupId,
    required String messageId,
    required String reaction,
  }) {
    final id = groupId.trim();
    final targetMessageId = messageId.trim();
    final reactionValue = reaction.trim();

    if (id.isEmpty || targetMessageId.isEmpty || reactionValue.isEmpty) {
      return;
    }

    _send('group_reaction', {
      'groupId': id,
      'messageId': targetMessageId,
      'reaction': reactionValue,
    });
  }

  // ========================================
  // ОФЛАЙН-СООБЩЕНИЯ
  // ========================================

  // ========================================
  // ЗАПРОСЫ СВЯЗИ
  // ========================================

  Map<String, dynamic>? communicationState(String username) {
    final user = username.trim().toLowerCase();
    if (user.isEmpty) return null;
    return _communicationStates[user];
  }

  bool isCommunicationAccepted(String username) {
    return communicationState(username)?['status'] == 'accepted';
  }

  void requestEnigmaRegularChat(String sessionId) {
    final id = sessionId.trim();
    if (!isAuthenticated || id.isEmpty) return;
    _send('enigma_regular_chat_request', {
      'sessionId': id,
      'requestVersion': 2,
    });
  }

  bool cancelEnigmaRegularChat(String sessionId, String requestId) {
    if (!isAuthenticated ||
        sessionId.isEmpty ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(requestId))
      return false;
    return _send('enigma_regular_chat_cancel', {
      'sessionId': sessionId,
      'requestId': requestId,
    });
  }

  void respondEnigmaRegularChat(
    String sessionId, {
    required bool accepted,
    String? requestId,
  }) {
    final id = sessionId.trim();
    if (!isAuthenticated || id.isEmpty) return;
    _send('enigma_regular_chat_decision', {
      'sessionId': id,
      'accepted': accepted,
      if (requestId != null) 'requestId': requestId,
    });
  }

  void requestCommunication(String username, {String message = ''}) {
    final user = username.trim();
    if (user.isEmpty) return;
    final note = message.trim();
    _send('communication_request', {
      'to': user,
      if (note.isNotEmpty) 'message': note,
    });
  }

  void respondCommunicationRequest(String username, {required bool accepted}) {
    final user = username.trim();
    if (user.isEmpty) return;
    _send('communication_request_response', {
      'from': user,
      'accepted': accepted,
    });
  }

  void getCommunicationState(String username) {
    final user = username.trim();
    if (user.isEmpty) return;
    _send('get_communication_state', {'contact': user});
  }

  /// Запрашивает список подтверждённых контактов
  /// текущего пользователя с сервера Fenyvo.
  void getContacts() {
    _send('get_contacts', const {});
  }

  void getCommunicationRequests() {
    _send('get_communication_requests', const {});
  }

  Map<String, dynamic>? userProfile(String username) {
    final value = _userProfiles[username.trim().toLowerCase()];
    return value == null ? null : Map<String, dynamic>.from(value);
  }

  void getUserProfile(String username) {
    final user = username.trim();
    if (user.isNotEmpty) _send('get_user_profile', {'username': user});
  }

  void updateUserProfile({
    required String about,
    required String region,
    required String statusText,
    required String phone,
    required String birthDate,
    required bool phoneVisible,
    required bool birthDateVisible,
  }) {
    _send('update_user_profile', {
      'about': about.trim(),
      'region': region.trim(),
      'statusText': statusText.trim(),
      'phone': phone.trim(),
      'birthDate': birthDate.trim(),
      'phoneVisible': phoneVisible,
      'birthDateVisible': birthDateVisible,
    });
  }

  void getOfflineMessages() {
    _receivingOfflineMessages = true;

    _send('get_offline_messages', {});
  }

  // ========================================
  // СТАТУС КОНТАКТА / LAST SEEN
  // ========================================

  void getUserStatus(String username) {
    final user = username.trim();

    if (user.isEmpty) {
      return;
    }

    _send('get_user_status', {'username': user});
  }

  // ========================================
  // ПЕЧАТАЕТ / TYPING
  // ========================================

  // Recording statuses are ephemeral; do not attach media data.
  void sendRecordingActivity(
    String to, {
    required String kind,
    required bool active,
  }) {
    final target = to.trim();
    if (target.isEmpty ||
        (kind != 'voice' && kind != 'video') ||
        !isAuthenticated ||
        currentUser == null ||
        currentUser!.trim().isEmpty) {
      return;
    }
    _send('chat_recording_activity', <String, dynamic>{
      'to': target,
      'kind': kind,
      'active': active,
    });
  }

  void sendTyping(String to, bool isTyping) {
    final target = to.trim();

    if (target.isEmpty) {
      return;
    }

    if (currentUser == null || currentUser!.isEmpty) {
      return;
    }

    _send('typing', {'to': target, 'isTyping': isTyping});
  }

  // ========================================
  // СООБЩЕНИЕ
  // ========================================

  String sendMessage(
    String to,
    String text, {
    Map<String, dynamic>? replyTo,
    String? forwardedFrom,
    String? forwardComment,
    Map<String, dynamic>? sharedContact,
    int autoDeleteAfterReadSeconds = 0,
    int autoDeleteUnreadSeconds = 0,
    String? enigmaInviteToken,
  }) {
    final target = to.trim();

    final messageText = text.trim();

    if (target.isEmpty || messageText.isEmpty) {
      return '';
    }

    final messageData = <String, dynamic>{
      'id': MessageIdGenerator.generate(),
      'from': currentUser ?? '',
      'to': target,
      'text': messageText,
      'time': DateTime.now().toIso8601String(),
      'autoDeleteAfterReadSeconds': autoDeleteAfterReadSeconds,
      'autoDeleteUnreadSeconds': autoDeleteUnreadSeconds,
    };

    if (enigmaInviteToken != null) {
      final token = enigmaInviteToken.trim().toLowerCase();
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(token)) return '';
      messageData['enigmaInviteToken'] = token;
    }

    if (replyTo != null) {
      final replyId = replyTo['id']?.toString().trim() ?? '';

      final replyFrom = replyTo['from']?.toString().trim() ?? '';

      final replyText = replyTo['text']?.toString().trim() ?? '';

      if (replyId.isNotEmpty && replyFrom.isNotEmpty && replyText.isNotEmpty) {
        messageData['replyTo'] = {
          'id': replyId,
          'from': replyFrom,
          'text': replyText,
        };
      }
    }

    final originalAuthor = forwardedFrom?.trim() ?? '';

    if (originalAuthor.isNotEmpty) {
      messageData['forwardedFrom'] = originalAuthor;
    }

    final comment = forwardComment?.trim() ?? '';

    if (comment.isNotEmpty) {
      messageData['forwardComment'] = comment;
    }

    if (sharedContact != null) {
      final username = sharedContact['username']?.toString().trim() ?? '';
      if (username.isNotEmpty) {
        messageData['sharedContact'] = Map<String, dynamic>.from(sharedContact);
      }
    }

    final user = currentUser?.trim() ?? '';
    if (user.isEmpty) return '';
    final connected = _isConnected && _channel != null;
    final protectWithE2ee = const E2eeDeliveryPolicy().requiresEncryption(
      isPrivateMessage: true,
    );
    if (protectWithE2ee) {
      messageData['requiresE2ee'] = true;
      messageData['e2ee'] = true;
    }
    if (user.isNotEmpty) {
      messageData['status'] = connected ? 'sending' : 'queued';
      messageData['isMe'] = true;
      StorageService.saveOutboxMessage(user, messageData);
      _notifyHandlers({
        'type': connected ? 'outbox_sending' : 'outbox_queued',
        'data': messageData,
      });
    }

    if (connected) {
      unawaited(_sendE2eeMessage(Map<String, dynamic>.from(messageData)));
    }
    return messageData['id'].toString();
  }

  /// Require protocol-v1 response on this exact account/socket before Trust
  /// creates or joins a link. Older public servers ignore this event.
  Future<bool> supportsTemporaryOwnerApproval() async {
    final scope = _temporaryScope();
    if (scope == null) return false;
    final random = Random.secure();
    final requestId = List<int>.generate(
      16,
      (_) => random.nextInt(256),
    ).map((part) => part.toRadixString(16).padLeft(2, '0')).join();
    final answer = Completer<bool>();
    void handler(Map<String, dynamic> message) {
      if (!_temporaryCurrent(scope) ||
          message['type'] != 'temporary_contact_capabilities')
        return;
      final raw = message['data'];
      if (raw is! Map) return;
      final data = Map<String, dynamic>.from(raw);
      if (data['requestId']?.toString() != requestId) return;
      if (!answer.isCompleted) {
        _enigmaV2VerifiedScope = TemporaryDeliveryProtocol.supportsV2(data)
            ? scope
            : null;
      }
      if (!answer.isCompleted) {
        answer.complete(
          data['approvalVersion'] == 1 && data['ownerApprovalRequired'] == true,
        );
      }
    }

    addMessageHandler(handler);
    try {
      if (!_send('temporary_contact_capabilities_get', <String, dynamic>{
        'requestId': requestId,
      }))
        return false;
      final supported = await answer.future.timeout(const Duration(seconds: 4));
      if (supported && _temporaryCurrent(scope)) {
        _temporaryApprovalVerifiedScope = scope;
        return true;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      removeMessageHandler(handler);
    }
  }

  /// Sends an anonymous ENIGMA invitation to a specific account.
  /// A successful return means only that the socket accepted the frame,
  /// not that the recipient received or accepted the invitation.
  /// Requests server-side revocation of an anonymous invitation.
  /// A true result confirms only that the WebSocket frame was queued.
  bool declineEnigmaDirectInvite(String token) {
    final scope = _temporaryScope();
    if (scope == null || !_temporaryCurrent(scope)) return false;
    final key = token.trim().toLowerCase();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) return false;
    return _send('enigma_direct_invite_decline', <String, dynamic>{
      'token': key,
    });
  }

  Future<bool> cancelEnigmaInvitation(String token) async {
    final scope = _temporaryScope();
    if (scope == null || !_temporaryCurrent(scope)) return false;
    final key = token.trim().toLowerCase();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) return false;
    final requestId =
        DateTime.now().microsecondsSinceEpoch.toString() +
        Random.secure().nextInt(1 << 32).toString();
    final reply = Completer<bool>();
    void handler(Map<String, dynamic> message) {
      if (!_temporaryCurrent(scope) ||
          message['type'] != 'enigma_invite_cancel_status')
        return;
      final data = message['data'];
      if (data is! Map || data['requestId'] != requestId || reply.isCompleted)
        return;
      reply.complete(data['ok'] == true && data['cancelled'] == true);
    }

    addMessageHandler(handler);
    try {
      if (!_send('enigma_invite_cancel', {
        'token': key,
        'requestId': requestId,
      }))
        return false;
      final confirmed = await reply.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!confirmed || !_temporaryCurrent(scope)) return false;
      await TemporaryRecoveryStore().removeV2Consent(
        scope.accountId,
        'owner_invite',
        key,
      );
      return _temporaryCurrent(scope);
    } catch (_) {
      return false;
    } finally {
      removeMessageHandler(handler);
    }
  }

  Future<Map<String, dynamic>?> lookupEnigmaNickname(String nickname) async {
    final scope = _temporaryScope();
    if (scope == null || !_temporaryCurrent(scope)) return null;
    final query = nickname.trim();
    if (query.isEmpty ||
        query.length > 128 ||
        query.contains(RegExp(r'[\x00-\x1f]')))
      return <String, dynamic>{'found': false};
    final requestId =
        DateTime.now().microsecondsSinceEpoch.toString() +
        '-' +
        Random.secure().nextInt(1 << 32).toString();
    final reply = Completer<Map<String, dynamic>>();
    void handler(Map<String, dynamic> message) {
      if (!_temporaryCurrent(scope) ||
          message['type'] != 'enigma_nickname_lookup_result')
        return;
      final raw = message['data'];
      if (raw is! Map) return;
      final data = Map<String, dynamic>.from(raw);
      if (data['requestId']?.toString() != requestId) return;
      if (data['found'] is! bool || reply.isCompleted) return;
      reply.complete(data);
    }

    addMessageHandler(handler);
    try {
      if (!_send('enigma_nickname_lookup', <String, dynamic>{
        'requestId': requestId,
        'nickname': query,
      }))
        return null;
      final data = await reply.future.timeout(const Duration(seconds: 8));
      if (!_temporaryCurrent(scope)) return null;
      if (data['found'] == true) {
        final found = data['nickname']?.toString() ?? '';
        if (found.toLowerCase() != query.toLowerCase()) return null;
      }
      return data;
    } catch (_) {
      return null;
    } finally {
      removeMessageHandler(handler);
    }
  }

  Future<Map<String, dynamic>?> sendEnigmaDirectInvite({
    required String recipient,
    required String token,
  }) async {
    final scope = _temporaryScope();
    if (scope == null || !_temporaryCurrent(scope)) return null;
    final to = recipient.trim();
    final key = token.trim().toLowerCase();
    if (to.isEmpty ||
        to.length > 128 ||
        to.contains(RegExp(r'[\x00-\x1f]')) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(key) ||
        to.toLowerCase() == (currentUser?.trim().toLowerCase() ?? '')) {
      return null;
    }
    final requestId =
        DateTime.now().microsecondsSinceEpoch.toString() +
        Random.secure().nextInt(1 << 32).toString();
    final reply = Completer<Map<String, dynamic>?>();
    void handler(Map<String, dynamic> message) {
      if (!_temporaryCurrent(scope) ||
          message['type'] != 'enigma_direct_invite_status')
        return;
      final raw = message['data'];
      if (raw is! Map) return;
      final data = Map<String, dynamic>.from(raw);
      if (data['requestId']?.toString() != requestId) return;
      if (data['processed'] != true) return;
      final accepted = data['accepted'];
      if (accepted is bool && !reply.isCompleted) reply.complete(data);
    }

    addMessageHandler(handler);
    try {
      if (!_send('enigma_direct_invite', <String, dynamic>{
        'requestId': requestId,
        'to': to,
        'token': key,
      }))
        return null;
      final result = await reply.future.timeout(const Duration(seconds: 8));
      if (!_temporaryCurrent(scope)) return null;
      return result;
    } catch (_) {
      return null;
    } finally {
      removeMessageHandler(handler);
    }
  }

  Future<Map<String, dynamic>?> createTemporaryContact({
    int durationMinutes = 60,
    int deliveryVersion = 0,
    int deliveryProtocolVersion = 1,
    int inviteDurationMinutes = 1440,
    int? chatDurationMinutes = 60,
    bool allowMessages = true,
    bool allowCalls = false,
    bool allowFiles = false,
  }) async {
    if (!TemporaryDeliveryProtocol.canRequestMode(
      deliveryVersion,
      clientReady: _temporaryQueueClientReady,
    ))
      return null;
    final v2 = deliveryProtocolVersion == 2;
    if (deliveryProtocolVersion != 1 && !v2) return null;
    if (v2 &&
        (!_enigmaV2ClientReady ||
            !_temporaryQueueClientReady ||
            deliveryVersion != 1 ||
            !allowMessages ||
            allowCalls ||
            allowFiles ||
            !const <int>[
              60,
              1440,
              10080,
              43200,
            ].contains(inviteDurationMinutes) ||
            !const <int?>[
              15,
              60,
              1440,
              43200,
              null,
            ].contains(chatDurationMinutes)))
      return null;
    final scope = _temporaryScope();
    if (scope == null) return null;
    if (!await supportsTemporaryOwnerApproval() || !_temporaryCurrent(scope)) {
      return <String, dynamic>{
        'success': false,
        'reason': 'Сервер ещё не поддерживает подтверждение входа',
      };
    }
    if (v2) {
      final verified = _enigmaV2VerifiedScope;
      if (verified == null || !_temporaryCurrent(verified)) return null;
    }
    final requestId =
        '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
    final response = Completer<Map<String, dynamic>>();
    void handler(Map<String, dynamic> message) {
      if (!_temporaryCurrent(scope) ||
          message['type'] != 'temporary_contact_created')
        return;
      final raw = message['data'];
      if (raw is! Map) return;
      final data = Map<String, dynamic>.from(raw);
      if (data['requestId']?.toString() != requestId) return;
      if (!response.isCompleted) response.complete(data);
    }

    addMessageHandler(handler);
    try {
      if (!_send('temporary_contact_create', <String, dynamic>{
        'requestId': requestId,
        'approvalVersion': 1,
        'deliveryVersion': deliveryVersion,
        'durationMinutes': v2 ? inviteDurationMinutes : durationMinutes,
        if (v2) 'asyncVersion': 1,
        if (v2) 'deliveryProtocolVersion': 2,
        if (v2) 'inviteDurationMinutes': inviteDurationMinutes,
        if (v2) 'chatDurationMinutes': chatDurationMinutes,
        'allowMessages': allowMessages,
        'allowCalls': allowCalls,
        'allowFiles': allowFiles,
      }))
        return null;
      final result = await response.future.timeout(const Duration(seconds: 10));
      if (!_temporaryCurrent(scope)) return null;
      if (result['success'] == true &&
          (result['approvalVersion'] != 1 ||
              result['ownerApprovalRequired'] != true ||
              !(v2
                  ? TemporaryDeliveryProtocol.confirmsV2Invitation(
                      result,
                      clientReady: _enigmaV2Negotiated,
                    )
                  : TemporaryDeliveryProtocol.confirmsRequestedMode(
                      result,
                      deliveryVersion,
                      clientReady: _temporaryQueueClientReady,
                    )))) {
        return <String, dynamic>{
          'success': false,
          'reason': 'Сервер не подтвердил безопасный протокол ссылки',
        };
      }
      if (result['success'] == true &&
          v2 &&
          (result['asyncVersion'] != 1 ||
              result['deliveryProtocolVersion'] != 2 ||
              result['inviteDurationMinutes'] != inviteDurationMinutes ||
              !result.containsKey('chatDurationMinutes') ||
              result['chatDurationMinutes'] != chatDurationMinutes)) {
        return <String, dynamic>{
          'success': false,
          'code': 'v2_invitation_not_confirmed',
        };
      }
      if (result['success'] == true &&
          !v2 &&
          result['deliveryProtocolVersion'] == 2) {
        return <String, dynamic>{
          'success': false,
          'code': 'delivery_mode_mismatch',
        };
      }
      return result;
    } catch (_) {
      return null;
    } finally {
      removeMessageHandler(handler);
    }
  }

  /// Trust 662E: a legacy production server does not support this endpoint.
  /// A timeout or malformed response MUST NOT revive a locally saved chat.
  /// No sessions are registered here; caller must cross-check secure metadata.
  Future<bool> confirmsTemporaryQueueRevocation(
    String id,
    String accountId,
  ) async {
    final scope = _temporaryScope();
    if (!_temporaryQueueClientReady ||
        scope == null ||
        scope.accountId != accountId ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id))
      return false;
    final random = Random.secure();
    final requestId = List<int>.generate(
      16,
      (_) => random.nextInt(256),
    ).map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    final response = Completer<bool>();
    void handler(Map<String, dynamic> event) {
      if (!_temporaryCurrent(scope) ||
          event['type'] != 'temporary_contact_revocation_status_v1')
        return;
      final raw = event['data'];
      if (raw is! Map ||
          raw['requestId'] != requestId ||
          raw['sessionId'] != id)
        return;
      if (!response.isCompleted) response.complete(raw['revoked'] == true);
    }

    addMessageHandler(handler);
    try {
      if (!_send('temporary_contact_revocation_get_v1', {
        'requestId': requestId,
        'sessionId': id,
      }))
        return false;
      final revoked = await response.future.timeout(const Duration(seconds: 6));
      if (!revoked || !_temporaryCurrent(scope)) return false;
      _temporaryUncertainSessions.add(id);
      await _purgeEndedTemporaryQueue(id, scope);
      return _temporaryCurrent(scope);
    } catch (_) {
      return false;
    } finally {
      removeMessageHandler(handler);
    }
  }

  Future<List<Map<String, dynamic>>?> fetchConfirmedTemporarySessions({
    bool includeV2 = false,
  }) async {
    final scope = _temporaryScope();
    if (scope == null ||
        !await supportsTemporaryOwnerApproval() ||
        !_temporaryCurrent(scope))
      return null;
    if (includeV2) {
      if (!_enigmaV2ClientReady || !_temporaryQueueClientReady) return null;
      if (!await supportsTemporaryOwnerApproval() || !_temporaryCurrent(scope))
        return null;
      final verified = _enigmaV2VerifiedScope;
      if (verified == null || !_temporaryCurrent(verified)) return null;
    }
    final random = Random.secure();
    final requestId = List<int>.generate(
      16,
      (_) => random.nextInt(256),
    ).map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    final response = Completer<List<Map<String, dynamic>>?>();
    void handler(Map<String, dynamic> event) {
      if (!_temporaryCurrent(scope) ||
          event['type'] != 'temporary_contact_sessions_list')
        return;
      final raw = event['data'];
      if (raw is! Map || raw['requestId'] != requestId) return;
      if (raw['success'] != true ||
          raw['sessions'] is! List ||
          (raw['sessions'] as List).length > 100) {
        if (!response.isCompleted) response.complete(null);
        return;
      }
      final result = <Map<String, dynamic>>[];
      final seen = <String>{};
      for (final entry in raw['sessions'] as List) {
        if (entry is! Map) {
          if (!response.isCompleted) response.complete(null);
          return;
        }
        final session = Map<String, dynamic>.from(entry);
        if (session['deliveryProtocolVersion'] == 2) {
          final id = session['sessionId'];
          final lifetime = EnigmaSessionLifetime.fromServer(
            session,
            DateTime.now().toUtc(),
          );
          if (!includeV2 ||
              !TemporaryDeliveryProtocol.admitsV2Session({
                ...session,
                'success': true,
              }, clientReady: _enigmaV2ClientReady) ||
              lifetime == null ||
              id is! String ||
              !seen.add(id)) {
            if (!response.isCompleted) response.complete(null);
            return;
          }
          result.add(session);
          continue;
        }
        if (session.containsKey('deliveryProtocolVersion') &&
            session['deliveryProtocolVersion'] != 1) {
          if (!response.isCompleted) response.complete(null);
          return;
        }
        final id = session['sessionId']?.toString() ?? '';
        final role = session['role']?.toString() ?? '';
        final expiry = DateTime.tryParse(
          session['expiresAt']?.toString() ?? '',
        );
        if (!(TemporaryDeliveryProtocol.admitsLegacySession(session) ||
                (_temporaryQueueClientReady &&
                    session['deliveryVersion'] is int &&
                    session['deliveryVersion'] == 1 &&
                    session['allowMessages'] == true)) ||
            !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
            (role != 'owner' && role != 'guest') ||
            expiry == null ||
            !expiry.isAfter(DateTime.now()) ||
            !seen.add(id)) {
          if (!response.isCompleted) response.complete(null);
          return;
        }
        result.add(session);
      }
      if (!response.isCompleted) response.complete(result);
    }

    addMessageHandler(handler);
    try {
      if (!_send('temporary_contact_sessions_get', {
        'requestId': requestId,
        if (_temporaryQueueClientReady) 'deliveryVersion': 1,
        if (includeV2) 'asyncVersion': 1,
        if (includeV2) 'deliveryProtocolVersion': 2,
      })) {
        return null;
      }
      final result = await response.future.timeout(const Duration(seconds: 6));
      return _temporaryCurrent(scope) ? result : null;
    } catch (_) {
      return null;
    } finally {
      removeMessageHandler(handler);
    }
  }

  /// Called only for sessions matched against encrypted local account metadata
  /// AND a fresh authenticated server listing. Restore scoped Signal identity
  /// and publish the bundle before exposing it to the in-memory chat list.
  /// Publishing a bundle does not prove a peer ratchet is ready to send.
  Future<TemporaryRecoveryEntry?> bootstrapConfirmedEnigmaV2(
    String sessionId,
  ) async {
    final scope = _temporaryScope();
    if (scope == null ||
        !_enigmaV2ClientReady ||
        !_temporaryQueueClientReady ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId))
      return null;
    bool current() =>
        _temporaryCurrent(scope) &&
        !_temporaryUncertainSessions.contains(sessionId);
    try {
      final sessions = await fetchConfirmedTemporarySessions(includeV2: true);
      if (sessions == null || !current() || !_enigmaV2Negotiated) return null;
      final matches = sessions
          .where(
            (row) =>
                row['sessionId'] == sessionId &&
                row['deliveryProtocolVersion'] == 2,
          )
          .toList();
      if (matches.length != 1 ||
          _enigmaV2Keys.containsKey(sessionId) ||
          _temporaryQueueKeys.containsKey(sessionId) ||
          _temporaryRoles.containsKey(sessionId))
        return null;
      final entry = await TemporaryRecoveryStore().claimConfirmedV2(
        accountId: scope.accountId,
        confirmed: matches.single,
        isCurrent: current,
      );
      if (entry == null || !current()) return null;
      final local = temp_e2ee.TemporarySignalE2eeService.identityForSession(
        sessionId,
        entry.role,
      );
      final identity =
          temp_e2ee.TemporarySignalE2eeService.storageIdentityForLocalIdentity(
            scope.accountId,
            local,
          );
      const storage = FlutterSecureStorage();
      final tx = TemporaryReceiveTransaction(
        scope: identity,
        read: (key) => storage.read(key: key),
        write: (key, value) => storage.write(key: key, value: value),
      );
      final service = _temporaryService(sessionId, entry.role, scope);
      if (!current()) return null;
      await service.createStagedPublicBundle(
        sessionId: sessionId,
        role: entry.role,
        transaction: tx,
      );
      if (!current() || !entry.validAt(DateTime.now().toUtc())) return null;
      return current() ? entry : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> reconcileConfirmedEnigmaV2() async {
    final scope = _temporaryScope();
    if (scope == null || !_enigmaV2ClientReady || !_temporaryQueueClientReady)
      return;
    try {
      final sessions = await fetchConfirmedTemporarySessions(includeV2: true);
      if (sessions == null || !_temporaryCurrent(scope)) return;
      final store = TemporaryRecoveryStore();
      final local = await store.read(scope.accountId);
      final consent = await store.readV2Consent(scope.accountId);
      if (!_temporaryCurrent(scope)) return;
      for (final row in sessions) {
        if (!_temporaryCurrent(scope)) return;
        if (row['deliveryProtocolVersion'] != 2) continue;
        final id = row['sessionId'];
        if (id is! String ||
            _temporaryUncertainSessions.contains(id) ||
            _enigmaV2Keys.containsKey(id) ||
            _temporaryQueueKeys.containsKey(id) ||
            _temporaryRoles.containsKey(id))
          continue;
        if (local.any((entry) => entry.sessionId == id)) continue;
        if (!consent.any(
          (entry) =>
              entry['role'] == row['role'] && entry['id'] == row['consentId'],
        ))
          continue;
        _notifyHandlers({
          'type': 'enigma_v2_activation_required',
          'data': Map<String, dynamic>.from(row),
        });
      }
    } catch (_) {
      return;
    }
  }

  Future<bool> activateNewlyBootstrappedEnigmaV2({
    required String sessionId,
    required void Function(Map<String, dynamic>) onMessage,
  }) async {
    final scope = _temporaryScope();
    if (scope == null) return false;
    final entry = await bootstrapConfirmedEnigmaV2(sessionId);
    if (entry == null || !_temporaryCurrent(scope)) return false;
    final local = temp_e2ee.TemporarySignalE2eeService.identityForSession(
      sessionId,
      entry.role,
    );
    final identity =
        temp_e2ee.TemporarySignalE2eeService.storageIdentityForLocalIdentity(
          scope.accountId,
          local,
        );
    const storage = FlutterSecureStorage();
    final tx = TemporaryReceiveTransaction(
      scope: identity,
      read: (key) => storage.read(key: key),
      write: (key, value) => storage.write(key: key, value: value),
    );
    bool current() =>
        _temporaryCurrent(scope) &&
        entry.validAt(DateTime.now().toUtc()) &&
        !_temporaryUncertainSessions.contains(sessionId);
    void detach() {
      if (!identical(_enigmaV2Keys[sessionId]?.transaction, tx)) return;
      _enigmaV2Routes.remove(sessionId);
      _enigmaV2Keys.remove(sessionId);
      _enigmaV2Senders.remove(sessionId);
      _enigmaV2Resumers.remove(sessionId);
      _temporaryQueueExpiryTimers.remove(sessionId)?.cancel();
    }

    try {
      final sessions = await fetchConfirmedTemporarySessions(includeV2: true);
      if (sessions == null || !current()) return false;
      final confirmed = TemporaryRecoveryCodec.confirmedV2(
        [entry],
        sessions,
        DateTime.now().toUtc(),
      );
      if (confirmed.length != 1) return false;
      if (!bindEnigmaV2Transport(
        sessionId: sessionId,
        role: entry.role,
        expiresAt: entry.actualExpiry,
        unlimited: entry.unlimited,
        transaction: tx,
        sessionCurrent: current,
        onMessage: onMessage,
      ))
        return false;
      if (!await _prepareTemporaryE2ee(sessionId, entry.role) || !current()) {
        detach();
        return false;
      }
      await resumeBoundEnigmaV2(sessionId);
      if (!current()) {
        detach();
        return false;
      }
      return true;
    } catch (_) {
      detach();
      return false;
    }
  }

  Future<bool> activateConfirmedEnigmaV2({
    required String sessionId,
    required String role,
    required bool Function() localConsentCurrent,
    required void Function(Map<String, dynamic>) onMessage,
  }) async {
    if (!_enigmaV2ClientReady ||
        !_temporaryQueueClientReady ||
        !localConsentCurrent())
      return false;
    final scope = _temporaryScope();
    if (scope == null ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId) ||
        (role != 'owner' && role != 'guest') ||
        _temporaryUncertainSessions.contains(sessionId))
      return false;
    final sessions = await fetchConfirmedTemporarySessions(includeV2: true);
    if (sessions == null || !_temporaryCurrent(scope) || !localConsentCurrent())
      return false;
    final matches = sessions
        .where(
          (s) =>
              s['sessionId'] == sessionId &&
              s['role'] == role &&
              s['deliveryProtocolVersion'] == 2,
        )
        .toList();
    if (matches.length != 1) return false;
    final lifetime = EnigmaSessionLifetime.fromServer(
      matches.single,
      DateTime.now().toUtc(),
    );
    if (lifetime == null) return false;
    final existing = _enigmaV2Keys[sessionId];
    if (existing != null) return existing.role == role && existing.current();
    final identity = temp_e2ee.TemporarySignalE2eeService.identityForSession(
      sessionId,
      role,
    );
    final storageIdentity =
        temp_e2ee.TemporarySignalE2eeService.storageIdentityForLocalIdentity(
          scope.accountId,
          identity,
        );
    const storage = FlutterSecureStorage();
    final transaction = TemporaryReceiveTransaction(
      scope: storageIdentity,
      read: (key) => storage.read(key: key),
      write: (key, value) => storage.write(key: key, value: value),
    );
    bool allowed() =>
        _temporaryCurrent(scope) &&
        localConsentCurrent() &&
        lifetime.isActiveAt(DateTime.now().toUtc()) &&
        !_temporaryUncertainSessions.contains(sessionId);
    void detach() {
      final keys = _enigmaV2Keys[sessionId];
      if (keys == null || !identical(keys.transaction, transaction)) return;
      _enigmaV2Routes.remove(sessionId);
      _enigmaV2Senders.remove(sessionId);
      _enigmaV2Resumers.remove(sessionId);
      _enigmaV2Keys.remove(sessionId);
      _temporaryQueueExpiryTimers.remove(sessionId)?.cancel();
    }

    try {
      final service = _temporaryService(sessionId, role, scope);
      if (!await service.hasExistingStagedRecoveryState(
            sessionId: sessionId,
            role: role,
            transaction: transaction,
          ) ||
          !allowed())
        return false;
      if (!bindEnigmaV2Transport(
        sessionId: sessionId,
        role: role,
        expiresAt: lifetime.expiresAt,
        unlimited: lifetime.unlimited,
        transaction: transaction,
        sessionCurrent: allowed,
        onMessage: onMessage,
      ))
        return false;
      if (!await _prepareTemporaryE2ee(sessionId, role) || !allowed()) {
        detach();
        return false;
      }
      await resumeBoundEnigmaV2(sessionId);
      if (!allowed()) {
        detach();
        return false;
      }
      return true;
    } catch (_) {
      detach();
      return false;
    }
  }

  Future<bool> activateConfirmedTemporaryOwner(
    String sessionId, {
    int deliveryVersion = 0,
  }) async {
    if (!TemporaryDeliveryProtocol.canRequestMode(
      deliveryVersion,
      clientReady: _temporaryQueueClientReady,
    ))
      return false;
    final scope = _temporaryScope();
    final id = sessionId.trim().toLowerCase();
    if (scope == null ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
        _temporaryUncertainSessions.contains(id))
      return false;
    // Verify fresh server authority in this method too: never accept a
    // caller-supplied local record or a stale UI list by itself.
    final sessions = await fetchConfirmedTemporarySessions();
    if (sessions == null ||
        !_temporaryCurrent(scope) ||
        !sessions.any(
          (s) =>
              s['sessionId'] == id &&
              s['role'] == 'owner' &&
              TemporaryDeliveryProtocol.confirmsRequestedMode(
                {...s, 'success': true},
                deliveryVersion,
                clientReady: _temporaryQueueClientReady,
              ),
        )) {
      return false;
    }
    if (deliveryVersion == 1) {
      final record = sessions.firstWhere((s) => s['sessionId'] == id);
      return _installTemporaryQueueReceiver(
        {...record, 'success': true},
        scope,
        recovering: true,
      );
    }
    if (_temporaryQueueKeys.containsKey(id)) return false;
    if (_temporaryRoles.containsKey(id) && _temporaryRoles[id] != 'owner') {
      return false;
    }
    // Never generate a replacement Signal identity during owner recovery.
    // Check persisted local identity and peer ratchet before _prepareTemporaryE2ee,
    // which otherwise calls ensureIdentity() and can create new key material.
    try {
      final recoveryService = _temporaryService(id, 'owner', scope);
      final persisted = await recoveryService.hasExistingRecoveryState(
        id,
        'owner',
      );
      if (!persisted || !_temporaryCurrent(scope)) return false;
    } catch (_) {
      return false;
    }
    _temporaryRoles[id] = 'owner';
    final published = await _prepareTemporaryE2ee(id, 'owner');
    if (!published || !_temporaryCurrent(scope)) {
      if (_temporaryCurrent(scope)) _temporaryRoles.remove(id);
      return false;
    }
    return true;
  }

  /// Read-only check: never create a new Signal identity while restoring a
  /// previously approved guest on a fresh authenticated connection.
  Future<bool> hasPersistedTemporaryGuestRecoveryState(
    String sessionId, {
    int deliveryVersion = 0,
  }) async {
    if (!TemporaryDeliveryProtocol.canRequestMode(
      deliveryVersion,
      clientReady: _temporaryQueueClientReady,
    ))
      return false;
    final scope = _temporaryScope();
    final id = sessionId.trim().toLowerCase();
    if (scope == null ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
        _temporaryUncertainSessions.contains(id))
      return false;
    try {
      final service = _temporaryService(id, 'guest', scope);
      final bool hasState;
      if (deliveryVersion == 1) {
        final identity = temp_e2ee
            .TemporarySignalE2eeService.identityForSession(id, 'guest');
        final storageIdentity =
            temp_e2ee
                .TemporarySignalE2eeService.storageIdentityForLocalIdentity(
              scope.accountId,
              identity,
            );
        const storage = FlutterSecureStorage();
        final transaction = TemporaryReceiveTransaction(
          scope: storageIdentity,
          read: (key) => storage.read(key: key),
          write: (key, value) => storage.write(key: key, value: value),
        );
        hasState = await service.hasExistingStagedRecoveryState(
          sessionId: id,
          role: 'guest',
          transaction: transaction,
        );
      } else {
        hasState = await service.hasExistingRecoveryState(id, 'guest');
      }
      return hasState && _temporaryCurrent(scope);
    } catch (_) {
      return false;
    }
  }

  /// Trust 662E: only an affirmative server result means the session ended.
  /// A local UI must never call this 'ended' on timeout or on an old server.
  Future<bool> endConfirmedTemporarySession(String sessionId) async {
    final scope = _temporaryScope();
    final id = sessionId.trim().toLowerCase();
    if (scope == null ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
        !await supportsTemporaryOwnerApproval() ||
        !_temporaryCurrent(scope)) {
      return false;
    }
    final random = Random.secure();
    final requestId = List<int>.generate(
      16,
      (_) => random.nextInt(256),
    ).map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    final response = Completer<bool>();
    void handler(Map<String, dynamic> event) {
      if (!_temporaryCurrent(scope) ||
          event['type'] != 'temporary_contact_end_result')
        return;
      final raw = event['data'];
      if (raw is! Map ||
          raw['requestId'] != requestId ||
          raw['sessionId'] != id)
        return;
      if (!response.isCompleted) response.complete(raw['success'] == true);
    }

    addMessageHandler(handler);
    try {
      if (!_send('temporary_contact_end', {
        'requestId': requestId,
        'sessionId': id,
      }))
        return false;
      final ended = await response.future.timeout(const Duration(seconds: 8));
      if (!_temporaryCurrent(scope) || !ended) return false;
      _temporaryRoles.remove(id);
      await _purgeEndedTemporaryQueue(id, scope);
      if (!_temporaryCurrent(scope)) return false;
      _temporaryE2eeServices.remove(id);
      return true;
    } catch (_) {
      return false;
    } finally {
      removeMessageHandler(handler);
    }
  }

  /// Re-fetch approvals missed while the temporary invitation screen was closed.
  /// The server binds results to this authenticated owner socket.
  bool _enigmaResolveBusy = false;

  Future<Map<String, dynamic>?> resolveEnigmaInvitation(String token) async {
    final scope = _temporaryScope();
    if (scope == null ||
        _enigmaResolveBusy ||
        !_enigmaV2ClientReady ||
        !_temporaryQueueClientReady ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(token))
      return null;
    _enigmaResolveBusy = true;
    final response = Completer<Map<String, dynamic>?>();
    void receive(Map<String, dynamic> event) {
      if (response.isCompleted ||
          !_temporaryCurrent(scope) ||
          event['type'] != 'temporary_contact_resolved')
        return;
      final raw = event['data'];
      if (raw is! Map || raw['token'] != token || raw['success'] != true)
        return;
      response.complete(Map<String, dynamic>.from(raw));
    }

    try {
      if (!await supportsTemporaryOwnerApproval() || !_temporaryCurrent(scope))
        return null;
      addMessageHandler(receive);
      if (!_send('temporary_contact_resolve', {'token': token})) return null;
      final result = await response.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => null,
      );
      if (result == null ||
          !_temporaryCurrent(scope) ||
          result['allowMessages'] != true)
        return null;
      final protocol = result['deliveryProtocolVersion'] ?? 1;
      if (protocol != 1 && protocol != 2) return null;
      if (protocol == 2 &&
          (!_enigmaV2Negotiated ||
              result['asyncVersion'] != 1 ||
              result['deliveryVersion'] != 1 ||
              result['allowCalls'] != false ||
              result['allowFiles'] != false))
        return null;
      if (protocol == 1 && result['asyncVersion'] != null) return null;
      final expiry = DateTime.tryParse(
        result[protocol == 2 ? 'inviteExpiresAt' : 'expiresAt']?.toString() ??
            '',
      );
      if (expiry == null || !expiry.isAfter(DateTime.now().toUtc()))
        return null;
      return result;
    } catch (_) {
      return null;
    } finally {
      removeMessageHandler(receive);
      _enigmaResolveBusy = false;
    }
  }

  Future<bool> joinEnigmaV2WithConsent({
    required String token,
    required DateTime inviteExpiresAt,
    String? localAlias,
  }) async {
    final scope = _temporaryScope();
    if (scope == null ||
        !_enigmaV2ClientReady ||
        !_temporaryQueueClientReady ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(token))
      return false;
    bool current() => _temporaryCurrent(scope);
    try {
      if (!await supportsTemporaryOwnerApproval() ||
          !current() ||
          !_enigmaV2Negotiated)
        return false;
      await TemporaryRecoveryStore().saveV2Consent(
        accountId: scope.accountId,
        role: 'guest',
        id: token,
        expiresAt: inviteExpiresAt,
        localAlias: localAlias,
        isCurrent: current,
      );
      if (!current() ||
          !_enigmaV2Negotiated ||
          !inviteExpiresAt.isAfter(DateTime.now().toUtc()))
        return false;
      return joinTemporaryContact(
        token,
        deliveryVersion: 1,
        deliveryProtocolVersion: 2,
      );
    } catch (_) {
      return false;
    }
  }

  Future<bool> decideEnigmaV2WithConsent({
    required String requestId,
    required bool approved,
    required DateTime inviteExpiresAt,
    String? localAlias,
    String? ownerInviteToken,
  }) async {
    final scope = _temporaryScope();
    if (scope == null ||
        !_enigmaV2ClientReady ||
        !_temporaryQueueClientReady ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(requestId))
      return false;
    bool current() => _temporaryCurrent(scope);
    try {
      if (!await supportsTemporaryOwnerApproval() ||
          !current() ||
          !_enigmaV2Negotiated)
        return false;
      final store = TemporaryRecoveryStore();
      if (approved) {
        await store.saveV2Consent(
          accountId: scope.accountId,
          role: 'owner',
          id: requestId,
          expiresAt: inviteExpiresAt,
          localAlias: localAlias,
          ownerInviteToken: ownerInviteToken,
          isCurrent: current,
        );
      } else {
        await store.removeV2Consent(scope.accountId, 'owner', requestId);
      }
      if (!current() || !_enigmaV2Negotiated) return false;
      if (approved && !inviteExpiresAt.isAfter(DateTime.now().toUtc()))
        return false;
      return decideTemporaryContactJoin(
        requestId,
        approved,
        deliveryVersion: 1,
        deliveryProtocolVersion: 2,
      );
    } catch (_) {
      return false;
    }
  }

  bool get _enigmaV2Negotiated {
    final verified = _enigmaV2VerifiedScope;
    return _enigmaV2ClientReady &&
        _temporaryQueueClientReady &&
        verified != null &&
        _temporaryCurrent(verified);
  }

  bool requestPendingTemporaryJoins({bool includeV2 = false}) {
    if (includeV2 && !_enigmaV2Negotiated) return false;
    if (_temporaryScope() == null) return false;
    return _send('temporary_contact_pending_get', <String, dynamic>{
      if (includeV2) 'asyncVersion': 1,
      if (includeV2) 'deliveryProtocolVersion': 2,
    });
  }

  bool decideTemporaryContactJoin(
    String requestId,
    bool approved, {
    int deliveryVersion = 0,
    int deliveryProtocolVersion = 1,
  }) {
    final v2 = deliveryProtocolVersion == 2;
    if (deliveryProtocolVersion != 1 && !v2) return false;
    if (v2 &&
        (!_enigmaV2ClientReady ||
            !_temporaryQueueClientReady ||
            deliveryVersion != 1))
      return false;
    if (!TemporaryDeliveryProtocol.canRequestMode(
      deliveryVersion,
      clientReady: _temporaryQueueClientReady,
    ))
      return false;
    if (_temporaryScope() == null) return false;
    final id = requestId.trim().toLowerCase();
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) return false;
    if (v2 && !_enigmaV2Negotiated) return false;
    return _send('temporary_contact_join_decision', <String, dynamic>{
      'requestId': id,
      'approved': approved,
      'deliveryVersion': deliveryVersion,
      if (v2) 'asyncVersion': 1,
      if (v2) 'deliveryProtocolVersion': 2,
    });
  }

  Future<bool> joinTemporaryContactSecurely(
    String token, {
    int deliveryVersion = 0,
    int deliveryProtocolVersion = 1,
  }) async {
    final v2 = deliveryProtocolVersion == 2;
    if (deliveryProtocolVersion != 1 && !v2) return false;
    if (v2 &&
        (!_enigmaV2ClientReady ||
            !_temporaryQueueClientReady ||
            deliveryVersion != 1))
      return false;
    if (!TemporaryDeliveryProtocol.canRequestMode(
      deliveryVersion,
      clientReady: _temporaryQueueClientReady,
    ))
      return false;
    final scope = _temporaryScope();
    if (scope == null) return false;
    if (!await supportsTemporaryOwnerApproval() || !_temporaryCurrent(scope)) {
      return false;
    }
    if (v2 && !_enigmaV2Negotiated) return false;
    return joinTemporaryContact(
      token,
      deliveryVersion: deliveryVersion,
      deliveryProtocolVersion: deliveryProtocolVersion,
    );
  }

  // Retained for callers that explicitly probed this same live socket.
  // Never send an unchecked join to a legacy auto-accepting server.
  bool joinTemporaryContact(
    String token, {
    int deliveryVersion = 0,
    int deliveryProtocolVersion = 1,
  }) {
    final v2 = deliveryProtocolVersion == 2;
    if (deliveryProtocolVersion != 1 && !v2) return false;
    if (v2 &&
        (!_enigmaV2ClientReady ||
            !_temporaryQueueClientReady ||
            deliveryVersion != 1))
      return false;
    if (!TemporaryDeliveryProtocol.canRequestMode(
      deliveryVersion,
      clientReady: _temporaryQueueClientReady,
    ))
      return false;
    final scope = _temporaryScope();
    if (scope == null ||
        _temporaryApprovalVerifiedScope != scope ||
        !_temporaryCurrent(scope))
      return false;
    final value = token.trim().toLowerCase();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(value)) return false;
    if (v2 && !_enigmaV2Negotiated) return false;
    return _send('temporary_contact_join', {
      'token': value,
      'approvalVersion': 1,
      'deliveryVersion': deliveryVersion,
      if (v2) 'asyncVersion': 1,
      if (v2) 'deliveryProtocolVersion': 2,
    });
  }

  String enigmaSendDiagnostic = 'E00';

  Future<bool> sendTemporaryEncryptedMessage({
    required String sessionId,
    required String role,
    required String text,
    String? messageId,
  }) async {
    enigmaSendDiagnostic = 'E00';
    bool fail(String code) {
      enigmaSendDiagnostic = code;
      return false;
    }

    final scope = _temporaryScope();
    if (scope == null) return fail('E01');
    final id = sessionId.trim().toLowerCase();
    final normalizedRole = role.trim().toLowerCase();
    final messageText = text.trim();
    if (messageText.isEmpty) return false;
    final v2 = _enigmaV2Keys[id];
    if (v2 != null) {
      if (v2.role != normalizedRole || !v2.current()) return fail('E02');
      final mid = messageId?.trim();
      if (mid == null || !RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(mid))
        return fail('E03');
      try {
        if (!v2.current()) return fail('E02');
        final deadline = Stopwatch()..start();
        while (v2.current()) {
          final pending = await v2.transaction.pendingOutgoingReceipts();
          if (pending.isEmpty) break;
          var sameMessage = false;
          for (final raw in pending.values) {
            final saved = jsonDecode(raw);
            if (saved is! Map || saved['payload'] is! Map) return fail('E05');
            final payload = saved['payload'] as Map;
            if (payload['messageId'] == mid) {
              if (payload['text'] != messageText) return fail('E05');
              sameMessage = true;
            }
          }
          if (sameMessage) break;
          if (deadline.elapsed >= const Duration(seconds: 8))
            return fail('E04');
          await resumeBoundEnigmaV2(id);
          await Future<void>.delayed(const Duration(milliseconds: 450));
        }
        if (!v2.current()) return fail('E02');
        final receipts = await v2.transaction.pendingOutgoingReceipts();
        var time = DateTime.now().toUtc().toIso8601String();
        for (final raw in receipts.values) {
          final saved = jsonDecode(raw);
          if (saved is! Map || saved['payload'] is! Map) return fail('E05');
          final payload = saved['payload'] as Map;
          if (payload['messageId'] == mid) {
            if (payload['text'] != messageText || payload['time'] is! String)
              return fail('E05');
            time = payload['time'] as String;
          }
        }
        if (!v2.current()) return fail('E02');
        try {
          return await sendBoundEnigmaV2(id, mid, time, messageText)
              ? true
              : fail('E07');
        } on temp_e2ee.E2eeSessionMissing {
          if (!v2.current()) return fail('E02');
          await _requestTemporaryE2eeBundle(id, normalizedRole);
          if (!v2.current()) return fail('E02');
          return await sendBoundEnigmaV2(id, mid, time, messageText)
              ? true
              : fail('E07');
        }
      } catch (e) {
        return fail('E06-' + e.runtimeType.toString());
      }
    }
    if (_temporaryQueueKeys.containsKey(id)) {
      return _sendTemporaryQueued(
        id,
        normalizedRole,
        messageText,
        messageId,
        scope,
      );
    }
    if (_temporaryRoles[id] != normalizedRole) return fail('E08');
    try {
      final localId = temp_e2ee.TemporarySignalE2eeService.identityForSession(
        id,
        normalizedRole,
      );
      final peerId =
          temp_e2ee.TemporarySignalE2eeService.peerIdentityForSession(
            id,
            normalizedRole,
          );
      final service = _temporaryService(id, normalizedRole, scope);
      await service.initializeForIdentity(localId);
      if (!_temporaryCurrent(scope)) return false;
      final outgoingMessageId = messageId?.trim().isNotEmpty == true
          ? messageId!.trim()
          : DateTime.now().microsecondsSinceEpoch.toString();
      final sentAt = DateTime.now().toUtc().toIso8601String();
      final payload = <String, dynamic>{
        'sessionId': id,
        'messageId': outgoingMessageId,
        'time': sentAt,
        'text': messageText,
      };
      Map<String, dynamic> encrypted;
      try {
        encrypted = await service.encrypt(peerId, payload);
      } on temp_e2ee.E2eeSessionMissing {
        if (!await _prepareTemporaryE2ee(id, normalizedRole) ||
            !_temporaryCurrent(scope))
          return false;
        await _requestTemporaryE2eeBundle(id, normalizedRole);
        if (!_temporaryCurrent(scope)) return false;
        encrypted = await service.encrypt(peerId, payload);
      }
      if (!_temporaryCurrent(scope)) return false;
      final requestKey = '$id/$outgoingMessageId';
      if (_temporarySendRequests.containsKey(requestKey)) return false;
      final request = Completer<bool>();
      _temporarySendRequests[requestKey] = request;
      try {
        if (!_send('temporary_message', <String, dynamic>{
          'sessionId': id,
          'messageId': outgoingMessageId,
          'time': sentAt,
          ...encrypted,
        }))
          return false;
        final forwarded = await request.future.timeout(
          const Duration(seconds: 12),
          onTimeout: () => false,
        );
        return forwarded &&
            _temporaryCurrent(scope) &&
            _temporaryRoles[id] == normalizedRole;
      } finally {
        if (identical(_temporarySendRequests[requestKey], request)) {
          _temporarySendRequests.remove(requestKey);
        }
      }
    } catch (_) {
      return false;
    }
  }

  bool usesTemporaryQueue(String sessionId) {
    final v2 = _enigmaV2Keys[sessionId];
    if (v2 != null) return v2.current();
    return _temporaryQueueKeys.containsKey(sessionId);
  }

  // Resume only committed ciphertext, in order, for the authenticated scope.
  // A failed retry retains the receipt and stops the recovery pass.
  Future<void> _resumeTemporaryOutgoing(
    String id,
    String role,
    _TemporaryScope scope,
  ) async {
    final queued = _temporaryQueueKeys[id];
    if (!_temporaryQueueClientReady ||
        queued == null ||
        queued.role != role ||
        !queued.current() ||
        !_temporaryQueuePublished.contains(id))
      return;
    try {
      final pending = await queued.transaction.pendingOutgoingReceipts();
      for (final entry in pending.entries) {
        if (!_temporaryCurrent(scope) || !queued.current()) return;
        final decoded = jsonDecode(entry.value);
        if (decoded is! Map || decoded['payload'] is! Map) return;
        final payload = decoded['payload'] as Map;
        final text = payload['text'];
        if (payload['sessionId'] != id ||
            payload['messageId'] != entry.key ||
            text is! String ||
            text.isEmpty ||
            payload['time'] is! String)
          return;
        if (!await _sendTemporaryQueued(id, role, text, entry.key, scope))
          return;
      }
    } catch (_) {
      // Preserve receipts for the next authenticated reconnect.
    }
  }

  // Keep the same ID across retries; retire only after confirmed history.
  Future<bool> _sendTemporaryQueued(
    String id,
    String role,
    String text,
    String? messageId,
    _TemporaryScope scope,
  ) async {
    final queued = _temporaryQueueKeys[id];
    final mid = messageId?.trim();
    if (!_temporaryQueueClientReady ||
        queued == null ||
        queued.role != role ||
        !queued.current() ||
        !_temporaryQueuePublished.contains(id) ||
        mid == null ||
        !RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(mid))
      return false;
    final key = '$id/$mid';
    if (_temporarySendRequests.containsKey(key)) return false;
    final request = Completer<bool>();
    _temporarySendRequests[key] = request;
    bool current() =>
        _temporaryCurrent(scope) &&
        queued.current() &&
        identical(_temporarySendRequests[key], request);
    try {
      final history = TemporaryChatHistoryStore();
      final confirmed = await history.readDelivery(
        accountId: scope.accountId,
        sessionId: id,
        role: role,
        expiresAt: queued.expiresAt,
        outgoing: true,
      );
      if (!current()) return false;
      for (final row in confirmed) {
        if (row['id'] != mid) continue;
        if (row['text'] != text) return false;
        final retired = await queued.transaction.retireConfirmed(
          mid,
          outgoing: true,
        );
        return retired && current();
      }
      final saved = await queued.transaction.pendingOutgoing(mid);
      String time = DateTime.now().toUtc().toIso8601String();
      if (saved != null) {
        final decoded = jsonDecode(saved);
        if (decoded is! Map || decoded['payload'] is! Map) return false;
        final payload = decoded['payload'] as Map;
        if (payload['sessionId'] != id ||
            payload['messageId'] != mid ||
            payload['text'] != text ||
            payload['time'] is! String)
          return false;
        time = payload['time'] as String;
      }
      if (!current()) return false;
      final service = _temporaryService(id, role, scope);
      Future<Map<String, dynamic>> encrypt() => service.sendStaged(
        sessionId: id,
        role: role,
        messageId: mid,
        time: time,
        text: text,
        transaction: queued.transaction,
      );
      Map<String, dynamic> envelope;
      try {
        envelope = await encrypt();
      } on temp_e2ee.E2eeSessionMissing {
        if (!current()) return false;
        await _requestTemporaryE2eeBundle(id, role);
        if (!current()) return false;
        envelope = await encrypt();
      }
      if (!current() ||
          !_send('temporary_message', {...envelope, 'deliveryVersion': 1}))
        return false;
      final accepted = await request.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!accepted || !current()) return false;
      await history.persistDelivery(
        accountId: scope.accountId,
        sessionId: id,
        role: role,
        expiresAt: queued.expiresAt,
        outgoing: true,
        isCurrent: current,
        payload: {
          'sessionId': id,
          'messageId': mid,
          'text': text,
          'time': time,
        },
      );
      if (!current()) return false;
      final retired = await queued.transaction.retireConfirmed(
        mid,
        outgoing: true,
      );
      return retired && current();
    } catch (_) {
      return false;
    } finally {
      if (identical(_temporarySendRequests[key], request)) {
        _temporarySendRequests.remove(key);
      }
    }
  }

  Future<bool> _prepareTemporaryE2ee(String sessionId, String role) async {
    final scope = _temporaryScope();
    if (scope == null ||
        !_temporaryKeyScopeCurrent(sessionId, role, scope) ||
        _temporaryUncertainSessions.contains(sessionId))
      return false;
    final existing = _temporaryPublishRequests[sessionId];
    if (existing != null) {
      try {
        return await existing.future.timeout(const Duration(seconds: 11)) &&
            _temporaryCurrent(scope);
      } catch (_) {
        return false;
      }
    }
    final request = Completer<bool>();
    _temporaryPublishRequests[sessionId] = request;
    try {
      final localId = temp_e2ee.TemporarySignalE2eeService.identityForSession(
        sessionId,
        role,
      );
      final service = _temporaryService(sessionId, role, scope);
      final TemporaryReceiveTransaction? queued =
          _temporaryQueueKeys[sessionId]?.transaction ??
          _enigmaV2Keys[sessionId]?.transaction;
      final Map<String, dynamic> bundle;
      if (queued != null) {
        bundle = await service.createStagedPublicBundle(
          sessionId: sessionId,
          role: role,
          transaction: queued,
        );
      } else {
        await service.initializeForIdentity(localId);
        if (!_temporaryKeyScopeCurrent(sessionId, role, scope)) return false;
        bundle = await service.createPublicBundle();
      }
      if (!_temporaryKeyScopeCurrent(sessionId, role, scope)) return false;
      if (!_send('temporary_e2ee_bundle_publish', <String, dynamic>{
        'sessionId': sessionId,
        ...bundle,
        if (queued != null) 'deliveryVersion': 1,
      }))
        return false;
      final accepted = await request.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          if (_temporaryCurrent(scope)) {
            _temporaryUncertainSessions.add(sessionId);
          }
          return false;
        },
      );
      return accepted && _temporaryKeyScopeCurrent(sessionId, role, scope);
    } catch (_) {
      return false;
    } finally {
      if (!request.isCompleted) request.complete(false);
      if (identical(_temporaryPublishRequests[sessionId], request)) {
        _temporaryPublishRequests.remove(sessionId);
      }
    }
  }

  Future<void> _requestTemporaryE2eeBundle(
    String sessionId,
    String role,
  ) async {
    final scope = _temporaryScope();
    if (scope == null ||
        !_temporaryKeyScopeCurrent(sessionId, role, scope) ||
        _temporaryUncertainSessions.contains(sessionId)) {
      throw StateError('Temporary E2EE connection is unavailable');
    }
    final existing = _temporaryBundleRequests[sessionId];
    if (existing != null) {
      await existing.future;
      if (!_temporaryKeyScopeCurrent(sessionId, role, scope))
        throw StateError('Temporary E2EE connection changed');
      return;
    }
    final localId = temp_e2ee.TemporarySignalE2eeService.identityForSession(
      sessionId,
      role,
    );
    final peerId = temp_e2ee.TemporarySignalE2eeService.peerIdentityForSession(
      sessionId,
      role,
    );
    final service = _temporaryService(sessionId, role, scope);
    final TemporaryReceiveTransaction? queued =
        _temporaryQueueKeys[sessionId]?.transaction ??
        _enigmaV2Keys[sessionId]?.transaction;
    if (queued == null) await service.initializeForIdentity(localId);
    if (!_temporaryKeyScopeCurrent(sessionId, role, scope))
      throw StateError('Temporary E2EE connection changed');
    final request = Completer<Map<String, dynamic>>();
    _temporaryBundleRequests[sessionId] = request;
    try {
      if (!_send('temporary_e2ee_bundle_get', {
        'sessionId': sessionId,
        if (queued != null) 'deliveryVersion': 1,
      })) {
        throw StateError('Temporary E2EE server unavailable');
      }
      final bundle = await request.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          if (_temporaryCurrent(scope)) {
            _temporaryUncertainSessions.add(sessionId);
          }
          throw TimeoutException('Temporary E2EE bundle request timed out');
        },
      );
      if (!_temporaryKeyScopeCurrent(sessionId, role, scope))
        throw StateError('Temporary E2EE connection changed');
      if (queued != null) {
        await service.processStagedRemoteBundle(
          sessionId: sessionId,
          role: role,
          data: bundle,
          transaction: queued,
        );
      } else {
        await service.processRemoteBundle(peerId, bundle);
      }
      if (!_temporaryKeyScopeCurrent(sessionId, role, scope))
        throw StateError('Temporary E2EE connection changed');
    } finally {
      if (identical(_temporaryBundleRequests[sessionId], request)) {
        _temporaryBundleRequests.remove(sessionId);
      }
    }
  }

  Future<bool> setE2eeEnabled(bool enabled) async {
    // The old UI cannot disable mandatory private E2EE.
    if (!enabled) return false;

    final user = currentUser?.trim() ?? '';
    if (user.isNotEmpty && isAuthenticated) {
      final ready = await _prepareE2ee(user);
      if (!ready) return false;
    }

    await E2eeSettingsService.instance.setEnabled(true);
    _e2eeEnabled = true;
    return true;
  }

  Future<bool> inviteE2ee(String username) async {
    final peer = username.trim();
    if (peer.isEmpty || !isAuthenticated) return false;
    if (!_e2eeEnabled && !await setE2eeEnabled(true)) return false;
    return _send('e2ee_invite', {'to': peer});
  }

  Future<bool> respondToE2eeInvite(String username, bool accepted) async {
    final peer = username.trim();
    final user = currentUser?.trim() ?? '';
    if (peer.isEmpty || user.isEmpty || !isAuthenticated) return false;
    if (accepted && !_e2eeEnabled && !await setE2eeEnabled(true)) {
      return false;
    }
    final sent = _send('e2ee_invite_response', {
      'to': peer,
      'accepted': accepted,
    });
    if (!sent && accepted) return false;
    if (accepted) {
      _e2eeActivePeers.add(peer);
    } else {
      _e2eeActivePeers.remove(peer);
    }
    await E2eeSettingsService.instance.setPeerActive(user, peer, accepted);
    if (!accepted) {
      // Preserve Signal session and remote identity on legacy invite rejection.
      await E2eeSettingsService.instance.clearFingerprintVerification(
        user,
        peer,
      );
    }
    return sent || !accepted;
  }

  Future<bool> _prepareE2ee(String username) async {
    final owner = username.trim();
    final prepareGeneration = _connectionGeneration;
    final prepareChannel = _channel;

    bool prepareStillCurrent() {
      return SocketLoginContinuationGuard.isCurrent(
        eventGeneration: prepareGeneration,
        currentGeneration: _connectionGeneration,
        eventChannel: prepareChannel,
        currentChannel: _channel,
        isAuthenticated: isAuthenticated,
        expectedOwner: owner,
        activeOwner: currentUser,
      );
    }

    if (owner.isEmpty || !prepareStillCurrent()) return false;

    try {
      await SignalE2eeService.instance.initializeForUser(owner);

      // A previous login must not publish keys over a new connection.
      if (!prepareStillCurrent()) return false;

      final bundle = await SignalE2eeService.instance.createPublicBundle();

      // The bundle may have been produced after an account switch.
      if (!prepareStillCurrent()) return false;

      final previous = _e2eePublishRequest;
      if (previous != null && !previous.isCompleted) {
        previous.complete(false);
      }

      final request = Completer<bool>();
      _e2eePublishRequest = request;

      if (!_send('e2ee_publish_bundle', bundle)) {
        if (identical(_e2eePublishRequest, request)) {
          _e2eePublishRequest = null;
        }
        throw StateError('E2EE server unavailable');
      }

      final accepted = await request.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          if (identical(_e2eePublishRequest, request)) {
            _e2eePublishRequest = null;
          }
          return false;
        },
      );

      // A response to an old publish must not complete new-account setup.
      if (!prepareStillCurrent()) return false;

      if (!accepted) throw StateError('E2EE bundle rejected');

      print('🔐 Signal E2EE готов');
      return true;
    } catch (error) {
      // A cancelled account/connection is not a crypto failure.
      if (!prepareStillCurrent()) return false;

      print('🔒 E2EE не удалось подготовить: $error');
      _notifyHandlers({
        'type': 'e2ee_status',
        'data': {'ready': false, 'reason': 'Не удалось подготовить E2EE'},
      });
      return false;
    }
  }

  /// Requests a fresh Signal session using the existing trusted identity.
  /// This method must be triggered only by an explicit, authenticated
  /// recovery flow. It does not delete a session or an identity.
  Future<bool> requestFreshE2eeSession(String username) async {
    final peer = username.trim();
    final owner = currentUser?.trim() ?? '';

    if (!isAuthenticated || owner.isEmpty || peer.isEmpty || peer == owner) {
      return false;
    }

    final generation = _connectionGeneration;
    final channel = _channel;

    try {
      await _requestE2eeBundle(peer);
    } catch (_) {
      return false;
    }

    return isAuthenticated &&
        currentUser?.trim() == owner &&
        generation == _connectionGeneration &&
        identical(channel, _channel);
  }

  // Correlation tokens are scoped to pending bundle requests.
  final Map<String, String> _e2eeBundleRequestIds = {};
  final Set<String> _e2eePreviewPeers = <String>{};
  int _e2eeBundleSerial = 0;

  /// Authenticated, single-use candidate preview: no session or trust writes.
  Future<Map<String, dynamic>> previewE2eeCandidate(String username) async {
    final owner = currentUser?.trim() ?? '';
    final peer = username.trim();
    if (!isAuthenticated ||
        owner.isEmpty ||
        peer.isEmpty ||
        peer == owner ||
        _e2eeBundleRequests.containsKey(peer)) {
      throw StateError('E2EE preview not available');
    }
    final generation = _connectionGeneration;
    final channel = _channel;
    if (!_e2eePreviewPeers.add(peer)) {
      throw StateError('E2EE preview already active');
    }
    try {
      final data = await _requestE2eeBundle(peer);
      if (!isAuthenticated ||
          currentUser?.trim() != owner ||
          generation != _connectionGeneration ||
          !identical(channel, _channel)) {
        throw StateError('E2EE preview owner changed');
      }
      return data;
    } finally {
      _e2eePreviewPeers.remove(peer);
    }
  }

  Future<Map<String, dynamic>> _requestContinuityDirectory(
    String peer,
    int epoch,
  ) async {
    if (!isAuthenticated || _continuityRequests.containsKey(peer))
      throw StateError('Continuity request unavailable');
    final generation = _connectionGeneration,
        channel = _channel,
        owner = currentUser;
    final id = List<int>.generate(
      32,
      (_) => Random.secure().nextInt(256),
    ).map((n) => n.toRadixString(16).padLeft(2, '0')).join();
    final result = Completer<Map<String, dynamic>>();
    _continuityRequests[peer] = (id: id, epoch: epoch, result: result);
    try {
      if (!_send('device_transfer_get_certificates_v2', {
        'username': peer,
        'fromEpoch': epoch,
        'requestId': id,
      }))
        throw StateError('Continuity request not sent');
      final data = await result.future.timeout(const Duration(seconds: 10));
      if (!isAuthenticated ||
          currentUser != owner ||
          generation != _connectionGeneration ||
          !identical(channel, _channel))
        throw StateError('Continuity response owner changed');
      return data;
    } finally {
      if (_continuityRequests[peer]?.id == id) _continuityRequests.remove(peer);
    }
  }

  Future<Map<String, dynamic>> _requestE2eeBundle(String username) async {
    final existing = _e2eeBundleRequests[username];
    if (existing != null) {
      if (_e2eePreviewPeers.contains(username)) {
        throw StateError('E2EE preview conflicts with another request');
      }
      return await existing.future.timeout(const Duration(seconds: 10));
    }
    final completer = Completer<Map<String, dynamic>>();
    _e2eeBundleRequests[username] = completer;
    final requestId =
        '${DateTime.now().microsecondsSinceEpoch}_${++_e2eeBundleSerial}';
    _e2eeBundleRequestIds[username] = requestId;
    if (!_send('e2ee_get_bundle', {
      'username': username,
      'requestId': requestId,
    })) {
      _e2eeBundleRequests.remove(username);
      _e2eeBundleRequestIds.remove(username);
      throw StateError('Нет соединения с сервером');
    }
    return await completer.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _e2eeBundleRequests.remove(username);
        _e2eeBundleRequestIds.remove(username);
        throw TimeoutException('E2EE key request timed out');
      },
    );
  }

  Future<void> _sendE2eeMessage(Map<String, dynamic> localMessage) async {
    final user = currentUser?.trim() ?? '';
    final id = localMessage['id']?.toString().trim() ?? '';
    final target = localMessage['to']?.toString().trim() ?? '';
    final from = localMessage['from']?.toString().trim() ?? '';

    // Capture the connection that owns this encryption operation.
    final sendGeneration = _connectionGeneration;
    final sendChannel = _channel;

    bool sendStillCurrent() {
      return SocketLoginContinuationGuard.isCurrent(
        eventGeneration: sendGeneration,
        currentGeneration: _connectionGeneration,
        eventChannel: sendChannel,
        currentChannel: _channel,
        isAuthenticated: isAuthenticated,
        expectedOwner: user,
        activeOwner: currentUser,
      );
    }

    if (user.isEmpty ||
        id.isEmpty ||
        target.isEmpty ||
        (from.isNotEmpty && from != user) ||
        !sendStillCurrent()) {
      return;
    }

    if (!_e2eeSendingIds.add(id)) return;

    // Preserve the old owner's outbox for a later retry, without sending
    // its ciphertext through a replacement account or WebSocket.
    void parkStaleSend() {
      _e2eeSendingIds.remove(id);
      StorageService.updateOutboxStatus(user, id, 'queued');
    }

    try {
      await SignalE2eeService.instance.initializeForUser(user);
      if (!sendStillCurrent()) {
        parkStaleSend();
        return;
      }

      final editPolicy = const PrivateE2eeEditDeliveryPolicy();
      final isPrivateEdit = editPolicy.isEditOperation(localMessage);

      if (isPrivateEdit && !editPolicy.isValidEditOperation(localMessage)) {
        throw StateError('Invalid encrypted edit operation');
      }

      final securePayload = isPrivateEdit
          ? <String, dynamic>{
              'kind': localMessage['kind'],
              'id': id,
              'from': user,
              'to': target,
              'targetMessageId': localMessage['targetMessageId'],
              'newText': localMessage['newText'],
              'editedAt': localMessage['editedAt'],
            }
          : _privateE2eePayload(localMessage, user);

      Map<String, dynamic> encrypted;
      try {
        encrypted = await SignalE2eeService.instance.encrypt(
          target,
          securePayload,
        );
      } on E2eeSessionMissing {
        if (!sendStillCurrent()) {
          parkStaleSend();
          return;
        }

        await _requestE2eeBundle(target);

        if (!sendStillCurrent()) {
          parkStaleSend();
          return;
        }

        encrypted = await SignalE2eeService.instance.encrypt(
          target,
          securePayload,
        );
      }
      // Encryption can finish after logout or connection replacement.
      if (!sendStillCurrent()) {
        parkStaleSend();
        return;
      }

      final envelope = <String, dynamic>{
        'id': id,
        'to': target,
        'time': localMessage['time'],
        'autoDeleteAfterReadSeconds':
            localMessage['autoDeleteAfterReadSeconds'] ?? 0,
        'autoDeleteUnreadSeconds': localMessage['autoDeleteUnreadSeconds'] ?? 0,
        ...encrypted,
      };
      final inviteToken = localMessage['enigmaInviteToken'];
      if (inviteToken is String &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(inviteToken)) {
        envelope['enigmaInviteToken'] = inviteToken;
      }
      if (!_send('e2ee_message', envelope)) {
        throw StateError('Нет соединения с сервером');
      }
    } catch (error) {
      final signalFailure = error.toString().toLowerCase();
      final signalCategory = signalFailure.contains('identity')
          ? 'IDENTITY'
          : signalFailure.contains('session')
          ? 'SESSION'
          : signalFailure.contains('timed out') ||
                signalFailure.contains('timeout')
          ? 'TIMEOUT'
          : signalFailure.contains('key') || signalFailure.contains('bundle')
          ? 'KEY_BUNDLE'
          : signalFailure.contains('connect') ||
                signalFailure.contains('сервер')
          ? 'CONNECTION'
          : 'OTHER';
      print(
        'FENYVO_E2EE_TX category=$signalCategory '
        'type=${error.runtimeType}',
      );
      // A cancelled session is a retry condition, not a crypto failure.
      if (!sendStillCurrent()) {
        parkStaleSend();
        return;
      }

      _e2eeSendingIds.remove(id);
      final retryable =
          error is E2eeSessionMissing ||
          signalCategory == 'TIMEOUT' ||
          signalCategory == 'KEY_BUNDLE' ||
          signalCategory == 'CONNECTION';
      final status = retryable ? 'queued' : 'failed';
      StorageService.updateOutboxStatus(user, id, status);
      _notifyHandlers({
        'type': retryable ? 'outbox_queued' : 'outbox_failed',
        'data': {
          ...localMessage,
          'status': status,
          if (retryable) 'waitingForE2ee': true,
          'reason': retryable
              ? 'Ожидаем E2EE-ключ собеседника'
              : 'Не удалось отправить защищённое сообщение',
        },
      });
      print('🔒 E2EE: сообщение не отправлено');
    }
  }

  Map<String, dynamic> _privateE2eePayload(
    Map<String, dynamic> message,
    String from,
  ) => {
    'id': message['id'],
    'from': from,
    'to': message['to'],
    'text': message['text'],
    'time': message['time'],
    'autoDeleteAfterReadSeconds': message['autoDeleteAfterReadSeconds'] ?? 0,
    'autoDeleteUnreadSeconds': message['autoDeleteUnreadSeconds'] ?? 0,
    if (message['replyTo'] is Map) 'replyTo': message['replyTo'],
    if (message['forwardedFrom'] != null)
      'forwardedFrom': message['forwardedFrom'],
    if (message['forwardComment'] != null)
      'forwardComment': message['forwardComment'],
    if (message['messageType'] != null) 'messageType': message['messageType'],
    if (message['sharedContact'] is Map)
      'sharedContact': Map<String, dynamic>.from(
        message['sharedContact'] as Map,
      ),
    if (message['mediaId'] != null) 'mediaId': message['mediaId'],
    if (message['fileName'] != null) 'fileName': message['fileName'],
    if (message['fileSize'] != null) 'fileSize': message['fileSize'],
    if (message['mimeType'] != null) 'mimeType': message['mimeType'],
    if (message['voiceDurationMs'] != null)
      'voiceDurationMs': message['voiceDurationMs'],
    if (message['voiceMimeType'] != null)
      'voiceMimeType': message['voiceMimeType'],
    if (message['e2eeMedia'] is Map)
      'e2eeMedia': Map<String, dynamic>.from(message['e2eeMedia'] as Map),
  };

  // ========================================
  // STAGE 29 - PRIVATE MEDIA
  // ========================================

  /// Requests an explicit owner-approved regrant for an existing media item.
  ///
  /// This is a transport-only API. The UI must obtain informed confirmation,
  /// and the server must independently verify owner and recipient eligibility.
  /// No regrant is submitted without ownerConfirmed == true.
  bool requestLegacyMediaRegrant({
    required String mediaId,
    required String recipient,
    required bool ownerConfirmed,
    required String requestId,
  }) {
    final id = mediaId.trim();
    final target = recipient.trim();
    final actor = currentUser?.trim() ?? '';
    final idRequest = requestId.trim();

    if (!ownerConfirmed ||
        !_authenticated ||
        !_isConnected ||
        _channel == null ||
        actor.isEmpty ||
        !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(idRequest) ||
        id.isEmpty ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,120}$').hasMatch(id) ||
        target.isEmpty ||
        target == actor) {
      return false;
    }

    _send('legacy_media_regrant', {
      'mediaId': id,
      'recipient': target,
      'confirm': true,
      'requestId': idRequest,
    });

    // Indicates only that the request was submitted to the transport.
    // Server approval must be determined from legacy_media_regrant_result.
    return true;
  }

  void sendMediaMessage(
    String to, {
    required String messageType,
    required String mediaId,
    required String fileName,
    required int fileSize,
    required String mimeType,
    required String text,
    Map<String, dynamic>? replyTo,
    String? forwardedFrom,
    String? forwardComment,
    Map<String, dynamic>? e2eeMedia,
  }) {
    final target = to.trim();
    final type = messageType.trim().toLowerCase();
    final remoteId = mediaId.trim();
    final name = fileName.trim();
    final mime = mimeType.trim();
    final label = text.trim();

    const supported = <String>{'image', 'video', 'file'};
    if (target.isEmpty ||
        !supported.contains(type) ||
        remoteId.isEmpty ||
        name.isEmpty ||
        fileSize <= 0) {
      return;
    }

    final data = <String, dynamic>{
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'to': target,
      'text': label.isEmpty ? '📎 Вложение' : label,
      'time': DateTime.now().toIso8601String(),
      'messageType': type,
      'mediaId': remoteId,
      'fileName': name,
      'fileSize': fileSize,
      'mimeType': mime,
    };

    if (replyTo != null) {
      final replyId = replyTo['id']?.toString().trim() ?? '';
      final replyFrom = replyTo['from']?.toString().trim() ?? '';
      final replyText = replyTo['text']?.toString().trim() ?? '';
      if (replyId.isNotEmpty && replyFrom.isNotEmpty && replyText.isNotEmpty) {
        data['replyTo'] = {'id': replyId, 'from': replyFrom, 'text': replyText};
      }
    }
    final originalAuthor = forwardedFrom?.trim() ?? '';
    if (originalAuthor.isNotEmpty) {
      data['forwardedFrom'] = originalAuthor;
    }
    final comment = forwardComment?.trim() ?? '';
    if (comment.isNotEmpty) {
      data['forwardComment'] = comment;
    }
    final user = currentUser?.trim() ?? '';
    final protectWithE2ee = const E2eeDeliveryPolicy().requiresEncryption(
      isPrivateMessage: true,
    );
    if (protectWithE2ee && (e2eeMedia == null || user.isEmpty)) {
      print('🔒 E2EE: незашифрованное вложение заблокировано');
      return;
    }
    if (protectWithE2ee) {
      data
        ..['from'] = user
        ..['e2eeMedia'] = Map<String, dynamic>.from(e2eeMedia!)
        ..['requiresE2ee'] = true
        ..['e2ee'] = true
        ..['status'] = 'sending'
        ..['isMe'] = true;
      StorageService.saveOutboxMessage(user, data);
      _notifyHandlers({'type': 'outbox_sending', 'data': data});
      unawaited(_sendE2eeMessage(Map<String, dynamic>.from(data)));
      return;
    }
  }

  // ========================================
  // V621 — ГОЛОСОВОЕ ЧЕРЕЗ MEDIA STORAGE
  // ========================================

  void sendVoiceMessage(
    String to, {
    required String mediaId,
    required String fileName,
    required int fileSize,
    required String mimeType,
    required int durationMs,
    Map<String, dynamic>? replyTo,
    String? forwardedFrom,
    String? forwardComment,
    Map<String, dynamic>? e2eeMedia,
  }) {
    final target = to.trim();
    final remoteId = mediaId.trim();
    if (target.isEmpty ||
        remoteId.isEmpty ||
        durationMs <= 0 ||
        fileSize <= 0) {
      return;
    }

    final messageData = <String, dynamic>{
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'to': target,
      'text':
          '🎙️ Голосовое сообщение · ${durationMs ~/ 60000}:${((durationMs ~/ 1000) % 60).toString().padLeft(2, '0')}',
      'time': DateTime.now().toIso8601String(),
      'messageType': 'voice',
      'mediaId': remoteId,
      'fileName': fileName,
      'fileSize': fileSize,
      'mimeType': mimeType,
      'voiceDurationMs': durationMs,
      'voiceMimeType': mimeType,
    };

    if (replyTo != null) {
      final replyId = replyTo['id']?.toString().trim() ?? '';
      final replyFrom = replyTo['from']?.toString().trim() ?? '';
      final replyText = replyTo['text']?.toString().trim() ?? '';
      if (replyId.isNotEmpty && replyFrom.isNotEmpty && replyText.isNotEmpty) {
        messageData['replyTo'] = {
          'id': replyId,
          'from': replyFrom,
          'text': replyText,
        };
      }
    }

    final originalAuthor = forwardedFrom?.trim() ?? '';
    if (originalAuthor.isNotEmpty) {
      messageData['forwardedFrom'] = originalAuthor;
    }
    final comment = forwardComment?.trim() ?? '';
    if (comment.isNotEmpty) {
      messageData['forwardComment'] = comment;
    }

    final user = currentUser?.trim() ?? '';
    final protectWithE2ee = const E2eeDeliveryPolicy().requiresEncryption(
      isPrivateMessage: true,
    );
    if (protectWithE2ee && (e2eeMedia == null || user.isEmpty)) {
      print('🔒 E2EE: незашифрованное голосовое заблокировано');
      return;
    }
    if (protectWithE2ee) {
      messageData
        ..['from'] = user
        ..['e2eeMedia'] = Map<String, dynamic>.from(e2eeMedia!)
        ..['requiresE2ee'] = true
        ..['e2ee'] = true
        ..['status'] = 'sending'
        ..['isMe'] = true;
      StorageService.saveOutboxMessage(user, messageData);
      _notifyHandlers({'type': 'outbox_sending', 'data': messageData});
      unawaited(_sendE2eeMessage(Map<String, dynamic>.from(messageData)));
      return;
    }
  }

  // ========================================
  // РЕДАКТИРОВАНИЕ СООБЩЕНИЯ
  // ========================================

  /// Creates a Signal-only edit operation for a message owned by this user.
  ///
  /// Returns false when validation fails. The operation must not be
  /// rendered as a new chat message.
  bool sendPrivateE2eeEdit({
    required Map<String, dynamic> originalMessage,
    required String to,
    required String newText,
  }) {
    final owner = currentUser?.trim() ?? '';
    final peer = to.trim();
    final originalId = originalMessage['id']?.toString().trim() ?? '';
    final originalFrom = originalMessage['from']?.toString().trim() ?? '';
    final originalTo = originalMessage['to']?.toString().trim() ?? '';
    final cleanText = newText.trim();
    final existingText = originalMessage['text']?.toString().trim() ?? '';
    final forwardedFrom =
        originalMessage['forwardedFrom']?.toString().trim() ?? '';
    final messageType =
        originalMessage['messageType']?.toString().trim().toLowerCase() ??
        'text';

    // Never allow edits based on a different account or untrusted target.
    if (!_isConnected ||
        !isAuthenticated ||
        owner.isEmpty ||
        peer.isEmpty ||
        owner == peer ||
        originalId.isEmpty ||
        originalFrom != owner ||
        originalTo != peer ||
        originalMessage['e2ee'] != true ||
        forwardedFrom.isNotEmpty ||
        messageType != 'text' ||
        cleanText.isEmpty ||
        cleanText == existingText ||
        cleanText.length > PrivateE2eeEditProtocol.maxTextLength) {
      return false;
    }

    Map<String, dynamic> edit;
    try {
      final random = Random.secure();
      final eventId =
          'edit_${DateTime.now().microsecondsSinceEpoch}_'
          '${random.nextInt(1 << 32)}';

      edit = PrivateE2eeEditProtocol.create(
        eventId: eventId,
        from: owner,
        to: peer,
        targetMessageId: originalId,
        newText: cleanText,
        editedAt: DateTime.now().toUtc(),
      );

      if (!PrivateE2eeEditProtocol.canApply(
        payload: edit,
        original: originalMessage,
        authenticatedFrom: owner,
        localUser: owner,
        peer: peer,
      )) {
        return false;
      }
    } catch (_) {
      return false;
    }

    // Only local outbox receives the clear operation. The network
    // sender encrypts the dedicated payload with Signal.
    final queuedEdit = <String, dynamic>{
      ...edit,
      'e2ee': true,
      'requiresE2ee': true,
      'status': 'queued',
    };

    StorageService.saveOutboxMessage(owner, queuedEdit);
    unawaited(_sendE2eeMessage(Map<String, dynamic>.from(queuedEdit)));
    return true;
  }

  void editMessage({
    required String messageId,
    required String to,
    required String newText,
  }) {
    // Fail closed: the legacy edit protocol exposes newText.
    // Restore editing only through a verified Signal E2EE protocol.
    print('E2EE: plaintext private edit blocked');
    return;
  }
  // ========================================
  // УДАЛЕНИЕ СООБЩЕНИЯ ДЛЯ ВСЕХ
  // ========================================

  void deleteMessageForEveryone({
    required String messageId,
    required String to,
  }) {
    final id = messageId.trim();

    final target = to.trim();

    if (id.isEmpty || target.isEmpty) {
      return;
    }

    _send('delete_message_for_everyone', {'messageId': id, 'to': target});
  }

  // ========================================
  // СООБЩЕНИЕ ДОСТАВЛЕНО
  // ========================================

  void sendMessageDelivered({
    required String messageId,
    required String from,
    required String to,
  }) {
    final id = messageId.trim();

    final messageFrom = from.trim();

    final messageTo = to.trim();

    if (id.isEmpty || messageFrom.isEmpty || messageTo.isEmpty) {
      return;
    }

    if (currentUser == null ||
        currentUser!.isEmpty ||
        currentUser != messageTo) {
      return;
    }

    _send('message_delivered', {
      'messageId': id,
      'from': messageFrom,
      'to': messageTo,
    });
  }

  // ========================================
  // СООБЩЕНИЕ ПРОЧИТАНО
  // ========================================

  void sendMessageRead({
    required String messageId,
    required String from,
    required String to,
  }) {
    final id = messageId.trim();

    final messageFrom = from.trim();

    final messageTo = to.trim();

    if (id.isEmpty || messageFrom.isEmpty || messageTo.isEmpty) {
      return;
    }

    if (currentUser == null ||
        currentUser!.isEmpty ||
        currentUser != messageTo) {
      return;
    }

    _send('message_read', {
      'messageId': id,
      'from': messageFrom,
      'to': messageTo,
    });
  }

  // ========================================
  // РЕАКЦИЯ НА СООБЩЕНИЕ
  // ========================================

  void sendMessageReaction({
    required String messageId,
    required String from,
    required String to,
    required String reaction,
  }) {
    final id = messageId.trim();

    final messageFrom = from.trim();

    final messageTo = to.trim();

    final reactionValue = reaction.trim();

    if (id.isEmpty ||
        messageFrom.isEmpty ||
        messageTo.isEmpty ||
        reactionValue.isEmpty) {
      return;
    }

    _send('message_reaction', {
      'messageId': id,
      'from': messageFrom,
      'to': messageTo,
      'reaction': reactionValue,
    });
  }

  // ========================================
  // ЗАГРУЗКА АВАТАРКИ
  // ========================================

  Future<void> setAvatarFromPath(String path) async {
    try {
      if (currentUser == null || currentUser!.isEmpty) {
        print('⚠️ Пользователь не авторизован');

        return;
      }

      final file = File(path);

      if (!await file.exists()) {
        print(
          '❌ Файл аватарки не найден: '
          '$path',
        );

        return;
      }

      final bytes = await file.readAsBytes();

      final avatarBase64 = base64Encode(bytes);

      StorageService.saveAvatar(currentUser!, avatarBase64);

      _send('upload_avatar', {'avatar': avatarBase64});

      print('🖼️ Аватарка отправлена на сервер');
    } catch (error) {
      print(
        '❌ Ошибка загрузки аватарки: '
        '$error',
      );
    }
  }

  // ========================================
  // ЗАПРОС АВАТАРКИ
  // ========================================

  void requestAvatar(String username) {
    final user = username.trim();

    if (user.isEmpty) {
      return;
    }

    _send('get_avatar', {'username': user});
  }

  // ========================================
  // УДАЛЕНИЕ АВАТАРКИ
  // ========================================

  Future<void> deleteAvatar() async {
    final username = currentUser;

    if (username == null || username.isEmpty) {
      return;
    }

    _send('delete_avatar', {});

    await StorageService.removeAvatar(username);

    print('🗑️ Аватарка удалена');
  }

  // ========================================
  // CHATGPT
  // ========================================

  void sendChatGptRequest({
    required String requestId,
    required String action,
    required String text,
  }) {
    final id = requestId.trim();
    final cleanAction = action.trim();
    final cleanText = text.trim();

    if (id.isEmpty || cleanAction.isEmpty || cleanText.isEmpty) {
      return;
    }

    _send('chatgpt_request', {
      'requestId': id,
      'action': cleanAction,
      'text': cleanText,
    });
  }

  void sendSupportAiRequest({required String requestId, required String text}) {
    final id = requestId.trim();
    final cleanText = text.trim();

    if (id.isEmpty || cleanText.isEmpty) {
      return;
    }

    _send('support_ai_request', {'requestId': id, 'text': cleanText});
  }

  bool sendSupportTicketRequest({
    required String requestId,
    required String text,
    required String email,
    required bool consent,
  }) {
    final id = requestId.trim();
    final body = text.trim();
    final contact = email.trim();
    if (!isAuthenticated ||
        consent != true ||
        !RegExp(r'^[a-zA-Z0-9_-]{8,100}$').hasMatch(id) ||
        body.length < 5 ||
        body.length > 2000 ||
        contact.length > 254 ||
        !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(contact)) {
      return false;
    }
    return _send('support_ticket_request', {
      'requestId': id,
      'text': body,
      'email': contact,
      'consent': true,
    });
  }

  // ========================================
  // FENYVO AI
  // ========================================

  void requestFenyvoAiHistory({required String requestId}) {
    final id = requestId.trim();

    if (id.isEmpty) {
      return;
    }

    _send('get_spartan_ai_history', {'requestId': id});
  }

  void sendFenyvoAiRequest({
    required String requestId,
    required String text,
    String? peer,
  }) {
    final id = requestId.trim();
    final cleanText = text.trim();
    final cleanPeer = peer?.trim() ?? '';

    if (id.isEmpty || cleanText.isEmpty) {
      return;
    }

    _send('spartan_ai_request', {
      'requestId': id,
      'text': cleanText,
      'peer': cleanPeer,
    });
  }

  void clearFenyvoAiHistory({required String requestId}) {
    final id = requestId.trim();

    if (id.isEmpty) {
      return;
    }

    _send('clear_spartan_ai_history', {'requestId': id});
  }

  // ========================================
  // CHATGPT AUTO REPLY
  // ========================================

  void requestAutoReplySettings(String peer) {
    final target = peer.trim();

    if (target.isEmpty) {
      return;
    }

    _send('get_auto_reply_settings', {'peer': target});
  }

  void setAutoReplySettings({
    required String peer,
    required bool enabled,
    required String mode,
    required int idleSeconds,
    required String goal,
    required String prompt,
    required String context,
    required String boundaries,
    required int delaySeconds,
  }) {
    final target = peer.trim();

    if (target.isEmpty) {
      return;
    }

    _send('set_auto_reply_settings', {
      'peer': target,
      'enabled': enabled,
      'mode': mode.trim(),
      'idleSeconds': idleSeconds,
      'goal': goal.trim(),
      'prompt': prompt.trim(),
      'context': context.trim(),
      'boundaries': boundaries.trim(),
      'delaySeconds': delaySeconds,
    });
  }

  void clearAutoReplyHistory(String peer) {
    final target = peer.trim();

    if (target.isEmpty) {
      return;
    }

    _send('clear_auto_reply_history', {'peer': target});
  }

  // ========================================
  // PRIVATE AUDIO / VIDEO CALL SIGNALING
  // ========================================

  void requestPendingCall([String? callId]) =>
      _send('get_pending_call', {'callId': callId ?? ''});
  void sendGroupCall(String type, Map<String, dynamic> data) =>
      _send(type, data);
  void sendPulse(String type, Map<String, dynamic> data) => _send(type, data);
  void sendCallConnected({required String to, required String callId}) =>
      _send('call_connected', {'to': to, 'callId': callId});

  Future<bool> _sendProtectedCallSignal(
    String type, {
    required String to,
    required String callId,
    required Map<String, dynamic> clear,
  }) async {
    final peer = to.trim();
    final id = callId.trim();
    if (peer.isEmpty || id.isEmpty) return false;
    return _send(type, {'to': peer, 'callId': id, ...clear});
  }

  Future<bool> sendCallOffer({
    required String to,
    required String callId,
    required bool video,
    required Map<String, dynamic> sdp,
  }) => _sendProtectedCallSignal(
    'call_offer',
    to: to,
    callId: callId,
    clear: {'video': video, 'sdp': sdp},
  );

  Future<bool> sendCallAnswer({
    required String to,
    required String callId,
    required Map<String, dynamic> sdp,
  }) => _sendProtectedCallSignal(
    'call_answer',
    to: to,
    callId: callId,
    clear: {'sdp': sdp},
  );

  Future<bool> sendCallIceCandidate({
    required String to,
    required String callId,
    required Map<String, dynamic> candidate,
  }) => _sendProtectedCallSignal(
    'call_ice_candidate',
    to: to,
    callId: callId,
    clear: {'candidate': candidate},
  );

  void sendCallReject({
    required String to,
    required String callId,
    String reason = 'declined',
  }) {
    _send('call_reject', {
      'to': to.trim(),
      'callId': callId.trim(),
      'reason': reason.trim(),
    });
  }

  void sendCallEnd({required String to, required String callId}) {
    _send('call_end', {'to': to.trim(), 'callId': callId.trim()});
  }

  // ========================================
  // РУЧНОЙ ВЫХОД
  // ========================================

  Future<void> disconnect({bool clearUser = true}) async {
    _transferAck.cancel();
    _transferAckScope = null;
    for (final request in _continuityRequests.values) {
      if (!request.result.isCompleted)
        request.result.completeError(
          StateError('Continuity connection closed'),
        );
    }
    _continuityRequests.clear();
    _manualDisconnect = true;

    // Invalidate callbacks from this socket before any asynchronous
    // account cleanup or channel shutdown can suspend this method.
    ++_connectionGeneration;
    _clearTemporaryRuntime();
    pendingDeviceTransfer.value = null;
    _accountIdentity.clear();
    pendingDeviceTransfer.value = null;
    _authenticated = false;
    _isConnected = false;

    _notifyHandlers({
      'type': 'disconnected',
      'data': {'reason': 'Выход из приложения'},
    });

    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;

    _isReconnecting = false;

    _receivingOfflineMessages = false;

    _needsResyncAfterLogin = false;

    connectionPhase.value = FenyvoConnectionPhase.disconnected;

    final channel = _channel;

    if (clearUser) {
      if (_backgroundPushBindingEnabled && Platform.isAndroid) {
        try {
          await _clearBackgroundPushBinding();
        } catch (_) {
          // Preserve the existing logout flow.
          // The new delivery protocol remains disabled.
        }
      }

      _authenticated = false;
      recoveryConfigured = null;
      await SystemCallService.clearAccount();
      activeGroupId = null;
      _activeChatUser = null;
      currentUser = null;
      _lastPassword = null;
    }

    _channel = null;

    _isConnected = false;

    try {
      await channel?.sink.close();
    } catch (_) {}

    print(
      '🔌 Ручной выход. '
      'Автовход отключён.',
    );
  }

  // ========================================
  // PIN / UNPIN MESSAGE
  // ========================================

  void setPinnedMessage({
    required String messageId,
    required String to,
    required bool pinned,
    String messageFrom = '',
  }) {
    final id = messageId.trim();
    final target = to.trim();

    if (id.isEmpty || target.isEmpty) {
      return;
    }

    _send(pinned ? 'pin_message' : 'unpin_message', {
      'messageId': id,
      'to': target,
      'messageFrom': messageFrom.trim(),
    });
  }
}
