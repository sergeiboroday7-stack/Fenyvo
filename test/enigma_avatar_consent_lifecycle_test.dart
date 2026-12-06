import 'package:flutter_test/flutter_test.dart';

import '../lib/services/temporary_chat_hub.dart';

void main() {
  TemporaryChatRecord record(
    String id, {
    String role = 'owner',
    bool unlimited = false,
    DateTime? expiresAt,
  }) {
    return TemporaryChatRecord(
      id,
      role,
      expiresAt ?? DateTime.now().add(const Duration(hours: 1)),
      deliveryProtocolVersion: 2,
      unlimited: unlimited,
    );
  }

  final digest = List.filled(64, 'a').join();
  final otherDigest = List.filled(64, 'b').join();
  final sessionA = List.filled(48, 'a').join();
  final sessionB = List.filled(48, 'b').join();

  test('new session has no avatar consent', () {
    final r = record(sessionA);
    expect(r.consentedAvatarDigest, isNull);
    expect(r.myProfileShared, isFalse);
  });

  test('consent remains on the active record', () {
    final r = record(sessionA);
    r.myProfileShared = true;
    r.consentedAvatarDigest = digest;

    expect(r.activeAt(DateTime.now()), isTrue);
    expect(r.consentedAvatarDigest, digest);
  });

  test('separate sessions do not share avatar consent', () {
    final a = record(sessionA);
    final b = record(sessionB);

    a.myProfileShared = true;
    a.consentedAvatarDigest = digest;

    expect(b.consentedAvatarDigest, isNull);
    expect(b.myProfileShared, isFalse);
  });

  test('new record never inherits old consent', () {
    final a = record(sessionA);
    a.consentedAvatarDigest = digest;

    final restored = record(sessionA);
    expect(restored.consentedAvatarDigest, isNull);
  });

  test('ending session clears avatar consent', () {
    final r = record(sessionA);
    r.myProfileShared = true;
    r.consentedAvatarDigest = digest;
    r.peerSupportsAvatar = true;
    r.peerSupportsHdAvatar = true;

    r.clearSensitiveState();

    expect(r.consentedAvatarDigest, isNull);
    expect(r.myProfileShared, isFalse);
    expect(r.peerSupportsAvatar, isFalse);
    expect(r.peerSupportsHdAvatar, isFalse);
    expect(r.activeAt(DateTime.now()), isFalse);
  });

  test('unlimited session also clears consent on manual end', () {
    final r = record(sessionA, unlimited: true);
    r.myProfileShared = true;
    r.consentedAvatarDigest = digest;

    r.clearSensitiveState();

    expect(r.consentedAvatarDigest, isNull);
    expect(r.activeAt(DateTime.now()), isFalse);
  });

  test('ending one session preserves another session', () {
    final a = record(sessionA);
    final b = record(sessionB);

    a.consentedAvatarDigest = digest;
    b.consentedAvatarDigest = otherDigest;
    b.myProfileShared = true;

    a.clearSensitiveState();

    expect(a.consentedAvatarDigest, isNull);
    expect(b.consentedAvatarDigest, otherDigest);
    expect(b.myProfileShared, isTrue);
    expect(b.activeAt(DateTime.now()), isTrue);
  });

  test('repeated cleanup is safe', () {
    final r = record(sessionA);
    r.consentedAvatarDigest = digest;

    r.clearSensitiveState();
    r.clearSensitiveState();

    expect(r.consentedAvatarDigest, isNull);
    expect(r.activeAt(DateTime.now()), isFalse);
  });

  test('expired session is not active even with previous consent', () {
    final r = record(
      sessionA,
      expiresAt: DateTime.now().subtract(const Duration(seconds: 1)),
    );

    r.consentedAvatarDigest = digest;
    r.myProfileShared = true;

    expect(r.activeAt(DateTime.now()), isFalse);
  });

  test('owner and guest records do not share consent', () {
    final owner = record(sessionA);
    final guest = record(sessionA, role: 'guest');

    owner.consentedAvatarDigest = digest;

    expect(guest.consentedAvatarDigest, isNull);
    expect(guest.myProfileShared, isFalse);
  });
}
