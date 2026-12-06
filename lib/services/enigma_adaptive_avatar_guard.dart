import 'dart:math';

class EnigmaAdaptiveAvatarGuard {
  static const maxImageBytes = 512 * 1024;
  static const maxDimension = 2048;
  static const timeout = Duration(seconds: 20);
  String? _session;
  String? _peer;
  String? _request;
  DateTime? _deadline;

  String? begin({
    required String session,
    required String peer,
    required bool authorized,
    required DateTime now,
  }) {
    cancel();
    if (!authorized || session.isEmpty || peer.isEmpty) return null;
    final random = Random.secure();
    _request = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    _session = session;
    _peer = peer;
    _deadline = now.add(timeout);
    return _request;
  }

  bool accepts({
    required String session,
    required String peer,
    required String request,
    required bool authorized,
    required DateTime now,
    required int byteLength,
    required int width,
    required int height,
  }) {
    if (!authorized || _deadline == null || !now.isBefore(_deadline!)) {
      cancel();
      return false;
    }
    if (_session != session || _peer != peer || _request != request)
      return false;
    if (byteLength <= 0 ||
        byteLength > maxImageBytes ||
        width <= 0 ||
        width > maxDimension ||
        height <= 0 ||
        height > maxDimension)
      return false;
    cancel();
    return true;
  }

  void cancel() {
    _session = null;
    _peer = null;
    _request = null;
    _deadline = null;
  }
}
