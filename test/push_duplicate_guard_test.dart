import 'package:flutter_test/flutter_test.dart';

import '../lib/services/push_duplicate_guard.dart';

void main() {
  final start = DateTime.utc(2026, 12, 5);

  late PushDuplicateGuard guard;

  setUp(() {
    guard = PushDuplicateGuard();
  });

  bool accept({
    String? account = 'account-a',
    String? id = 'event-a',
    String type = 'message',
    DateTime? now,
  }) => guard.accept(
    accountId: account,
    messageId: id,
    type: type,
    now: now ?? start,
  );

  test('first event is accepted', () {
    expect(accept(), isTrue);
  });

  test('identical event is rejected', () {
    expect(accept(), isTrue);
    expect(accept(), isFalse);
  });

  test('different messages are never merged', () {
    expect(accept(id: 'one'), isTrue);
    expect(accept(id: 'two'), isTrue);
  });

  test('accounts do not share duplicate identities', () {
    expect(accept(account: 'account-a'), isTrue);
    expect(accept(account: 'account-b'), isTrue);
    expect(accept(account: 'account-a'), isFalse);
  });

  test('different event types remain independent', () {
    expect(accept(type: 'message'), isTrue);
    expect(accept(type: 'reaction'), isTrue);
  });

  test('ENIGMA repeated push is rejected', () {
    expect(accept(type: 'enigma_message'), isTrue);
    expect(accept(type: 'enigma_message'), isFalse);
  });

  test('invitation and approval remain independent', () {
    expect(accept(type: 'enigma_direct_invite'), isTrue);
    expect(accept(type: 'enigma_join_approval'), isTrue);
    expect(accept(type: 'enigma_join_ready'), isTrue);
  });

  test('expired duplicate identity is removed', () {
    expect(accept(), isTrue);

    expect(accept(now: start.add(const Duration(minutes: 9))), isFalse);

    expect(accept(now: start.add(const Duration(minutes: 10))), isTrue);
  });

  test('missing event identity does not suppress messages', () {
    expect(accept(id: null), isTrue);
    expect(accept(id: null), isTrue);
    expect(accept(id: ''), isTrue);
    expect(guard.retainedCount, 0);
  });

  test('missing account does not create retained metadata', () {
    expect(accept(account: null), isTrue);
    expect(guard.retainedCount, 0);
  });

  test('calls and updates bypass duplicate guard', () {
    for (final type in [
      'call_invite',
      'call_cancel',
      'group_call_started',
      'app_update',
    ]) {
      expect(accept(type: type), isTrue);
      expect(accept(type: type), isTrue);
    }

    expect(guard.retainedCount, 0);
  });

  test('retained identities are bounded', () {
    guard = PushDuplicateGuard(capacity: 3);

    for (var i = 0; i < 20; i++) {
      expect(accept(id: 'event-$i'), isTrue);
      expect(guard.retainedCount, lessThanOrEqualTo(3));
    }

    expect(accept(id: 'event-19'), isFalse);
    expect(accept(id: 'event-0'), isTrue);
  });

  test('clear removes all retained identities', () {
    expect(accept(), isTrue);
    expect(accept(), isFalse);

    guard.clear();

    expect(guard.retainedCount, 0);
    expect(accept(), isTrue);
  });

  test('invalid limits are rejected', () {
    expect(() => PushDuplicateGuard(capacity: 0), throwsArgumentError);

    expect(
      () => PushDuplicateGuard(retention: Duration.zero),
      throwsArgumentError,
    );
  });
}
