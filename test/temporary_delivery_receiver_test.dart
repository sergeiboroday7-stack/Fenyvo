import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_delivery_receiver.dart';

void main() {
  final session = List.filled(48, 'a').join();
  final envelope = <String, dynamic>{'sessionId': session, 'role': 'guest',
    'deliveryVersion': 1, 'messageId': 'message01', 'time': '2026-12-01T12:00:00Z',
    'e2ee': true, 'e2eeVersion': 2, 'e2eeProtocol': 'signal',
    'cipherType': 3, 'ciphertext': 'YWJj'};
  final status = <String, dynamic>{'sessionId': session, 'messageId': 'message01', 'ok': true};
  late List<String> calls;
  late bool current;
  late bool failPersist;
  late TemporaryDeliveryReceiver receiver;
  setUp(() {
    calls = []; current = true; failPersist = false;
    receiver = TemporaryDeliveryReceiver(sessionId: session, role: 'guest',
      isCurrent: () => current,
      receive: (e) async { calls.add('receive'); return Map<String, dynamic>.from(e); },
      persist: (_) async { calls.add('persist'); if (failPersist) throw StateError('write'); },
      sendAck: (_) async { calls.add('ack'); },
      retire: (_) async { calls.add('retire'); return true; },
      pull: () async { calls.add('pull'); });
  });
  test('persist precedes ack; confirmed ack precedes retirement and pull', () async {
    expect(await receiver.accept(envelope), isTrue);
    expect(calls, ['receive', 'persist', 'ack']);
    expect(await receiver.acknowledge(status), isTrue);
    expect(calls, ['receive', 'persist', 'ack', 'retire', 'pull']);
  });
  test('failed durable write never sends ack', () async {
    failPersist = true;
    await expectLater(receiver.accept(envelope), throwsStateError);
    expect(calls, ['receive', 'persist']);
  });
  test('unrelated and negative statuses cannot retire receipt', () async {
    await receiver.accept(envelope);
    expect(await receiver.acknowledge({...status, 'messageId': 'another01'}), isFalse);
    expect(await receiver.acknowledge({...status, 'ok': false}), isFalse);
    expect(calls, ['receive', 'persist', 'ack']);
    await receiver.resume();
    expect(calls.last, 'ack');
  });
  test('invalid scope and stale account do not process', () async {
    expect(await receiver.accept({...envelope, 'role': 'owner'}), isFalse);
    current = false;
    expect(await receiver.accept(envelope), isFalse);
    await receiver.resume();
    expect(calls, isEmpty);
  });
  test('second envelope waits for first acknowledgement', () async {
    await receiver.accept(envelope);
    expect(await receiver.accept({...envelope, 'messageId': 'message02'}), isFalse);
    expect(calls, ['receive', 'persist', 'ack']);
  });
  test('restart recovers committed receipt before pull and retries ACK', () async {
    Map<String, dynamic>? pending = envelope;
    final reopened = TemporaryDeliveryReceiver(sessionId: session, role: 'guest',
      isCurrent: () => current,
      recoverPending: () async => pending,
      receive: (e) async { calls.add('receipt'); return e; },
      persist: (_) async { calls.add('persist'); if (failPersist) throw StateError('write'); },
      sendAck: (_) async { calls.add('ack'); },
      retire: (_) async { calls.add('retire'); pending = null; return true; },
      pull: () async { calls.add('pull'); });
    failPersist = true;
    await expectLater(reopened.resume(), throwsStateError);
    expect(calls, ['receipt', 'persist']);
    failPersist = false;
    await reopened.resume();
    expect(calls, ['receipt', 'persist', 'receipt', 'persist', 'ack']);
    expect(await reopened.acknowledge(status), isTrue);
    expect(calls, ['receipt', 'persist', 'receipt', 'persist', 'ack', 'retire', 'pull']);
  });
}
