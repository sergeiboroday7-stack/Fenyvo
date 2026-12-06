import 'chat_mute_store.dart';

import 'package:synchronized/synchronized.dart' as enigma_sync;

import 'enigma_session_lifetime.dart';
import 'temporary_trust_message.dart';

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'crypto/temporary_signal_e2ee_service.dart';
import 'temporary_receive_transaction.dart';
import 'temporary_chat_history_store.dart';

/// Metadata only. Never stores plaintext messages, Signal secrets or server
/// authorization decisions. A saved entry must be re-authorized by the server
/// after authentication and before it is shown as an active chat.
class TemporaryRecoveryEntry {
  const TemporaryRecoveryEntry({
    required this.sessionId,
    required this.role,
    required this.expiresAt,
    this.invitationToken,
    this.localAlias,
    this.deliveryVersion = 0,
    this.deliveryProtocolVersion = 1,
    this.unlimited = false,
  });

  final String sessionId;
  final String role;
  final int deliveryVersion;
  final DateTime expiresAt;
  final int deliveryProtocolVersion;
  final bool unlimited;
  DateTime? get actualExpiry => unlimited ? null : expiresAt;

  /// An invitation is a bearer secret: stored only in platform secure storage.
  /// Only guests need it for the server's existing rejoin operation.
  final String? invitationToken;
  final String? localAlias;

  static final RegExp _session = RegExp(r'^[a-f0-9]{48}$');
  static final RegExp _token = RegExp(r'^[a-f0-9]{64}$');

  bool validAt(DateTime now) =>
      (deliveryVersion == 0 || deliveryVersion == 1) &&
      (localAlias == null ||
          (deliveryProtocolVersion == 2 &&
              TemporaryTrustMessage.normalizeAlias(localAlias!) ==
                  localAlias)) &&
      (deliveryProtocolVersion == 1 ||
          (deliveryProtocolVersion == 2 && deliveryVersion == 1)) &&
      (!unlimited || deliveryProtocolVersion == 2) &&
      _session.hasMatch(sessionId) &&
      (role == 'guest' || role == 'owner') &&
      (unlimited ||
          (expiresAt.isAfter(now) &&
              expiresAt.isBefore(now.add(const Duration(days: 31))))) &&
      (role == 'guest'
          ? invitationToken != null && _token.hasMatch(invitationToken!)
          : invitationToken == null);

  Map<String, Object> toJson() => <String, Object>{
    'id': sessionId,
    'role': role,
    'deliveryVersion': deliveryVersion,
    if (deliveryProtocolVersion == 2) 'deliveryProtocolVersion': 2,
    if (deliveryProtocolVersion == 2) 'unlimited': unlimited,
    'exp': unlimited ? '' : expiresAt.toUtc().toIso8601String(),
    if (invitationToken != null) 'token': invitationToken!,
    if (localAlias != null) 'localAlias': localAlias!,
  };

  static TemporaryRecoveryEntry? fromJson(Object? value, DateTime now) {
    if (value is! Map) return null;
    final id = value['id'];
    final role = value['role'];
    final exp = value['exp'];
    final token = value['token'];
    final alias = value['localAlias'];
    if (alias != null &&
        (alias is! String ||
            TemporaryTrustMessage.normalizeAlias(alias) != alias))
      return null;
    final mode = value.containsKey('deliveryVersion')
        ? value['deliveryVersion']
        : 0;
    if (mode is! int || (mode != 0 && mode != 1)) return null;
    if (id is! String ||
        role is! String ||
        exp is! String ||
        (token != null && token is! String))
      return null;
    final protocol = value.containsKey('deliveryProtocolVersion')
        ? value['deliveryProtocolVersion']
        : 1;
    if (protocol is! int || (protocol != 1 && protocol != 2)) return null;
    if (protocol == 1 && value.containsKey('unlimited')) return null;
    if (protocol == 2 && value['unlimited'] is! bool) return null;
    final unlimited = protocol == 2 && value['unlimited'] == true;
    if (unlimited && exp.isNotEmpty) return null;
    final expiresAt = unlimited
        ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
        : DateTime.tryParse(exp);
    if (expiresAt == null) return null;
    final entry = TemporaryRecoveryEntry(
      sessionId: id,
      role: role,
      expiresAt: expiresAt,
      invitationToken: token as String?,
      localAlias: alias as String?,
      deliveryVersion: mode,
      deliveryProtocolVersion: protocol,
      unlimited: unlimited,
    );
    return entry.validAt(now) ? entry : null;
  }
}

/// Pure codec for testing without platform channels.
class TemporaryRecoveryCodec {
  static List<TemporaryRecoveryEntry> confirmedV2(
    List<TemporaryRecoveryEntry> local,
    List<Map<String, dynamic>> server,
    DateTime now,
  ) {
    final matched = <TemporaryRecoveryEntry>[];
    final seen = <String>{};
    for (final entry in local) {
      if (entry.deliveryProtocolVersion != 2 || !entry.validAt(now)) continue;
      if (!seen.add(entry.sessionId)) return [];
      final rows = server
          .where((r) => r['sessionId'] == entry.sessionId)
          .toList();
      if (rows.length != 1 ||
          rows.single['role'] != entry.role ||
          rows.single['allowMessages'] != true)
        continue;
      final lifetime = EnigmaSessionLifetime.fromServer(rows.single, now);
      if (lifetime == null || lifetime.unlimited != entry.unlimited) continue;
      final expiry = lifetime.expiresAt;
      if (!entry.unlimited &&
          (expiry == null || !entry.expiresAt.isAtSameMomentAs(expiry)))
        continue;
      matched.add(entry);
    }
    return matched;
  }

  /// Avoid an arbitrary choice between multiple guest sessions. Owner
  /// entries are deliberately not candidates: owner access needs an explicit
  /// server-side restoration confirmation that is not available yet.
  static TemporaryRecoveryEntry? singleGuestCandidate(
    List<TemporaryRecoveryEntry> entries,
    DateTime now,
  ) {
    final guests = entries
        .where(
          (entry) =>
              entry.deliveryProtocolVersion == 1 &&
              entry.role == 'guest' &&
              entry.validAt(now),
        )
        .toList();
    return guests.length == 1 ? guests.single : null;
  }

  /// A guest may resume only when both secure local metadata and an
  /// authenticated server listing contain the same still-active session.
  /// An owner chat being active must not suppress guest recovery.
  /// Multiple eligible guests remain manual: never pick one arbitrarily.
  static TemporaryRecoveryEntry? confirmedGuest(
    List<TemporaryRecoveryEntry> local,
    List<Map<String, dynamic>> server,
    Set<String> activeSessionIds,
    DateTime now,
  ) {
    final authorized = <String, DateTime>{};
    final modes = <String, int>{};
    for (final record in server) {
      if (record.containsKey('deliveryProtocolVersion') &&
          record['deliveryProtocolVersion'] != 1)
        continue;
      final id = record['sessionId'];
      final role = record['role'];
      final rawExpiration = record['expiresAt'];
      final mode = record.containsKey('deliveryVersion')
          ? record['deliveryVersion']
          : 0;
      if (mode is! int || (mode != 0 && mode != 1)) continue;
      if (id is! String ||
          role != 'guest' ||
          rawExpiration is! String ||
          !RegExp(r'^[a-f0-9]{48}$').hasMatch(id))
        continue;
      final expiry = DateTime.tryParse(rawExpiration)?.toUtc();
      if (expiry != null && expiry.isAfter(now)) {
        authorized[id] = expiry;
        modes[id] = mode;
      }
    }
    final candidates = <TemporaryRecoveryEntry>[];
    for (final entry in local) {
      if (entry.deliveryProtocolVersion != 1 ||
          entry.role != 'guest' ||
          !entry.validAt(now) ||
          activeSessionIds.contains(entry.sessionId))
        continue;
      final expiry = authorized[entry.sessionId];
      if (expiry == null || modes[entry.sessionId] != entry.deliveryVersion)
        continue;
      final effectiveExpiry = entry.expiresAt.isBefore(expiry)
          ? entry.expiresAt
          : expiry;
      candidates.add(
        TemporaryRecoveryEntry(
          sessionId: entry.sessionId,
          role: 'guest',
          expiresAt: effectiveExpiry,
          invitationToken: entry.invitationToken,
          deliveryVersion: entry.deliveryVersion,
        ),
      );
    }
    return candidates.length == 1 ? candidates.single : null;
  }

  /// Select only owner records that are present both in this account's
  /// secure local metadata and in a fresh authenticated server listing.
  /// Neither source independently grants access. Keep all matching sessions.
  static List<TemporaryRecoveryEntry> confirmedOwners(
    List<TemporaryRecoveryEntry> local,
    List<Map<String, dynamic>> server,
    DateTime now,
  ) {
    final confirmed = <String, DateTime>{};
    final modes = <String, int>{};
    for (final record in server) {
      if (record.containsKey('deliveryProtocolVersion') &&
          record['deliveryProtocolVersion'] != 1)
        continue;
      final id = record['sessionId'];
      final role = record['role'];
      final rawExpiration = record['expiresAt'];
      final mode = record.containsKey('deliveryVersion')
          ? record['deliveryVersion']
          : 0;
      if (mode is! int || (mode != 0 && mode != 1)) continue;
      if (id is! String ||
          role != 'owner' ||
          rawExpiration is! String ||
          !RegExp(r'^[a-f0-9]{48}$').hasMatch(id))
        continue;
      final expiration = DateTime.tryParse(rawExpiration)?.toUtc();
      if (expiration == null || !expiration.isAfter(now)) continue;
      confirmed[id] = expiration;
      modes[id] = mode;
    }
    final matched = <TemporaryRecoveryEntry>[];
    final seen = <String>{};
    for (final entry in local) {
      if (entry.deliveryProtocolVersion != 1 ||
          entry.role != 'owner' ||
          !entry.validAt(now) ||
          !seen.add(entry.sessionId))
        continue;
      final expiration = confirmed[entry.sessionId];
      if (expiration == null || modes[entry.sessionId] != entry.deliveryVersion)
        continue;
      // The server is the ultimate authority on expiration.
      matched.add(
        TemporaryRecoveryEntry(
          sessionId: entry.sessionId,
          role: 'owner',
          deliveryVersion: entry.deliveryVersion,
          expiresAt: expiration,
        ),
      );
    }
    return matched;
  }

  /// Identify expired queued sessions before the ordinary decoder hides them.
  /// Ambiguous duplicate identities are never used for destructive cleanup.
  static List<TemporaryRecoveryEntry> expiredQueued(
    String? source,
    DateTime now,
  ) {
    if (source == null || source.isEmpty || source.length > 24000) return [];
    try {
      final data = jsonDecode(source);
      if (data is! Map || data['version'] != 1 || data['entries'] is! List)
        return [];
      final raw = data['entries'] as List;
      if (raw.length > 64) return [];
      final seen = <String>{};
      final expired = <TemporaryRecoveryEntry>[];
      for (final item in raw) {
        if (item is! Map || item['id'] is! String) return [];
        if (!seen.add(item['id'] as String)) return [];
        if (item['deliveryVersion'] != 1 || item['exp'] is! String) continue;
        if (item['unlimited'] == true) continue;
        final expiry = DateTime.tryParse(item['exp'] as String);
        if (expiry == null || expiry.isAfter(now)) continue;
        final entry = TemporaryRecoveryEntry.fromJson(
          item,
          expiry.subtract(const Duration(seconds: 1)),
        );
        if (entry != null && entry.deliveryVersion == 1 && !entry.unlimited)
          expired.add(entry);
      }
      return expired;
    } catch (_) {
      return [];
    }
  }

  static String encode(List<TemporaryRecoveryEntry> entries, DateTime now) {
    final valid = entries.where((entry) => entry.validAt(now)).toList();
    if (valid.length > 64) throw StateError('Too many temporary sessions');
    if (valid.map((entry) => entry.sessionId).toSet().length != valid.length) {
      throw StateError('Duplicate temporary session');
    }
    return jsonEncode(<String, Object>{
      'version': 1,
      'entries': valid.map((entry) => entry.toJson()).toList(),
    });
  }

  static List<TemporaryRecoveryEntry> decode(String? source, DateTime now) {
    if (source == null || source.isEmpty || source.length > 24000)
      return const [];
    try {
      final data = jsonDecode(source);
      if (data is! Map || data['version'] != 1 || data['entries'] is! List) {
        return const [];
      }
      final raw = data['entries'] as List;
      if (raw.length > 64) return const [];
      final entries = <TemporaryRecoveryEntry>[];
      final seen = <String>{};
      for (final item in raw) {
        final entry = TemporaryRecoveryEntry.fromJson(item, now);
        if (entry == null) continue;
        if (!seen.add(entry.sessionId)) return const [];
        entries.add(entry);
      }
      return entries;
    } catch (_) {
      return const [];
    }
  }
}

/// Account-bound secure storage. It intentionally does not send a rejoin or
/// register a chat in the UI; the server must authorize that separately.
class TemporaryRecoveryStore {
  static String _consentKey(String accountId) =>
      keyForAccount(accountId) + '.enigma_v2_consent';

  Future<List<Map<String, dynamic>>> _readConsentUnlocked(
    String accountId,
  ) async {
    final raw = await _storage.read(key: _consentKey(accountId));
    if (raw == null) return [];
    if (raw.length > 262144)
      throw const FormatException('Consent storage exceeds limit');
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.length > 128)
      throw const FormatException('Invalid consent storage');
    final rows = <Map<String, dynamic>>[];
    final now = DateTime.now().toUtc();
    final seen = <String>{};
    for (final item in decoded) {
      if (item is! Map) throw const FormatException('Invalid consent record');
      final row = Map<String, dynamic>.from(item);
      final role = row['role'];
      final alias = row['localAlias'];
      if (alias != null &&
          (alias is! String ||
              TemporaryTrustMessage.normalizeAlias(alias) != alias))
        throw const FormatException('Invalid consent alias');
      final id = row['id'];
      final expiry = DateTime.tryParse(row['expiresAt']?.toString() ?? '');
      if (row['version'] != 2 ||
          id is! String ||
          expiry == null ||
          (role != 'owner' && role != 'guest' && role != 'owner_invite') ||
          !RegExp(role == 'owner' ? r'^[a-f0-9]{32}$' : r'^[a-f0-9]{64}$')
              .hasMatch(id))
        throw const FormatException('Invalid consent identity');
      if (!seen.add(role.toString() + ':' + id))
        throw const FormatException('Duplicate consent');
      if (!expiry.isAfter(now)) continue;
      if (expiry.isAfter(now.add(const Duration(days: 31))))
        throw const FormatException('Invalid consent lifetime');
      rows.add(row);
    }
    return rows;
  }

  Future<void> _writeConsentUnlocked(
    String accountId,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.length > 128) throw StateError('Consent storage full');
    final key = _consentKey(accountId);
    if (rows.isEmpty) {
      await _storage.delete(key: key);
      if (await _storage.read(key: key) != null)
        throw StateError('Consent deletion verification failed');
      return;
    }
    final encoded = jsonEncode(rows);
    if (encoded.length > 262144) throw StateError('Consent storage full');
    await _storage.write(key: key, value: encoded);
    if (await _storage.read(key: key) != encoded)
      throw StateError('Consent persistence verification failed');
  }

  Future<void> saveV2Consent({
    required String accountId,
    required String role,
    required String id,
    required DateTime expiresAt,
    String? localAlias,
    String? ownerInviteToken,
    required bool Function() isCurrent,
  }) => _metadataLock.synchronized(() async {
    if (localAlias != null &&
        TemporaryTrustMessage.normalizeAlias(localAlias) != localAlias)
      throw const FormatException('Invalid alias');
    if (!isCurrent() ||
        (role != 'owner' && role != 'guest' && role != 'owner_invite') ||
        !RegExp(role == 'owner' ? r'^[a-f0-9]{32}$' : r'^[a-f0-9]{64}$')
            .hasMatch(id))
      throw const FormatException('Invalid consent');
    final now = DateTime.now().toUtc();
    if (!expiresAt.isAfter(now) ||
        expiresAt.isAfter(now.add(const Duration(days: 31))))
      throw const FormatException('Invalid consent expiry');
    final rows = await _readConsentUnlocked(accountId);
    if (!isCurrent()) throw StateError('Account changed');
    if (ownerInviteToken != null) {
      if (role != 'owner' ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(ownerInviteToken))
        throw const FormatException('Invalid owner invitation');
      final matches = rows
          .where(
            (row) =>
                row['role'] == 'owner_invite' && row['id'] == ownerInviteToken,
          )
          .toList();
      if (matches.isNotEmpty && matches.single['localAlias'] != localAlias)
        throw StateError('Invitation alias mismatch');
      rows.removeWhere(
        (row) => row['role'] == 'owner_invite' && row['id'] == ownerInviteToken,
      );
    }
    rows.removeWhere((r) => r['role'] == role && r['id'] == id);
    rows.add({
      'version': 2,
      'role': role,
      'id': id,
      'expiresAt': expiresAt.toUtc().toIso8601String(),
      if (localAlias != null) 'localAlias': localAlias,
    });
    await _writeConsentUnlocked(accountId, rows);
    if (!isCurrent()) throw StateError('Account changed');
  });

  Future<void> saveOwnerInvitationAlias({
    required String accountId,
    required String token,
    required DateTime expiresAt,
    required String alias,
    required bool Function() isCurrent,
  }) => saveV2Consent(
    accountId: accountId,
    role: 'owner_invite',
    id: token,
    expiresAt: expiresAt,
    localAlias: alias,
    isCurrent: isCurrent,
  );
  Future<String?> ownerInvitationAlias(String accountId, String token) async {
    final rows = await readV2Consent(accountId);
    final matches = rows
        .where((row) => row['role'] == 'owner_invite' && row['id'] == token)
        .toList();
    return matches.length == 1 ? matches.single['localAlias'] as String? : null;
  }

  Future<List<Map<String, dynamic>>> readV2Consent(String accountId) =>
      _metadataLock.synchronized(() async {
        final rows = await _readConsentUnlocked(accountId);
        await _writeConsentUnlocked(accountId, rows);
        return rows;
      });

  Future<void> removeV2Consent(String accountId, String role, String id) =>
      _metadataLock.synchronized(() async {
        final rows = await _readConsentUnlocked(accountId);
        rows.removeWhere((r) => r['role'] == role && r['id'] == id);
        await _writeConsentUnlocked(accountId, rows);
      });

  Future<TemporaryRecoveryEntry?> claimConfirmedV2({
    required String accountId,
    required Map<String, dynamic> confirmed,
    required bool Function() isCurrent,
  }) => _metadataLock.synchronized(() async {
    final now = DateTime.now().toUtc();
    if (!isCurrent() || confirmed['allowMessages'] != true) return null;
    final lifetime = EnigmaSessionLifetime.fromServer(confirmed, now);
    final id = confirmed['sessionId'];
    final role = confirmed['role'];
    final consentId = confirmed['consentId'];
    final approvedAt = DateTime.tryParse(
      confirmed['approvedAt']?.toString() ?? '',
    );
    if (lifetime == null ||
        id is! String ||
        !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
        (role != 'owner' && role != 'guest') ||
        consentId is! String ||
        approvedAt == null ||
        approvedAt.isAfter(now.add(const Duration(seconds: 30))))
      return null;
    final rows = await _readConsentUnlocked(accountId);
    final matches = rows
        .where((row) => row['role'] == role && row['id'] == consentId)
        .toList();
    if (matches.length != 1 || !isCurrent()) return null;
    final consentExpiry = DateTime.tryParse(
      matches.single['expiresAt'].toString(),
    );
    if (consentExpiry == null || !approvedAt.isBefore(consentExpiry))
      return null;
    final revoked = await _readRevocationsUnlocked(accountId);
    if (revoked.contains(id)) return null;
    final entries = <TemporaryRecoveryEntry>[...await _readUnlocked(accountId)];
    if (!isCurrent() ||
        entries.length >= 64 ||
        entries.any((entry) => entry.sessionId == id))
      return null;
    final entry = TemporaryRecoveryEntry(
      sessionId: id,
      role: role as String,
      expiresAt:
          lifetime.expiresAt ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      invitationToken: role == 'guest' ? consentId : null,
      localAlias: matches.single['localAlias'] as String?,
      deliveryVersion: 1,
      deliveryProtocolVersion: 2,
      unlimited: lifetime.unlimited,
    );
    if (!entry.validAt(now)) return null;
    entries.add(entry);
    await _saveUnlocked(accountId, entries);
    rows.removeWhere((row) => row['role'] == role && row['id'] == consentId);
    await _writeConsentUnlocked(accountId, rows);
    return isCurrent() ? entry : null;
  });

  static String _revocationKey(String accountId) =>
      keyForAccount(accountId) + '.pending_cleanup';

  Future<Set<String>> _readRevocationsUnlocked(String accountId) async {
    final raw = await _storage.read(key: _revocationKey(accountId));
    if (raw == null) return <String>{};
    if (raw.length > 262144)
      throw const FormatException('Invalid cleanup journal size');
    final value = jsonDecode(raw);
    if (value is! List || value.length > 4096)
      throw const FormatException('Invalid cleanup journal');
    final ids = <String>{};
    for (final id in value) {
      if (id is! String ||
          !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) ||
          !ids.add(id))
        throw const FormatException('Invalid cleanup identity');
    }
    return ids;
  }

  Future<void> _writeRevocationsUnlocked(
    String accountId,
    Set<String> ids,
  ) async {
    final key = _revocationKey(accountId);
    if (ids.length > 4096) throw StateError('Cleanup journal full');
    if (ids.isEmpty) {
      await _storage.delete(key: key);
      if (await _storage.read(key: key) != null)
        throw StateError('Cleanup journal deletion failed');
      return;
    }
    final encoded = jsonEncode(ids.toList()..sort());
    await _storage.write(key: key, value: encoded);
    if (await _storage.read(key: key) != encoded)
      throw StateError('Cleanup journal persistence failed');
  }

  Future<void> rememberConfirmedRevocation(
    String accountId,
    String sessionId,
  ) => _metadataLock.synchronized(() async {
    if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId))
      throw const FormatException('Invalid revoked session');
    final ids = await _readRevocationsUnlocked(accountId);
    ids.add(sessionId);
    await _writeRevocationsUnlocked(accountId, ids);
  });

  Future<Set<String>> pendingConfirmedRevocations(String accountId) =>
      _metadataLock.synchronized(() => _readRevocationsUnlocked(accountId));

  Future<bool> retryConfirmedRevocation(
    String accountId,
    String sessionId,
  ) async {
    final pending = await pendingConfirmedRevocations(accountId);
    if (!pending.contains(sessionId)) return false;

    if (await purgeConfirmedEndedSession(accountId, sessionId)) {
      await ChatMuteStore().clearEndedEnigmaSession(
        accountId: accountId,
        sessionId: sessionId,
      );
      return true;
    }
    return _metadataLock.synchronized(() async {
      final current = await _readUnlocked(accountId);
      if (current.any((entry) => entry.sessionId == sessionId)) return false;
      for (final role in ['owner', 'guest']) {
        final identity = TemporarySignalE2eeService.identityForSession(
          sessionId,
          role,
        );
        final scope =
            TemporarySignalE2eeService.storageIdentityForLocalIdentity(
              accountId,
              identity,
            );
        final tx = TemporaryReceiveTransaction(
          scope: scope,
          read: (key) => _storage.read(key: key),
          write: (key, value) => _storage.write(key: key, value: value),
        );
        await tx.revoke((key) => _storage.delete(key: key));
        final history = TemporaryChatHistoryStore(storage: _storage);
        await history.deleteDelivery(
          accountId: accountId,
          sessionId: sessionId,
          role: role,
        );
        await history.delete(
          accountId: accountId,
          sessionId: sessionId,
          role: role,
        );
      }
      await ChatMuteStore().clearEndedEnigmaSession(
        accountId: accountId,
        sessionId: sessionId,
      );
      return true;
    });
  }

  Future<void> confirmCleanupAcknowledged(String accountId, String sessionId) =>
      _metadataLock.synchronized(() async {
        final ids = await _readRevocationsUnlocked(accountId);
        if (!ids.contains(sessionId)) return;
        final current = await _readUnlocked(accountId);
        if (current.any((entry) => entry.sessionId == sessionId)) return;
        ids.remove(sessionId);
        await _writeRevocationsUnlocked(accountId, ids);
      });

  static final enigma_sync.Lock _metadataLock = enigma_sync.Lock();
  TemporaryRecoveryStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();
  final FlutterSecureStorage _storage;

  static String keyForAccount(String accountId) {
    final id = accountId.trim();
    if (id.isEmpty || id.length > 256) {
      throw const FormatException('Missing account identity');
    }
    return 'fenyvo_trust_recovery_v1.${base64Url.encode(utf8.encode(id))}';
  }

  Future<List<TemporaryRecoveryEntry>> read(String accountId) =>
      _metadataLock.synchronized(() async {
        final revoked = await _readRevocationsUnlocked(accountId);
        final entries = await _readUnlocked(accountId);
        return entries
            .where((entry) => !revoked.contains(entry.sessionId))
            .toList();
      });

  Future<List<TemporaryRecoveryEntry>> _readUnlocked(String accountId) async {
    final encoded = await _storage.read(key: keyForAccount(accountId));
    final now = DateTime.now().toUtc();
    for (final entry in TemporaryRecoveryCodec.expiredQueued(encoded, now)) {
      final identity = TemporarySignalE2eeService.identityForSession(
        entry.sessionId,
        entry.role,
      );
      final scope = TemporarySignalE2eeService.storageIdentityForLocalIdentity(
        accountId,
        identity,
      );
      final transaction = TemporaryReceiveTransaction(
        scope: scope,
        read: (key) => _storage.read(key: key),
        write: (key, value) => _storage.write(key: key, value: value),
      );
      // If cleanup fails, do not let upsert/remove overwrite its metadata.
      await transaction.revoke((key) => _storage.delete(key: key));
      await TemporaryChatHistoryStore(storage: _storage).deleteDelivery(
        accountId: accountId,
        sessionId: entry.sessionId,
        role: entry.role,
      );
      await ChatMuteStore().clearEndedEnigmaSession(
        accountId: accountId,
        sessionId: entry.sessionId,
      );
    }
    return TemporaryRecoveryCodec.decode(encoded, now);
  }

  /// Caller must have explicit authenticated server revocation for this entry.
  Future<void> purgeRevokedQueued(
    String accountId,
    TemporaryRecoveryEntry entry,
  ) => _metadataLock.synchronized(() async {
    if (entry.deliveryVersion != 1) throw StateError('Not a queued session');
    final identity = TemporarySignalE2eeService.identityForSession(
      entry.sessionId,
      entry.role,
    );
    final scope = TemporarySignalE2eeService.storageIdentityForLocalIdentity(
      accountId,
      identity,
    );
    final transaction = TemporaryReceiveTransaction(
      scope: scope,
      read: (key) => _storage.read(key: key),
      write: (key, value) => _storage.write(key: key, value: value),
    );
    await transaction.revoke((key) => _storage.delete(key: key));
    await TemporaryChatHistoryStore(storage: _storage).deleteDelivery(
      accountId: accountId,
      sessionId: entry.sessionId,
      role: entry.role,
    );
    final current = await _readUnlocked(accountId);
    await _saveUnlocked(
      accountId,
      current.where((item) => item.sessionId != entry.sessionId).toList(),
    );
  });

  Future<void> save(String accountId, List<TemporaryRecoveryEntry> entries) =>
      _metadataLock.synchronized(() => _saveUnlocked(accountId, entries));

  Future<void> _saveUnlocked(
    String accountId,
    List<TemporaryRecoveryEntry> entries,
  ) async {
    final now = DateTime.now().toUtc();
    final encoded = TemporaryRecoveryCodec.encode(entries, now);
    await _storage.write(key: keyForAccount(accountId), value: encoded);
    if (await _storage.read(key: keyForAccount(accountId)) != encoded)
      throw StateError('Recovery metadata write verification failed');
  }

  Future<void> upsert(
    String accountId,
    TemporaryRecoveryEntry entry,
  ) => _metadataLock.synchronized(() async {
    final now = DateTime.now().toUtc();
    if (!entry.validAt(now))
      throw const FormatException('Invalid recovery metadata');
    final revoked = await _readRevocationsUnlocked(accountId);
    if (revoked.contains(entry.sessionId)) throw StateError('Session revoked');
    final current = <TemporaryRecoveryEntry>[...await _readUnlocked(accountId)];
    if (current.any(
      (item) =>
          item.sessionId == entry.sessionId &&
          (item.deliveryVersion != entry.deliveryVersion ||
              item.deliveryProtocolVersion != entry.deliveryProtocolVersion ||
              item.unlimited != entry.unlimited ||
              item.role != entry.role),
    )) {
      throw StateError('Temporary recovery mode or role changed');
    }
    current.removeWhere((item) => item.sessionId == entry.sessionId);
    current.add(entry);
    await _saveUnlocked(accountId, current);
  });

  Future<bool> purgeConfirmedEndedSession(String accountId, String sessionId) =>
      _metadataLock.synchronized(() async {
        if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId)) return false;
        final current = await _readUnlocked(accountId);
        final matches = current
            .where((entry) => entry.sessionId == sessionId)
            .toList();
        if (matches.length != 1 || matches.single.deliveryVersion != 1)
          return false;
        final entry = matches.single;
        final identity = TemporarySignalE2eeService.identityForSession(
          entry.sessionId,
          entry.role,
        );
        final scope =
            TemporarySignalE2eeService.storageIdentityForLocalIdentity(
              accountId,
              identity,
            );
        final transaction = TemporaryReceiveTransaction(
          scope: scope,
          read: (key) => _storage.read(key: key),
          write: (key, value) => _storage.write(key: key, value: value),
        );
        final history = TemporaryChatHistoryStore(storage: _storage);
        await transaction.revoke((key) => _storage.delete(key: key));
        await history.deleteDelivery(
          accountId: accountId,
          sessionId: sessionId,
          role: entry.role,
        );
        await history.delete(
          accountId: accountId,
          sessionId: sessionId,
          role: entry.role,
        );
        if (entry.invitationToken != null) {
          final rows = await _readConsentUnlocked(accountId);
          rows.removeWhere(
            (row) =>
                row['role'] == 'guest' && row['id'] == entry.invitationToken,
          );
          await _writeConsentUnlocked(accountId, rows);
        }
        await _saveUnlocked(
          accountId,
          current.where((item) => item.sessionId != sessionId).toList(),
        );
        return true;
      });

  Future<void> remove(
    String accountId,
    String sessionId,
  ) => _metadataLock.synchronized(() async {
    final current = <TemporaryRecoveryEntry>[...await _readUnlocked(accountId)];
    if (current.any(
      (entry) =>
          entry.sessionId == sessionId && entry.deliveryProtocolVersion == 2,
    ))
      return;
    current.removeWhere((entry) => entry.sessionId == sessionId);
    await _saveUnlocked(accountId, current);
  });

  Future<void> clearAccount(String accountId) =>
      _storage.delete(key: keyForAccount(accountId));
}
