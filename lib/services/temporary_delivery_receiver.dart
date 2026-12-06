import 'dart:convert';

import 'crypto/temporary_signal_e2ee_service.dart';
import 'temporary_receive_transaction.dart';
import 'temporary_chat_history_store.dart';
import 'temporary_delivery_protocol.dart';
import 'package:synchronized/synchronized.dart';

/// Coordinates a single authorized queue session. The caller must supply
/// durable Signal receive and idempotent history storage, not UI-only state.
/// A transport adapter must recheck authenticated socket/account scope.
class TemporaryDeliveryReceiver {
  TemporaryDeliveryReceiver({required this.sessionId, required this.role,
    required this.isCurrent, required this.receive, required this.persist,
    required this.sendAck, required this.retire, required this.pull,
    this.recoverPending});
  /// Binds the tested receiver to actual Signal and secure history services.
  /// Only use for an explicitly authorized staged session, never legacy keys.
  factory TemporaryDeliveryReceiver.staged({
    required String accountId,
    required String sessionId,
    required String role,
    required DateTime? expiresAt,
    bool unlimited = false,
    required bool Function() isCurrent,
    required TemporaryReceiveTransaction transaction,
    required Future<void> Function(String) sendAck,
    required Future<void> Function() pull,
    TemporaryChatHistoryStore? history,
  }) {
    if (unlimited != (expiresAt == null)) {
      throw const FormatException('Invalid receiver lifetime');
    }
    final expected = TemporarySignalE2eeService.storageIdentityForLocalIdentity(
      accountId, TemporarySignalE2eeService.identityForSession(sessionId, role));
    if (transaction.scope != expected) {
      throw const FormatException('Delivery transaction scope mismatch');
    }
    final service = TemporarySignalE2eeService(accountId: accountId);
    final store = history ?? TemporaryChatHistoryStore();
    bool current() => isCurrent() && (unlimited || (expiresAt != null && expiresAt.isAfter(DateTime.now().toUtc())));
    return TemporaryDeliveryReceiver(sessionId: sessionId, role: role,
      isCurrent: current,
      receive: (envelope) => service.receiveStaged(sessionId: sessionId,
        role: role, messageId: envelope['messageId'] as String,
        envelope: envelope, transaction: transaction),
      persist: (payload) => store.persistDelivery(accountId: accountId,
        sessionId: sessionId, role: role, expiresAt: expiresAt, unlimited: unlimited, payload: payload, isCurrent: current),
      sendAck: sendAck,
      retire: (id) => transaction.retireConfirmed(id, outgoing: false),
      pull: pull,
      recoverPending: () async {
        final pending = await transaction.pendingIncoming();
        if (pending.isEmpty) return null;
        final entry = pending.entries.first;
        final saved = jsonDecode(entry.value);
        if (saved is! Map || saved['payload'] is! Map) {
          throw const FormatException('Invalid recovered receipt');
        }
        return <String, dynamic>{'deliveryVersion': 1, 'sessionId': sessionId,
          'role': role, 'messageId': entry.key, 'time': saved['time'],
          'cipherType': saved['cipherType'], 'ciphertext': saved['ciphertext'],
          'e2ee': true, 'e2eeVersion': 2, 'e2eeProtocol': 'signal'};
      });
  }

  final String sessionId;
  final String role;
  final bool Function() isCurrent;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) receive;
  final Future<void> Function(Map<String, dynamic>) persist;
  final Future<void> Function(String) sendAck;
  final Future<bool> Function(String) retire;
  final Future<void> Function() pull;
  /// Returns one committed incoming envelope from the authenticated scope.
  /// The receive callback must return its committed receipt without decrypting.
  final Future<Map<String, dynamic>?> Function()? recoverPending;
  final Lock _lock = Lock();
  String? _awaiting;

  Future<bool> accept(Map<String, dynamic> envelope) =>
      _lock.synchronized(() => _accept(envelope));

  Future<bool> _accept(Map<String, dynamic> envelope) async {
    if (!isCurrent() || !TemporaryDeliveryProtocol.validQueuedEnvelope(
        envelope, sessionId: sessionId, role: role)) return false;
    final id = envelope['messageId'] as String;
    if (_awaiting != null && _awaiting != id) return false;
    final payload = await receive(envelope);
    if (!isCurrent() || payload['sessionId'] != sessionId ||
        payload['messageId'] != id || payload['time'] != envelope['time']) return false;
    await persist(payload);
    if (!isCurrent()) return false;
    _awaiting = id;
    await sendAck(id);
    return true;
  }

  /// Called only for an authenticated server ACK status. Do not retire on
  /// socket send success, an unrelated status, or a negative ACK.
  Future<bool> acknowledge(Map<String, dynamic> status) => _lock.synchronized(() async {
    final id = _awaiting;
    if (!isCurrent() || id == null || status['sessionId'] != sessionId ||
        status['messageId'] != id || status['ok'] != true) return false;
    if (!await retire(id)) return false;
    _awaiting = null;
    if (isCurrent()) await _resume();
    return true;
  });

  /// After reconnect, request the next envelope. An unconfirmed ACK may
  /// have been lost; retry it first rather than processing a different ID.
  Future<void> resume() => _lock.synchronized(_resume);

  Future<void> _resume() async {
    if (!isCurrent()) return;
    final id = _awaiting;
    if (id != null) {
      await sendAck(id);
    } else {
      final recovered = await recoverPending?.call();
      if (!isCurrent()) return;
      if (recovered != null) {
        if (!await _accept(recovered)) {
          throw StateError('Invalid recovered delivery receipt');
        }
      } else {
        await pull();
      }
    }
  }
}
