import 'package:flutter_test/flutter_test.dart';
import '../lib/services/enigma_session_lifetime.dart';
void main() {
  final now = DateTime.utc(2026, 12, 2);
  final base = <String, dynamic>{'asyncVersion': 1, 'deliveryVersion': 1, 'deliveryProtocolVersion': 2, 'unlimited': true, 'expiresAt': null};
  test('invitation duration options', () {
    for (final n in [60, 1440, 10080, 43200]) { expect(EnigmaSessionLifetime.validInviteDuration(n), isTrue); }
    expect(EnigmaSessionLifetime.validInviteDuration(null), isFalse);
    expect(EnigmaSessionLifetime.validInviteDuration(0), isFalse);
  });
  test('chat duration options', () {
    for (final n in [15, 60, 1440, 43200, null]) { expect(EnigmaSessionLifetime.validChatDuration(n), isTrue); }
    expect(EnigmaSessionLifetime.validChatDuration(-1), isFalse);
  });
  test('unlimited lifetime remains active', () {
    final value = EnigmaSessionLifetime.fromServer(base, now)!;
    expect(value.isActiveAt(now.add(const Duration(days: 3650))), isTrue);
    expect(value.remainingAt(now), isNull);
  });
  test('finite lifetime expires exactly on time', () {
    final expiry = now.add(const Duration(minutes: 15));
    final value = EnigmaSessionLifetime.fromServer({...base, 'unlimited': false, 'expiresAt': expiry.toIso8601String()}, now)!;
    expect(value.remainingAt(now), const Duration(minutes: 15));
    expect(value.isActiveAt(expiry), isFalse);
    expect(value.remainingAt(expiry), Duration.zero);
  });
  test('expired session rejected', () {
    expect(EnigmaSessionLifetime.fromServer({...base, 'unlimited': false, 'expiresAt': now.toIso8601String()}, now), isNull);
  });
  test('legacy protocol cannot enable unlimited', () {
    expect(EnigmaSessionLifetime.fromServer({...base, 'deliveryProtocolVersion': 1}, now), isNull);
  });
  test('contradictory lifetime rejected', () {
    expect(EnigmaSessionLifetime.fromServer({...base, 'expiresAt': now.toIso8601String()}, now), isNull);
    expect(EnigmaSessionLifetime.fromServer({...base, 'unlimited': false}, now), isNull);
  });
  test('missing expiry rejected', () {
    final packet = Map<String, dynamic>.from(base)..remove('expiresAt');
    expect(EnigmaSessionLifetime.fromServer(packet, now), isNull);
  });
  test('invalid version rejected', () {
    expect(EnigmaSessionLifetime.fromServer({...base, 'asyncVersion': 0}, now), isNull);
  });
  test('unexpected finite duration rejected', () {
    expect(EnigmaSessionLifetime.fromServer({...base, 'unlimited': false, 'expiresAt': now.add(const Duration(days: 32)).toIso8601String()}, now), isNull);
  });
}
