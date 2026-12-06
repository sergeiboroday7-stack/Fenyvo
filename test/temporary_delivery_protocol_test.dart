import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_delivery_protocol.dart';

void main() {
  final session = List.filled(48, 'a').join();
  Map<String, dynamic> envelope() => {
    'deliveryVersion': 1, 'sessionId': session, 'role': 'guest',
    'messageId': 'message-123', 'time': '2026-12-01T12:00:00Z',
    'e2ee': true, 'e2eeVersion': 2, 'e2eeProtocol': 'signal',
    'cipherType': 2, 'ciphertext': 'YWJj',
  };
  bool valid(Map<String, dynamic> data) =>
      TemporaryDeliveryProtocol.validQueuedEnvelope(data,
        sessionId: session, role: 'guest');
  test('legacy admission rejects queue and malformed explicit modes', () {
    expect(TemporaryDeliveryProtocol.admitsLegacySession({}), isTrue);
    expect(TemporaryDeliveryProtocol.admitsLegacySession({'deliveryVersion': 0}), isTrue);
    for (final value in [null, 1, 2, '0', false, 0.0]) {
      expect(TemporaryDeliveryProtocol.admitsLegacySession({'deliveryVersion': value}), isFalse);
    }
  });
  test('queue admission requires readiness and explicit server confirmation', () {
    final data = <String, dynamic>{'success': true, 'deliveryVersion': 1,
      'allowMessages': true};
    expect(TemporaryDeliveryProtocol.admitsQueuedSession(data, clientReady: false), isFalse);
    expect(TemporaryDeliveryProtocol.admitsQueuedSession(data, clientReady: true), isTrue);
    for (final value in [null, 0, 1.0, '1', true]) {
      expect(TemporaryDeliveryProtocol.admitsQueuedSession({...data, 'deliveryVersion': value}, clientReady: true), isFalse);
    }
    expect(TemporaryDeliveryProtocol.admitsQueuedSession({...data, 'allowMessages': false}, clientReady: true), isFalse);
    expect(TemporaryDeliveryProtocol.admitsQueuedSession({...data, 'success': false}, clientReady: true), isFalse);
    expect(valid(envelope()..['deliveryVersion'] = 1.0), isFalse);
  });
  test('explicit requested mode cannot downgrade or bypass readiness', () {
    final queued = <String, dynamic>{'success': true, 'deliveryVersion': 1,
      'allowMessages': true};
    expect(TemporaryDeliveryProtocol.canRequestMode(0, clientReady: false), isTrue);
    expect(TemporaryDeliveryProtocol.canRequestMode(1, clientReady: false), isFalse);
    expect(TemporaryDeliveryProtocol.canRequestMode(2, clientReady: true), isFalse);
    expect(TemporaryDeliveryProtocol.confirmsRequestedMode(queued, 0, clientReady: true), isFalse);
    expect(TemporaryDeliveryProtocol.confirmsRequestedMode({}, 1, clientReady: true), isFalse);
    expect(TemporaryDeliveryProtocol.confirmsRequestedMode(queued, 1, clientReady: false), isFalse);
    expect(TemporaryDeliveryProtocol.confirmsRequestedMode(queued, 1, clientReady: true), isTrue);
  });
  test('legacy success only when forwarded', () {
    expect(TemporaryDeliveryProtocol.acceptedSend({'success': true, 'delivered': true}), isTrue);
    expect(TemporaryDeliveryProtocol.acceptedSend({'success': true, 'delivered': false}), isFalse);
    expect(TemporaryDeliveryProtocol.acceptedSend({'success': false, 'delivered': true}), isFalse);
  });
  test('queued status cannot complete legacy sender', () {
    expect(TemporaryDeliveryProtocol.acceptedSend({'success': true, 'delivered': true, 'deliveryVersion': 1}), isFalse);
    expect(TemporaryDeliveryProtocol.isLegacyEnvelope(envelope()), isFalse);
    expect(TemporaryDeliveryProtocol.isLegacyEnvelope({'deliveryVersion': null}), isFalse);
  });
  test('queued acceptance requires explicit durable server status', () {
    final data = <String, dynamic>{'deliveryVersion': 1, 'success': true,
      'delivered': false, 'queued': true, 'acknowledged': false};
    expect(TemporaryDeliveryProtocol.acceptedQueuedSend(data), isTrue);
    expect(TemporaryDeliveryProtocol.acceptedQueuedSend({...data,
      'queued': false, 'acknowledged': true}), isTrue);
    for (final patch in <Map<String, dynamic>>[
      {'deliveryVersion': 1.0}, {'success': false}, {'delivered': true},
      {'queued': false}, {'acknowledged': true}, {'acknowledged': null},
    ]) {
      expect(TemporaryDeliveryProtocol.acceptedQueuedSend({...data, ...patch}), isFalse);
    }
  });
  test('queue events not passed to ordinary handlers', () {
    for (final type in ['available','empty','ack_status','error']) {
      expect(TemporaryDeliveryProtocol.isQueueControl('temporary_delivery_${type}_v1'), isTrue);
    }
    expect(TemporaryDeliveryProtocol.isQueueControl('message'), isFalse);
  });
  test('valid session-bound queued envelope', () {
    expect(valid(envelope()), isTrue);
  });
  test('wrong scope and unknown version rejected', () {
    expect(valid(envelope()..['role'] = 'owner'), isFalse);
    expect(valid(envelope()..['sessionId'] = 'other'), isFalse);
    expect(valid(envelope()..['deliveryVersion'] = 2), isFalse);
  });
  test('invalid encryption metadata and ciphertext rejected', () {
    expect(valid(envelope()..['e2ee'] = false), isFalse);
    expect(valid(envelope()..['cipherType'] = 4), isFalse);
    expect(valid(envelope()..['ciphertext'] = 'bad!'), isFalse);
    expect(valid(envelope()..['messageId'] = 'x'), isFalse);
    expect(valid(envelope()..['time'] = 'invalid'), isFalse);
  });
}
