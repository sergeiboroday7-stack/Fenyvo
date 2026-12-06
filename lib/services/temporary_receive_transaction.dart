import 'dart:convert';

import 'package:synchronized/synchronized.dart';

/// Experimental receive transaction, deliberately not wired to live Signal.
/// Backend must atomically replace one encrypted record and provide readback.
/// All access to a scope must go through this coordinator in one isolate.
class TemporaryReceiveTransaction {
  TemporaryReceiveTransaction({
    required this.scope,
    required this.read,
    required this.write,
  }) {
    if (scope.isEmpty) throw ArgumentError('Missing scope');
    _initialEpoch;
  }
  final String scope;
  final Future<String?> Function(String key) read;
  final Future<void> Function(String key, String value) write;
  static final Map<String, Lock> _locks = {};
  String get _key =>
      'fenyvo_receive_tx_v1.${base64Url.encode(utf8.encode(scope))}';

  static final Map<String, int> _revocationEpochs = {};
  late final int _initialEpoch = _revocationEpochs[_key] ?? 0;
  bool _locallyRevoked = false;
  bool get _revoked =>
      _locallyRevoked || _initialEpoch != (_revocationEpochs[_key] ?? 0);

  static const _v2Incoming = 'enigma_v2_incoming_watermark';
  static const _v2Outgoing = 'enigma_v2_outgoing_watermark';

  static String _watermarkKey(bool outgoing) =>
      outgoing ? _v2Outgoing : _v2Incoming;

  static int _readWatermark(Map<String, String> state, bool outgoing) {
    final raw = state[_watermarkKey(outgoing)];
    if (raw == null) return 0;
    final value = int.tryParse(raw);
    if (value == null ||
        value < 0 ||
        value > 9007199254740991 ||
        value.toString() != raw) {
      throw const FormatException('Invalid V2 delivery watermark');
    }
    return value;
  }

  Future<int> deliveryWatermarkV2({required bool outgoing}) async {
    if (_revoked) throw StateError('Transaction revoked');
    final value = await inspectState(
      (state) async => _readWatermark(state, outgoing),
    );
    if (_revoked) throw StateError('Transaction revoked');
    return value ?? 0;
  }

  static void advanceDeliveryWatermarkV2(
    Map<String, String> staged, {
    required bool outgoing,
    required int sequence,
  }) {
    if (sequence <= 0 || sequence > 9007199254740991) {
      throw const FormatException('Invalid V2 delivery sequence');
    }
    final previous = _readWatermark(staged, outgoing);
    if (sequence == previous) return;
    if (sequence != previous + 1) throw StateError('Invalid V2 sequence order');
    staged[_watermarkKey(outgoing)] = sequence.toString();
  }

  /// Stop this live transaction before deleting its encrypted record.
  Future<void> revoke(Future<void> Function(String key) delete) {
    _locallyRevoked = true;
    _revocationEpochs[_key] = (_revocationEpochs[_key] ?? 0) + 1;
    return _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
      await delete(_key);
      if (await read(_key) != null)
        throw StateError('Revocation not confirmed');
    });
  }

  /// The callback must use ONLY the staged state, not the live Signal store.
  /// No ACK should be sent until this returns successfully.
  Future<String> receive(
    String id,
    Future<String> Function(Map<String, String> staged) process,
  ) => _operation(id, false, process);

  /// Outgoing ciphertext and updated ratchet commit together. Separate receipt
  /// namespace: a peer's incoming ID cannot collide with a local outgoing ID.
  Future<String> send(
    String id,
    Future<String> Function(Map<String, String> staged) process,
  ) => _operation(id, true, process);

  static String _sequenceReceiptId(int sequence) {
    if (sequence <= 0 || sequence > 9007199254740991) {
      throw const FormatException('Invalid V2 delivery sequence');
    }
    return 'v2seq_${sequence.toString().padLeft(16, '0')}';
  }

  Future<String> processDeliveryV2({
    required int sequence,
    required bool outgoing,
    required Future<String> Function(Map<String, String>) process,
  }) {
    final id = _sequenceReceiptId(sequence);
    return _operation(id, outgoing, (staged) async {
      final previous = _readWatermark(staged, outgoing);
      if (sequence != previous + 1) {
        throw StateError('Invalid V2 sequence order or replay');
      }
      final receipt = await process(staged);
      advanceDeliveryWatermarkV2(
        staged,
        outgoing: outgoing,
        sequence: sequence,
      );
      return receipt;
    });
  }

  Future<bool> retireDeliveryV2({
    required int sequence,
    required bool outgoing,
  }) => _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
    if (_revoked) throw StateError('Transaction revoked');
    final id = _sequenceReceiptId(sequence);
    final receiptId = outgoing ? 'out:$id' : id;
    if (_revoked) throw StateError('Transaction revoked');
    final raw = await read(_key);
    if (raw == null) return false;
    final obj = _decode(raw);
    final state = Map<String, String>.from(obj['state'] as Map);
    final receipts = Map<String, String>.from(obj['receipts'] as Map);
    final retired = _retired(obj);
    if (sequence > _readWatermark(state, outgoing)) return false;
    if (!receipts.containsKey(receiptId)) return true;
    receipts.remove(receiptId);
    await _commit(state, receipts, retired);
    return true;
  });

  /// Read a committed snapshot under the transaction lock without writing.
  Future<T?> inspectState<T>(Future<T> Function(Map<String, String>) inspect) =>
      _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
        if (_revoked) throw StateError('Transaction revoked');
        final raw = await read(_key);
        if (raw == null) return null;
        final obj = _decode(raw);
        _retired(obj);
        Map<String, String>.from(obj['receipts'] as Map);
        return await inspect(Map<String, String>.from(obj['state'] as Map));
      });

  /// Update key state without creating a message receipt. Uses the same lock.
  Future<String> updateState(
    Future<String> Function(Map<String, String>) process,
  ) => _operation(null, false, process);

  /// Retire only after the caller has durably stored the message and confirmed
  /// server acknowledgement (or accepted outgoing ciphertext). Retired IDs
  /// must never be processed again, even after restart. No automatic eviction.
  Future<bool> retireConfirmed(String id, {required bool outgoing}) =>
      _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
        if (!RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(id)) {
          throw const FormatException('Invalid receipt id');
        }
        final receiptId = outgoing ? 'out:$id' : id;
        if (_revoked) throw StateError('Transaction revoked');
        final raw = await read(_key);
        if (raw == null) return false;
        final obj = _decode(raw);
        final receipts = Map<String, String>.from(obj['receipts'] as Map);
        final retired = _retired(obj);
        if (retired.contains(receiptId)) return true;
        if (!receipts.containsKey(receiptId)) return false;
        if (retired.length >= 16384)
          throw StateError('Retirement capacity reached');
        receipts.remove(receiptId);
        retired.add(receiptId);
        await _commit(
          Map<String, String>.from(obj['state'] as Map),
          receipts,
          retired,
        );
        return true;
      });

  /// Read committed, not-yet-retired incoming receipts in commit order.
  /// The caller must restore idempotent history before retrying an ACK.
  Future<Map<String, String>> pendingIncoming() =>
      _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
        if (_revoked) throw StateError('Transaction revoked');
        final raw = await read(_key);
        if (raw == null) return <String, String>{};
        final obj = _decode(raw);
        _retired(obj);
        final receipts = Map<String, String>.from(obj['receipts'] as Map);
        return Map<String, String>.unmodifiable(
          Map.fromEntries(
            receipts.entries.where((e) => !e.key.startsWith('out:')),
          ),
        );
      });

  /// Recover unconfirmed outgoing receipts in original commit order.
  Future<Map<String, String>> pendingOutgoingReceipts() =>
      _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
        if (_revoked) throw StateError('Transaction revoked');
        final raw = await read(_key);
        if (raw == null) return <String, String>{};
        final obj = _decode(raw);
        _retired(obj);
        final receipts = Map<String, String>.from(obj['receipts'] as Map);
        return Map<String, String>.unmodifiable(
          Map.fromEntries(
            receipts.entries
                .where((e) => e.key.startsWith('out:'))
                .map((e) => MapEntry(e.key.substring(4), e.value)),
          ),
        );
      });

  /// Read the exact committed outgoing receipt for a retry.
  Future<String?> pendingOutgoing(String id) =>
      _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
        if (!RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(id)) {
          throw const FormatException('Invalid receipt id');
        }
        if (_revoked) throw StateError('Transaction revoked');
        final raw = await read(_key);
        if (raw == null) return null;
        final obj = _decode(raw);
        if (_retired(obj).contains('out:$id')) {
          throw StateError('Receipt already retired');
        }
        return Map<String, String>.from(obj['receipts'] as Map)['out:$id'];
      });

  Map<String, dynamic> _decode(String raw) {
    final obj = jsonDecode(raw);
    if (obj is! Map<String, dynamic> ||
        obj['v'] != 1 ||
        obj['state'] is! Map ||
        obj['receipts'] is! Map) {
      throw const FormatException('Invalid transaction record');
    }
    return obj;
  }

  Set<String> _retired(Map<String, dynamic> obj) {
    if (!obj.containsKey('retired')) return {};
    final raw = obj['retired'];
    if (raw is! List ||
        raw.length > 16384 ||
        raw.any(
          (id) =>
              id is! String ||
              !RegExp(r'^(out:)?[a-zA-Z0-9_-]{6,120}$').hasMatch(id),
        )) {
      throw const FormatException('Invalid retired receipts');
    }
    final ids = Set<String>.from(raw);
    if (ids.length != raw.length ||
        ids.any((id) => (obj['receipts'] as Map).containsKey(id))) {
      throw const FormatException('Conflicting retired receipts');
    }
    return ids;
  }

  Future<void> _commit(
    Map<String, String> state,
    Map<String, String> receipts,
    Set<String> retired,
  ) async {
    if (_revoked) throw StateError('Transaction revoked');
    final next = jsonEncode({
      'v': 1,
      'state': state,
      'receipts': receipts,
      if (retired.isNotEmpty) 'retired': retired.toList(),
    });
    if (utf8.encode(next).length > 4 * 1024 * 1024) {
      throw StateError('Transaction capacity reached');
    }
    await write(_key, next);
    if (await read(_key) != next) throw StateError('Commit readback failed');
  }

  Future<String> _operation(
    String? id,
    bool outgoing,
    Future<String> Function(Map<String, String> staged) process,
  ) => _locks.putIfAbsent(_key, Lock.new).synchronized(() async {
    if (_revoked) throw StateError('Transaction revoked');
    if (id != null && !RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(id)) {
      throw const FormatException('Invalid receipt id');
    }
    final receiptId = id == null ? null : (outgoing ? 'out:$id' : id);
    if (_revoked) throw StateError('Transaction revoked');
    final raw = await read(_key);
    final Map<String, String> state;
    final Map<String, String> receipts;
    final Set<String> retired;
    if (raw == null) {
      state = {};
      receipts = {};
      retired = {};
    } else {
      final obj = _decode(raw);
      retired = _retired(obj);
      state = Map<String, String>.from(obj['state'] as Map);
      receipts = Map<String, String>.from(obj['receipts'] as Map);
    }
    if (receiptId != null && retired.contains(receiptId)) {
      throw StateError('Receipt already retired');
    }
    if (receiptId != null && receipts.containsKey(receiptId))
      return receipts[receiptId]!;
    if (receiptId != null && receipts.length >= 512)
      throw StateError('Receipt capacity reached');
    final staged = Map<String, String>.from(state);
    final message = await process(staged);
    if (receiptId != null) receipts[receiptId] = message;
    await _commit(staged, receipts, retired);
    return message;
  });
}
