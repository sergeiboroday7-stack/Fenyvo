import 'package:flutter_test/flutter_test.dart';
import '../lib/services/enigma_delivery_sequence.dart';
void main() {
  test('initial sequence starts at one', () {
    expect(EnigmaDeliverySequence.initial().nextSequence, 1);
  });
  test('first sequence accepted', () {
    expect(EnigmaDeliverySequence.initial().classify(1), EnigmaSequenceResult.next);
  });
  test('invalid sequences rejected', () {
    for (final value in [null, 0, -1, 1.5, '1', 9007199254740992]) {
      expect(EnigmaDeliverySequence.initial().classify(value), EnigmaSequenceResult.invalid);
    }
  });
  test('sequence gap rejected', () {
    expect(EnigmaDeliverySequence.initial().classify(3), EnigmaSequenceResult.gap);
  });
  test('confirmation advances watermark', () {
    expect(EnigmaDeliverySequence.initial().confirm(1).confirmedThrough, 1);
  });
  test('retired sequence cannot become new again', () {
    expect(EnigmaDeliverySequence.restore(5).classify(1), EnigmaSequenceResult.retired);
  });
  test('duplicate confirmation is idempotent', () {
    expect(EnigmaDeliverySequence.restore(5).confirm(5).confirmedThrough, 5);
  });
  test('confirmation cannot skip sequence', () {
    expect(() => EnigmaDeliverySequence.restore(5).confirm(7), throwsStateError);
  });
  test('invalid restored state rejected', () {
    for (final value in [null, -1, '5', 9007199254740992]) {
      expect(() => EnigmaDeliverySequence.restore(value), throwsFormatException);
    }
  });
  test('restart restores next sequence', () {
    expect(EnigmaDeliverySequence.restore(12345).nextSequence, 12346);
  });
  test('incoming and outgoing counters remain independent', () {
    final incoming = EnigmaDeliverySequence.initial().confirm(1);
    final outgoing = EnigmaDeliverySequence.initial();
    expect(incoming.nextSequence, 2); expect(outgoing.nextSequence, 1);
  });
  test('one hundred thousand confirmations without receipt accumulation', () {
    var state = EnigmaDeliverySequence.initial();
    for (var i = 1; i <= 100000; i++) { state = state.confirm(i); }
    expect(state.confirmedThrough, 100000);
    expect(state.nextSequence, 100001);
    expect(state.classify(1), EnigmaSequenceResult.retired);
  });
  test('sequence overflow fails closed', () {
    final state = EnigmaDeliverySequence.restore(EnigmaDeliverySequence.maxSequence);
    expect(() => state.nextSequence, throwsStateError);
  });
}
