enum EnigmaSequenceResult { invalid, retired, next, gap }
class EnigmaDeliverySequence {
  static const maxSequence = 9007199254740991;
  final int confirmedThrough;
  const EnigmaDeliverySequence._(this.confirmedThrough);
  factory EnigmaDeliverySequence.initial() => const EnigmaDeliverySequence._(0);
  factory EnigmaDeliverySequence.restore(Object? value) {
    if (value is! int || value < 0 || value > maxSequence) {
      throw const FormatException('Invalid delivery watermark');
    }
    return EnigmaDeliverySequence._(value);
  }
  static bool validSequence(Object? value) => value is int && value > 0 && value <= maxSequence;
  EnigmaSequenceResult classify(Object? value) {
    if (!validSequence(value)) return EnigmaSequenceResult.invalid;
    final sequence = value as int;
    if (sequence <= confirmedThrough) return EnigmaSequenceResult.retired;
    if (sequence == confirmedThrough + 1) return EnigmaSequenceResult.next;
    return EnigmaSequenceResult.gap;
  }
  int get nextSequence {
    if (confirmedThrough >= maxSequence) throw StateError('Sequence exhausted');
    return confirmedThrough + 1;
  }
  EnigmaDeliverySequence confirm(int sequence) {
    final result = classify(sequence);
    if (result == EnigmaSequenceResult.retired) return this;
    if (result != EnigmaSequenceResult.next) throw StateError('Invalid confirmation order');
    return EnigmaDeliverySequence._(sequence);
  }
}
