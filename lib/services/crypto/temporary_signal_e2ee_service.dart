import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal/libsignal.dart';
import 'package:synchronized/synchronized.dart';

import 'signal_secure_store.dart';
import '../temporary_receive_transaction.dart';
import '../temporary_trust_message.dart';

class E2eeSessionMissing implements Exception {
  const E2eeSessionMissing(this.peerId);
  final String peerId;
}

class E2eeSafetyNumber {
  const E2eeSafetyNumber({required this.display, required this.scannable});

  final String display;
  final String scannable;
}

/// One-device Signal Protocol transport for private text messages.
///
/// The service never logs plaintext, keys, or ciphertext. Operations are
/// serialized per peer so two sends cannot advance the same ratchet in
/// parallel from an identical state.
class TemporarySignalE2eeService {
  // The caller must supply the stable ID of the authenticated account.
  // Temporary session roles alone are not sufficient to scope local keys.
  TemporarySignalE2eeService({required String accountId})
    : _accountId = accountId.trim() {
    if (_accountId.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId', 'Account ID is empty');
    }
  }

  final String _accountId;

  // This is a STORAGE namespace, not a Signal protocol address. The latter
  // remains temp:<sessionId>:<role> for wire compatibility.
  // Legacy unscoped keys are deliberately neither read nor deleted here.
  static String storageIdentityForLocalIdentity(
    String accountId,
    String localId,
  ) {
    final owner = accountId.trim();
    final identity = localId.trim();
    if (owner.isEmpty) {
      throw const FormatException('Missing account scope');
    }
    if (!RegExp(r'^temp:[a-f0-9]{48}:(owner|guest)$').hasMatch(identity)) {
      throw const FormatException('Invalid temporary Signal identity');
    }
    final accountScope = base64Url.encode(utf8.encode(owner));
    return 'temp-account:$accountScope:$identity';
  }

  static String identityForSession(String sessionId, String role) {
    final id = sessionId.trim().toLowerCase();
    final normalizedRole = role.trim().toLowerCase();

    if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(id)) {
      throw const FormatException('Invalid temporary session id');
    }

    if (normalizedRole != 'owner' && normalizedRole != 'guest') {
      throw const FormatException('Invalid temporary contact role');
    }

    return 'temp:$id:$normalizedRole';
  }

  static String peerIdentityForSession(String sessionId, String role) {
    final normalizedRole = role.trim().toLowerCase();

    if (normalizedRole == 'owner') {
      return identityForSession(sessionId, 'guest');
    }

    if (normalizedRole == 'guest') {
      return identityForSession(sessionId, 'owner');
    }

    throw const FormatException('Invalid temporary contact role');
  }

  static const deviceId = 1;
  static const _targetPreKeyCount = 24;

  bool _libraryReady = false;
  String? _localId;
  SignalSecureStore? _store;
  final Map<String, Lock> _peerLocks = <String, Lock>{};

  bool get isReady => _libraryReady && _store != null && _localId != null;

  /// Read-only recovery gate. Never calls ensureIdentity or creates a ratchet.
  /// A server-approved chat without both local records is not restored.
  Future<bool> hasExistingRecoveryState(String sessionId, String role) async {
    final localId = identityForSession(sessionId, role);
    final peerId = peerIdentityForSession(sessionId, role);
    final store = SignalSecureStore(
      storageIdentityForLocalIdentity(_accountId, localId),
    );
    try {
      if (!await store.hasLocalIdentity()) return false;
      final address = ProtocolAddress(name: peerId, deviceId: deviceId);
      return await store.containsSession(address);
    } catch (_) {
      return false; // A corrupted or inaccessible store cannot authorize recovery.
    }
  }

  Future<void> initializeForIdentity(String localId) async {
    final identity = localId.trim();
    if (identity.isEmpty) throw ArgumentError('Local identity is empty');
    if (!_libraryReady) {
      await LibSignal.init();
      _libraryReady = true;
    }
    if (_localId == identity && _store != null) return;
    _localId = identity;
    _store = SignalSecureStore(
      storageIdentityForLocalIdentity(_accountId, identity),
    );
    await _store!.ensureIdentity();
    await _store!.ensureRegistrationId();
    await _ensurePreKeys();
  }

  Lock _lockFor(String peerId) =>
      _peerLocks.putIfAbsent(peerId.trim(), Lock.new);

  Future<void> _ensurePreKeys() => _ensurePreKeysIn(_requireStore());

  Future<void> _ensurePreKeysIn(SignalSecureStore store) async {
    final identity = await store.ensureIdentity();
    final now = BigInt.from(DateTime.now().toUtc().millisecondsSinceEpoch);

    final signedIds = await store.getAllSignedPreKeyIds();
    if (signedIds.isEmpty) {
      final id = 1;
      final privateKey = PrivateKey.generate();
      final publicKey = privateKey.getPublicKey();
      final signature = identity.sign(message: publicKey.serialize());
      await store.storeSignedPreKey(
        id,
        SignedPreKeyRecord(
          id: id,
          timestamp: now,
          publicKey: publicKey,
          privateKey: privateKey,
          signature: signature,
        ),
      );
    }

    final preKeyIds = await store.getAllPreKeyIds();
    var nextPreKeyId = preKeyIds.isEmpty
        ? 1
        : preKeyIds.reduce((a, b) => a > b ? a : b) + 1;
    while ((await store.getAllPreKeyIds()).length < _targetPreKeyCount) {
      final privateKey = PrivateKey.generate();
      await store.storePreKey(
        nextPreKeyId,
        PreKeyRecord(
          id: nextPreKeyId,
          publicKey: privateKey.getPublicKey(),
          privateKey: privateKey,
        ),
      );
      nextPreKeyId++;
    }

    final kyberIds = await store.getAllKyberPreKeyIds();
    var nextKyberId = kyberIds.isEmpty
        ? 1
        : kyberIds.reduce((a, b) => a > b ? a : b) + 1;
    while ((await store.getAllKyberPreKeyIds()).length < _targetPreKeyCount) {
      final keyPair = KyberKeyPair.generate();
      final publicKey = keyPair.getPublicKey();
      final signature = identity.sign(message: publicKey.serialize());
      await store.storeKyberPreKey(
        nextKyberId,
        KyberPreKeyRecord.create(
          id: nextKyberId,
          timestamp: now,
          keyPair: keyPair,
          signature: signature,
        ),
      );
      nextKyberId++;
    }
  }

  Future<Map<String, dynamic>> createPublicBundle() async {
    return _createPublicBundleIn(_requireStore());
  }

  Future<Map<String, dynamic>> _createPublicBundleIn(
    SignalSecureStore store,
  ) async {
    await _ensurePreKeysIn(store);
    final identity = await store.ensureIdentity();
    final signedId = (await store.getAllSignedPreKeyIds()).last;
    final signed = await store.loadSignedPreKey(signedId);
    if (signed == null) throw StateError('Signed pre-key missing');

    final preKeys = <Map<String, dynamic>>[];
    for (final id in await store.getAllPreKeyIds()) {
      final record = await store.loadPreKey(id);
      if (record != null) {
        preKeys.add({'id': id, 'publicKey': base64Encode(record.publicKey())});
      }
    }
    final kyberPreKeys = <Map<String, dynamic>>[];
    for (final id in await store.getAllKyberPreKeyIds()) {
      final record = await store.loadKyberPreKey(id);
      if (record != null) {
        kyberPreKeys.add({
          'id': id,
          'publicKey': base64Encode(record.getPublicKey().serialize()),
          'signature': base64Encode(record.signature()),
        });
      }
    }

    return {
      'protocol': 'signal-pqxdh-double-ratchet',
      'version': 2,
      'deviceId': deviceId,
      'registrationId': await store.ensureRegistrationId(),
      'identityKey': base64Encode(identity.publicKey),
      'signedPreKey': {
        'id': signedId,
        'publicKey': base64Encode(signed.publicKey()),
        'signature': base64Encode(signed.signature()),
      },
      'preKeys': preKeys,
      'kyberPreKeys': kyberPreKeys,
    };
  }

  Future<void> processRemoteBundle(
    String peerId,
    Map<String, dynamic> data,
  ) async {
    final remote = peerId.trim();
    if (remote.isEmpty) throw const FormatException('Missing peer identity');
    await _lockFor(remote).synchronized(() async {
      final store = _requireStore();
      final signed = Map<String, dynamic>.from(data['signedPreKey'] as Map);
      final pre = Map<String, dynamic>.from(data['preKey'] as Map);
      final kyber = Map<String, dynamic>.from(data['kyberPreKey'] as Map);
      final bundle = PreKeyBundle(
        registrationId: _positiveInt(data['registrationId']),
        deviceId: _positiveInt(data['deviceId']),
        preKeyId: _positiveInt(pre['id']),
        preKeyPublic: base64Decode(pre['publicKey'].toString()),
        signedPreKeyId: _positiveInt(signed['id']),
        signedPreKeyPublic: base64Decode(signed['publicKey'].toString()),
        signedPreKeySignature: base64Decode(signed['signature'].toString()),
        identityKey: base64Decode(data['identityKey'].toString()),
        kyberPreKeyId: _positiveInt(kyber['id']),
        kyberPreKeyPublic: base64Decode(kyber['publicKey'].toString()),
        kyberPreKeySignature: base64Decode(kyber['signature'].toString()),
      );
      final builder = SessionBuilder(
        localAddress: ProtocolAddress(name: _localId!, deviceId: deviceId),
        sessionStore: store,
        identityKeyStore: store,
      );
      await builder.processPreKeyBundle(
        ProtocolAddress(name: remote, deviceId: _positiveInt(data['deviceId'])),
        bundle,
      );
    });
  }

  Future<E2eeSafetyNumber> safetyNumber(String peerId) async {
    final remote = peerId.trim();
    final local = _localId?.trim() ?? '';
    if (remote.isEmpty || local.isEmpty) {
      throw StateError('E2EE identity is unavailable');
    }
    final store = _requireStore();
    final localIdentity = await store.ensureIdentity();
    final remoteIdentity = await store.getIdentity(
      ProtocolAddress(name: remote, deviceId: deviceId),
    );
    if (remoteIdentity == null) {
      throw E2eeSessionMissing(remote);
    }
    final fingerprint = Fingerprint(
      iterations: 5200,
      version: 2,
      localIdentifier: utf8.encode(local),
      localPublicKey: localIdentity.publicKey,
      remoteIdentifier: utf8.encode(remote),
      remotePublicKey: remoteIdentity.serialize(),
    );
    final rawDisplay = fingerprint.displayString().replaceAll(' ', '');
    final groups = <String>[];
    for (var index = 0; index < rawDisplay.length; index += 5) {
      final end = index + 5 < rawDisplay.length ? index + 5 : rawDisplay.length;
      groups.add(rawDisplay.substring(index, end));
    }
    return E2eeSafetyNumber(
      display: groups.join(' '),
      scannable:
          'spartan-e2ee:v1:${base64Url.encode(fingerprint.scannableEncoding())}',
    );
  }

  /// Forgets a peer after the user explicitly disables protection for that
  /// chat. This is required when the peer reinstalled the app or changed
  /// phones and therefore has a new Signal identity.
  Future<void> resetPeerSession(String peerId) async {
    final remote = peerId.trim();
    if (remote.isEmpty || _store == null) return;
    await _lockFor(remote).synchronized(() async {
      final address = ProtocolAddress(name: remote, deviceId: deviceId);
      await _store!.deleteSession(address);
      await _store!.deleteRemoteIdentity(address);
    });
  }

  Future<Map<String, dynamic>> encrypt(
    String peerId,
    Map<String, dynamic> plaintext,
  ) async {
    final remote = peerId.trim();
    return _lockFor(remote).synchronized(() async {
      final store = _requireStore();
      final address = ProtocolAddress(name: remote, deviceId: deviceId);
      if (!await store.containsSession(address)) {
        throw E2eeSessionMissing(remote);
      }
      final cipher = _cipher(store);
      final result = await cipher.encrypt(
        address,
        Uint8List.fromList(utf8.encode(jsonEncode(plaintext))),
      );
      return {
        'e2ee': true,
        'e2eeVersion': 2,
        'e2eeProtocol': 'signal',
        'cipherType': result.type.value,
        'ciphertext': base64Encode(result.ciphertext),
      };
    });
  }

  Future<Map<String, dynamic>> decrypt(
    String peerId,
    Map<String, dynamic> envelope,
  ) async {
    final remote = peerId.trim();
    return _lockFor(remote).synchronized(() async {
      final store = _requireStore();
      final rawType = int.tryParse(envelope['cipherType']?.toString() ?? '');
      final encoded = envelope['ciphertext']?.toString() ?? '';
      if (rawType == null || encoded.isEmpty) {
        throw const FormatException('Incomplete Signal envelope');
      }
      final ciphertext = CiphertextMessage(
        type: CiphertextMessageType.fromValue(rawType),
        ciphertext: base64Decode(encoded),
      );
      final decoded = await _cipher(
        store,
      ).decrypt(ProtocolAddress(name: remote, deviceId: deviceId), ciphertext);
      final value = jsonDecode(utf8.decode(decoded));
      if (value is! Map) throw const FormatException('Invalid E2EE payload');
      unawaited(_ensurePreKeys());
      return Map<String, dynamic>.from(value);
    });
  }

  /// Recovery must inspect the original staged identity and peer ratchet.
  /// Never initialize, repair, or write keys in this check.
  Future<bool> hasExistingStagedRecoveryState({
    required String sessionId,
    required String role,
    required TemporaryReceiveTransaction transaction,
  }) async {
    try {
      final local = identityForSession(sessionId, role);
      final peer = peerIdentityForSession(sessionId, role);
      final scope = storageIdentityForLocalIdentity(_accountId, local);
      if (transaction.scope != scope) return false;
      await LibSignal.init();
      return await transaction.inspectState<bool>((state) async {
            final store = SignalSecureStore.stagedTemporary(scope, state);
            if (!await store.hasLocalIdentity()) return false;
            await store.readExistingIdentityForTransfer();
            final address = ProtocolAddress(name: peer, deviceId: deviceId);
            return await store.loadSession(address) != null;
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Bootstrap a fresh staged identity without touching the legacy store.
  /// Existing sessions must not be migrated by this method.
  Future<Map<String, dynamic>> createStagedPublicBundle({
    required String sessionId,
    required String role,
    required TemporaryReceiveTransaction transaction,
  }) async {
    final local = identityForSession(sessionId, role);
    final scope = storageIdentityForLocalIdentity(_accountId, local);
    if (transaction.scope != scope) throw const FormatException('Wrong scope');
    await LibSignal.init();
    final result = await transaction.updateState((state) async {
      final store = SignalSecureStore.stagedTemporary(scope, state);
      return jsonEncode(await _createPublicBundleIn(store));
    });
    return Map<String, dynamic>.from(jsonDecode(result) as Map);
  }

  /// Establish a peer ratchet within the same transaction as staged sends.
  /// Do not replace an existing ratchet or create a missing local identity.
  Future<void> processStagedRemoteBundle({
    required String sessionId,
    required String role,
    required Map<String, dynamic> data,
    required TemporaryReceiveTransaction transaction,
  }) async {
    final local = identityForSession(sessionId, role);
    final peer = peerIdentityForSession(sessionId, role);
    final scope = storageIdentityForLocalIdentity(_accountId, local);
    if (transaction.scope != scope || data['deviceId'] != deviceId) {
      throw const FormatException('Wrong staged bundle scope');
    }
    await LibSignal.init();
    await transaction.updateState((state) async {
      final store = SignalSecureStore.stagedTemporary(scope, state);
      if (!await store.hasLocalIdentity())
        throw StateError('Missing local identity');
      final address = ProtocolAddress(name: peer, deviceId: deviceId);
      if (await store.containsSession(address)) return 'existing';
      final signed = Map<String, dynamic>.from(data['signedPreKey'] as Map);
      final pre = Map<String, dynamic>.from(data['preKey'] as Map);
      final kyber = Map<String, dynamic>.from(data['kyberPreKey'] as Map);
      final bundle = PreKeyBundle(
        registrationId: _positiveInt(data['registrationId']),
        deviceId: deviceId,
        preKeyId: _positiveInt(pre['id']),
        preKeyPublic: base64Decode(pre['publicKey'].toString()),
        signedPreKeyId: _positiveInt(signed['id']),
        signedPreKeyPublic: base64Decode(signed['publicKey'].toString()),
        signedPreKeySignature: base64Decode(signed['signature'].toString()),
        identityKey: base64Decode(data['identityKey'].toString()),
        kyberPreKeyId: _positiveInt(kyber['id']),
        kyberPreKeyPublic: base64Decode(kyber['publicKey'].toString()),
        kyberPreKeySignature: base64Decode(kyber['signature'].toString()),
      );
      await SessionBuilder(
        localAddress: ProtocolAddress(name: local, deviceId: deviceId),
        sessionStore: store,
        identityKeyStore: store,
      ).processPreKeyBundle(address, bundle);
      return 'initialized';
    });
  }

  /// Transactional receiver for an already initialized staged identity.
  /// Not used by legacy sessions. No platform-store fallback or background writes.
  Future<Map<String, dynamic>> receiveStaged({
    required String sessionId,
    required String role,
    required String messageId,
    required Map<String, dynamic> envelope,
    required TemporaryReceiveTransaction transaction,
    int? sequence,
  }) async {
    final local = identityForSession(sessionId, role);
    final peer = peerIdentityForSession(sessionId, role);
    final scope = storageIdentityForLocalIdentity(_accountId, local);
    if (transaction.scope != scope ||
        envelope['sessionId'] != sessionId ||
        envelope['role'] != role ||
        envelope['messageId'] != messageId ||
        envelope['e2ee'] != true ||
        envelope['e2eeVersion'] != 2 ||
        envelope['e2eeProtocol'] != 'signal') {
      throw const FormatException('Invalid staged receive scope');
    }
    if (sequence != null &&
        (sequence <= 0 ||
            sequence > 9007199254740991 ||
            envelope['sequence'] != sequence ||
            envelope['sequence'] is! int))
      throw const FormatException('Invalid V2 sequence');
    if (sequence == null && envelope.containsKey('sequence'))
      throw const FormatException('Unexpected V2 envelope');
    final time = envelope['time'];
    if (time is! String || DateTime.tryParse(time) == null) {
      throw const FormatException('Invalid staged message time');
    }
    final rawType = envelope['cipherType'];
    final encoded = envelope['ciphertext'];
    if ((rawType != 2 && rawType != 3) ||
        rawType is! int ||
        encoded is! String ||
        encoded.isEmpty ||
        encoded.length > 1024 * 1024) {
      throw const FormatException('Invalid staged ciphertext');
    }
    final bytes = base64Decode(encoded);
    await LibSignal.init();
    Future<String> process(Map<String, String> state) async {
      final store = SignalSecureStore.stagedTemporary(scope, state);
      if (!await store.hasLocalIdentity()) {
        throw StateError('Staged identity not initialized');
      }
      final cipher = SessionCipher(
        localAddress: ProtocolAddress(name: local, deviceId: deviceId),
        sessionStore: store,
        identityKeyStore: store,
        preKeyStore: store,
        signedPreKeyStore: store,
        kyberPreKeyStore: store,
      );
      final decoded = await cipher.decrypt(
        ProtocolAddress(name: peer, deviceId: deviceId),
        CiphertextMessage(
          type: CiphertextMessageType.fromValue(rawType),
          ciphertext: bytes,
        ),
      );
      final value = jsonDecode(utf8.decode(decoded));
      if (value is! Map ||
          value['sessionId'] != sessionId ||
          value['messageId'] != messageId ||
          value['time'] != time ||
          (sequence != null &&
              (value['sequence'] is! int || value['sequence'] != sequence)) ||
          (sequence == null && value.containsKey('sequence')) ||
          value['text'] is! String ||
          !TemporaryTrustMessage.validDeliveryText(
            value['text'] as String,
            allowHd: sequence != null,
          )) {
        throw const FormatException('Staged E2EE envelope mismatch');
      }
      return jsonEncode({
        'cipherType': rawType,
        'ciphertext': encoded,
        'time': time,
        'payload': value,
      });
    }

    final receipt = sequence == null
        ? await transaction.receive(messageId, process)
        : await transaction.processDeliveryV2(
            sequence: sequence,
            outgoing: false,
            process: process,
          );
    final saved = jsonDecode(receipt);
    if (saved is! Map ||
        saved['cipherType'] != rawType ||
        saved['ciphertext'] != encoded ||
        saved['time'] != time ||
        saved['payload'] is! Map) {
      throw const FormatException('Staged receipt conflict');
    }
    final payload = Map<String, dynamic>.from(saved['payload'] as Map);
    if (payload['sessionId'] != sessionId ||
        payload['messageId'] != messageId ||
        payload['time'] != time ||
        (sequence != null && payload['sequence'] != sequence) ||
        (sequence == null && payload.containsKey('sequence')))
      throw const FormatException('Staged receipt identity conflict');
    return payload;
  }

  /// Encrypt through the same staged state and lock as receiveStaged.
  /// Retries return the committed ciphertext, never advance the ratchet again.
  /// Not connected to the legacy transport or platform-store identity.
  Future<Map<String, dynamic>> sendStaged({
    required String sessionId,
    required String role,
    required String messageId,
    required String time,
    required String text,
    required TemporaryReceiveTransaction transaction,
    int? sequence,
  }) async {
    final local = identityForSession(sessionId, role);
    final peer = peerIdentityForSession(sessionId, role);
    final scope = storageIdentityForLocalIdentity(_accountId, local);
    if (transaction.scope != scope ||
        DateTime.tryParse(time) == null ||
        !TemporaryTrustMessage.validDeliveryText(
          text,
          allowHd: sequence != null,
        )) {
      throw const FormatException('Invalid staged send');
    }
    if (sequence != null && (sequence <= 0 || sequence > 9007199254740991))
      throw const FormatException('Invalid V2 sequence');
    final payload = <String, dynamic>{
      'sessionId': sessionId,
      'messageId': messageId,
      if (sequence != null) 'sequence': sequence,
      'time': time,
      'text': text,
    };
    await LibSignal.init();
    Future<String> process(Map<String, String> state) async {
      final store = SignalSecureStore.stagedTemporary(scope, state);
      final address = ProtocolAddress(name: peer, deviceId: deviceId);
      if (!await store.hasLocalIdentity() ||
          !await store.containsSession(address)) {
        throw E2eeSessionMissing(peer);
      }
      final cipher = SessionCipher(
        localAddress: ProtocolAddress(name: local, deviceId: deviceId),
        sessionStore: store,
        identityKeyStore: store,
        preKeyStore: store,
        signedPreKeyStore: store,
        kyberPreKeyStore: store,
      );
      final result = await cipher.encrypt(
        address,
        Uint8List.fromList(utf8.encode(jsonEncode(payload))),
      );
      return jsonEncode({
        'payload': payload,
        'envelope': {
          'e2ee': true,
          'e2eeVersion': 2,
          'e2eeProtocol': 'signal',
          'cipherType': result.type.value,
          'ciphertext': base64Encode(result.ciphertext),
          'sessionId': sessionId,
          'messageId': messageId,
          'time': time,
          if (sequence != null) 'sequence': sequence,
        },
      });
    }

    final receipt = sequence == null
        ? await transaction.send(messageId, process)
        : await transaction.processDeliveryV2(
            sequence: sequence,
            outgoing: true,
            process: process,
          );
    final saved = jsonDecode(receipt);
    if (saved is! Map ||
        saved['payload'] is! Map ||
        saved['envelope'] is! Map ||
        (saved['payload'] as Map).length != payload.length ||
        payload.entries.any(
          (e) => (saved['payload'] as Map)[e.key] != e.value,
        )) {
      throw const FormatException('Staged send receipt conflict');
    }
    return Map<String, dynamic>.from(saved['envelope'] as Map);
  }

  SessionCipher _cipher(SignalSecureStore store) => SessionCipher(
    localAddress: ProtocolAddress(name: _localId!, deviceId: deviceId),
    sessionStore: store,
    identityKeyStore: store,
    preKeyStore: store,
    signedPreKeyStore: store,
    kyberPreKeyStore: store,
  );

  SignalSecureStore _requireStore() {
    final store = _store;
    if (store == null || _localId == null) {
      throw StateError('Signal E2EE is not initialized');
    }
    return store;
  }

  int _positiveInt(Object? value) {
    final parsed = int.tryParse(value?.toString() ?? '');
    if (parsed == null || parsed <= 0) {
      throw const FormatException('Invalid E2EE key id');
    }
    return parsed;
  }
}
