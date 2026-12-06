import 'package:flutter_test/flutter_test.dart';

import '../lib/services/enigma_adaptive_avatar_guard.dart';

void main() {
  final now = DateTime.utc(2026, 12, 4);
  late EnigmaAdaptiveAvatarGuard guard;
  setUp(() {
    guard = EnigmaAdaptiveAvatarGuard();
  });
  String begin() =>
      guard.begin(session: 's1', peer: 'p1', authorized: true, now: now)!;
  bool accept(
    String id, {
    String session = 's1',
    String peer = 'p1',
    bool authorized = true,
    int bytes = 100,
    int width = 1024,
    int height = 1024,
    DateTime? time,
  }) => guard.accepts(
    session: session,
    peer: peer,
    request: id,
    authorized: authorized,
    now: time ?? now,
    byteLength: bytes,
    width: width,
    height: height,
  );
  test('requires consent', () {
    expect(
      guard.begin(session: 's1', peer: 'p1', authorized: false, now: now),
      isNull,
    );
  });
  test('accepts once and rejects replay', () {
    final id = begin();
    expect(accept(id), isTrue);
    expect(accept(id), isFalse);
  });
  test('rejects other session', () {
    expect(accept(begin(), session: 's2'), isFalse);
  });
  test('rejects other peer', () {
    expect(accept(begin(), peer: 'p2'), isFalse);
  });
  test('rejects wrong request', () {
    begin();
    expect(accept('wrong'), isFalse);
  });
  test('rejects late response', () {
    expect(
      accept(begin(), time: now.add(const Duration(seconds: 21))),
      isFalse,
    );
  });
  test('rejects after viewer closes', () {
    final id = begin();
    guard.cancel();
    expect(accept(id), isFalse);
  });
  test('rejects revoked consent', () {
    final id = begin();
    expect(accept(id, authorized: false), isFalse);
    expect(accept(id), isFalse);
  });
  test('rejects oversized images', () {
    expect(accept(begin(), bytes: 524289), isFalse);
  });
  test('rejects excessive dimensions', () {
    expect(accept(begin(), width: 2049), isFalse);
  });
  test('rejects empty image', () {
    expect(accept(begin(), bytes: 0), isFalse);
  });
  test('new request invalidates previous request', () {
    final old = begin();
    final fresh = begin();
    expect(old, isNot(fresh));
    expect(accept(old), isFalse);
    expect(accept(fresh), isTrue);
  });
}
