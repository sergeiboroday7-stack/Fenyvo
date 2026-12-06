/// Wire-level policy for ENIGMA delivery. The durable receiver is not yet
/// installed. Never opt into queue v1 or acknowledge queued messages here.
class TemporaryDeliveryProtocol {
  const TemporaryDeliveryProtocol._();

  static bool validV2Sequence(Object? n) => n is int && n > 0 && n <= 9007199254740991;

  static bool supportsV2(Map<String, dynamic> data) =>
      data['approvalVersion'] == 1 && data['ownerApprovalRequired'] == true &&
      data['asyncVersion'] == 1 && data['deliveryProtocolVersion'] == 2 &&
      data['unlimitedSupported'] == true;

  static bool admitsV2Session(Map<String, dynamic> data, {required bool clientReady}) =>
      clientReady && data['success'] == true && data['deliveryVersion'] == 1 &&
      data['asyncVersion'] == 1 && data['deliveryProtocolVersion'] == 2 &&
      data['allowMessages'] == true &&
      data['sessionId'] is String && RegExp(r'^[a-f0-9]{48}$').hasMatch(data['sessionId'] as String) &&
      (data['role'] == 'owner' || data['role'] == 'guest');

  static bool isV2Control(Object? type) => const <String>{
    'enigma_v2_message', 'enigma_v2_status', 'enigma_v2_confirmed',
    'enigma_v2_available', 'enigma_v2_empty', 'enigma_v2_error',
  }.contains(type);

  static bool validV2Envelope(Map<String, dynamic> data, {required String sessionId, required String role}) =>
      validV2Sequence(data['sequence']) &&
      !data.containsKey('deliveryVersion') &&
      validQueuedEnvelope({...data, 'deliveryVersion': 1, 'sequence': null}..remove('sequence'),
        sessionId: sessionId, role: role);

  static bool acceptedV2Send(Map<String, dynamic> data, {required String sessionId, required int sequence}) =>
      validV2Sequence(sequence) && data['sessionId'] == sessionId &&
      data['sequence'] is int && data['sequence'] == sequence && data['success'] == true &&
      (data['status'] == 'accepted' || data['status'] == 'existing' || data['status'] == 'retired');

  static bool confirmedV2(Map<String, dynamic> data, {required String sessionId, required int sequence, required String side}) =>
      validV2Sequence(sequence) && data['sessionId'] == sessionId &&
      data['sequence'] is int && data['sequence'] == sequence && data['success'] == true &&
      (side == 'sender' || side == 'receiver') && data['side'] == side &&
      data['retiredThrough'] is int && (data['retiredThrough'] as int) >= 0 &&
      (data['retiredThrough'] as int) <= 9007199254740991;

  /// Admission policy for the current legacy-only client. Missing mode is
  /// supported for older servers; an explicit null or unknown mode is not.
  static bool admitsLegacySession(Map<String, dynamic> data) =>
      !data.containsKey('asyncVersion') && !data.containsKey('deliveryProtocolVersion') &&
      (!data.containsKey('deliveryVersion') ||
      (data['deliveryVersion'] is int && data['deliveryVersion'] == 0));

  /// Explicit opt-in only; legacy callers remain unchanged.
  static bool canRequestMode(int mode, {required bool clientReady}) =>
      mode == 0 || (mode == 1 && clientReady);

  static bool confirmsRequestedMode(Map<String, dynamic> data, int mode,
      {required bool clientReady}) =>
      canRequestMode(mode, clientReady: clientReady) &&
      (mode == 0 ? admitsLegacySession(data) : admitsQueuedSession(data,
          clientReady: clientReady));

  /// Queue admission requires an explicit server mode and a fully ready client.
  static bool admitsQueuedSession(Map<String, dynamic> data, {required bool clientReady}) =>
      clientReady && data['success'] == true &&
      (!data.containsKey('deliveryProtocolVersion') || data['deliveryProtocolVersion'] == 1) &&
      data['deliveryVersion'] is int && data['deliveryVersion'] == 1 &&
      data['allowMessages'] == true;

  static bool confirmsV2Invitation(Map<String, dynamic> data, {required bool clientReady}) =>
      clientReady && data['success'] == true &&
      data['approvalVersion'] is int && data['approvalVersion'] == 1 &&
      data['ownerApprovalRequired'] == true &&
      data['deliveryVersion'] is int && data['deliveryVersion'] == 1 &&
      data['asyncVersion'] is int && data['asyncVersion'] == 1 &&
      data['deliveryProtocolVersion'] is int && data['deliveryProtocolVersion'] == 2 &&
      data['allowMessages'] == true &&
      data['allowCalls'] == false && data['allowFiles'] == false;

  static bool isLegacyEnvelope(Map<String, dynamic> data) =>
      !data.containsKey('deliveryVersion') && !data.containsKey('sequence') && !data.containsKey('deliveryProtocolVersion');

  static bool isQueueControl(Object? type) => const <String>{
    'temporary_delivery_available_v1',
    'temporary_delivery_empty_v1',
    'temporary_delivery_ack_status_v1',
    'temporary_delivery_error_v1',
  }.contains(type);

  /// Current sender uses legacy forwarding. A queue receipt cannot complete
  /// a legacy send request, even if the server reports success.
  static bool acceptedSend(Map<String, dynamic> data) =>
      isLegacyEnvelope(data) &&
      data['success'] == true &&
      data['delivered'] == true;

  /// Server acceptance means durable queue storage or a prior ACK, not read.
  static bool acceptedQueuedSend(Map<String, dynamic> data) =>
      data['deliveryVersion'] is int && data['deliveryVersion'] == 1 &&
      data['success'] == true && data['delivered'] == false &&
      ((data['queued'] == true && data['acknowledged'] == false) ||
       (data['queued'] == false && data['acknowledged'] == true));

  /// Strict parser for the future durable receive transaction. No crypto or
  /// storage side effects; invalid/unknown versions are rejected.
  static bool validQueuedEnvelope(
    Map<String, dynamic> data, {
    required String sessionId,
    required String role,
  }) {
    final id = data['messageId'];
    final time = data['time'];
    final ciphertext = data['ciphertext'];
    return !data.containsKey('sequence') &&
        (!data.containsKey('deliveryProtocolVersion') || data['deliveryProtocolVersion'] == 1) &&
        data['deliveryVersion'] is int && data['deliveryVersion'] == 1 &&
        RegExp(r'^[a-f0-9]{48}$').hasMatch(sessionId) &&
        data['sessionId'] == sessionId &&
        (role == 'owner' || role == 'guest') &&
        data['role'] == role &&
        id is String && RegExp(r'^[a-zA-Z0-9_-]{6,120}$').hasMatch(id) &&
        time is String && DateTime.tryParse(time) != null &&
        data['e2ee'] == true && data['e2eeVersion'] == 2 &&
        data['e2eeProtocol'] == 'signal' &&
        (data['cipherType'] == 2 || data['cipherType'] == 3) &&
        ciphertext is String && ciphertext.isNotEmpty &&
        ciphertext.length <= 1024 * 1024 &&
        RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(ciphertext) &&
        ciphertext.length % 4 == 0;
  }
}
