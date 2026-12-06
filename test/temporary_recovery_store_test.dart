import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_recovery_store.dart';

void main() {
  final now = DateTime.utc(2026, 11, 22, 12);
  final session = 'a' * 48;
  final token = 'b' * 64;

  test('expired queued cleanup selects only expired unambiguous queued records', () {
    final queued = TemporaryRecoveryEntry(sessionId: session, role: 'owner',
        expiresAt: now, deliveryVersion: 1);
    final legacy = TemporaryRecoveryEntry(sessionId: 'c' * 48, role: 'owner',
        expiresAt: now);
    final active = TemporaryRecoveryEntry(sessionId: 'd' * 48, role: 'owner',
        expiresAt: now.add(const Duration(hours: 1)), deliveryVersion: 1);
    final source = TemporaryRecoveryCodec.encode([queued, legacy, active],
        now.subtract(const Duration(minutes: 1)));
    expect(TemporaryRecoveryCodec.expiredQueued(source, now).map((e) => e.sessionId), [session]);
    expect(TemporaryRecoveryCodec.decode(source, now).map((e) => e.sessionId), ['d' * 48]);
    final duplicate = source.replaceFirst('c' * 48, session);
    expect(TemporaryRecoveryCodec.expiredQueued(duplicate, now), isEmpty);
  });

  test('guest metadata roundtrip without plaintext history', () {
    final entry = TemporaryRecoveryEntry(
      sessionId: session, role: 'guest',
      invitationToken: token,
      expiresAt: now.add(const Duration(hours: 1)),
    );
    final encoded = TemporaryRecoveryCodec.encode([entry], now);
    expect(encoded, isNot(contains('messageText')));
    final restored = TemporaryRecoveryCodec.decode(encoded, now);
    expect(restored, hasLength(1));
    expect(restored.single.invitationToken, token);
  });

  test('owner metadata never includes invitation secret', () {
    final entry = TemporaryRecoveryEntry(
      sessionId: session, role: 'owner',
      expiresAt: now.add(const Duration(hours: 1)),
    );
    final result = TemporaryRecoveryCodec.decode(
      TemporaryRecoveryCodec.encode([entry], now), now,
    );
    expect(result.single.invitationToken, isNull);
  });

  test('expired and malformed identities fail closed', () {
    final expired = TemporaryRecoveryEntry(
      sessionId: session, role: 'guest', invitationToken: token,
      expiresAt: now.subtract(const Duration(seconds: 1)),
    );
    expect(TemporaryRecoveryCodec.encode([expired], now), contains('"entries":[]'));
    expect(TemporaryRecoveryCodec.decode('{"version":2,"entries":[]}', now), isEmpty);
    expect(TemporaryRecoveryCodec.decode('not json', now), isEmpty);
    expect(TemporaryRecoveryEntry.fromJson({'id': 'broken', 'role': 'guest', 'exp': now.add(const Duration(hours: 1)).toIso8601String(), 'token': token}, now), isNull);
  });

  test('guest must retain token and owner must not retain token', () {
    final expires = now.add(const Duration(hours: 1));
    expect(TemporaryRecoveryEntry(sessionId: session, role: 'guest', expiresAt: expires).validAt(now), false);
    expect(TemporaryRecoveryEntry(sessionId: session, role: 'owner', invitationToken: token, expiresAt: expires).validAt(now), false);
  });

  test('same session cannot be duplicated', () {
    final entry = TemporaryRecoveryEntry(
      sessionId: session, role: 'guest', invitationToken: token,
      expiresAt: now.add(const Duration(hours: 1)),
    );
    expect(() => TemporaryRecoveryCodec.encode([entry, entry], now), throwsStateError);
  });

  test('automatic guest candidate requires exactly one valid guest', () {
    final guest = TemporaryRecoveryEntry(
      sessionId: session, role: 'guest', invitationToken: token,
      expiresAt: now.add(const Duration(hours: 1)),
    );
    final owner = TemporaryRecoveryEntry(
      sessionId: 'c' * 48, role: 'owner',
      expiresAt: now.add(const Duration(hours: 1)),
    );
    final secondGuest = TemporaryRecoveryEntry(
      sessionId: 'd' * 48, role: 'guest', invitationToken: 'e' * 64,
      expiresAt: now.add(const Duration(hours: 1)),
    );
    expect(TemporaryRecoveryCodec.singleGuestCandidate([owner], now), isNull);
    expect(TemporaryRecoveryCodec.singleGuestCandidate([owner, guest], now), guest);
    expect(TemporaryRecoveryCodec.singleGuestCandidate([guest, secondGuest], now), isNull);
    expect(TemporaryRecoveryCodec.singleGuestCandidate([guest], now.add(const Duration(hours: 2))), isNull);
  });

  test('storage keys separated by account and require identity', () {
    expect(TemporaryRecoveryStore.keyForAccount('account-1'),
      isNot(TemporaryRecoveryStore.keyForAccount('account-2')));
    expect(() => TemporaryRecoveryStore.keyForAccount(' '), throwsFormatException);
  });
  test('recovery mode roundtrip and server agreement', () {
    final expires = now.add(const Duration(hours: 1));
    final guest = TemporaryRecoveryEntry(sessionId: session, role: 'guest',
        expiresAt: expires, invitationToken: token, deliveryVersion: 1);
    final restored = TemporaryRecoveryCodec.decode(
        TemporaryRecoveryCodec.encode([guest], now), now).single;
    expect(restored.deliveryVersion, 1);
    final server = <String, dynamic>{'sessionId': session, 'role': 'guest',
        'expiresAt': expires.toIso8601String(), 'deliveryVersion': 1};
    expect(TemporaryRecoveryCodec.confirmedGuest([restored], [server], {}, now)
        ?.deliveryVersion, 1);
    for (final mode in [0, null, 2, '1']) {
      expect(TemporaryRecoveryCodec.confirmedGuest([restored],
          [{...server, 'deliveryVersion': mode}], {}, now), isNull);
    }
    final legacy = guest.toJson()..remove('deliveryVersion');
    expect(TemporaryRecoveryEntry.fromJson(legacy, now)?.deliveryVersion, 0);
    expect(TemporaryRecoveryEntry.fromJson({...legacy, 'deliveryVersion': null}, now), isNull);
  });
  test('owner recovery never switches mode', () {
    final expires = now.add(const Duration(hours: 1));
    final owner = TemporaryRecoveryEntry(sessionId: session, role: 'owner',
        expiresAt: expires, deliveryVersion: 1);
    final server = <String, dynamic>{'sessionId': session, 'role': 'owner',
        'expiresAt': expires.toIso8601String(), 'deliveryVersion': 1};
    expect(TemporaryRecoveryCodec.confirmedOwners([owner], [server], now)
        .single.deliveryVersion, 1);
    expect(TemporaryRecoveryCodec.confirmedOwners([owner],
        [{...server, 'deliveryVersion': 0}], now), isEmpty);
  });
}
