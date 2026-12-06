class EnigmaSessionLifetime {
  static const inviteDurations = <int>[60, 1440, 10080, 43200];
  static const chatDurations = <int?>[15, 60, 1440, 43200, null];
  final DateTime? expiresAt;
  final bool unlimited;
  const EnigmaSessionLifetime._(this.expiresAt, this.unlimited);
  static bool validInviteDuration(Object? value) =>
      value is int && inviteDurations.contains(value);
  static bool validChatDuration(Object? value) =>
      value == null || (value is int && chatDurations.contains(value));
  static EnigmaSessionLifetime? fromServer(Map<String, dynamic> data, DateTime now) {
    if (data['asyncVersion'] != 1 || data['deliveryVersion'] != 1 ||
        data['deliveryProtocolVersion'] != 2) return null;
    if (!data.containsKey('expiresAt')) return null;
    final raw = data['expiresAt'];
    if (data['unlimited'] == true) {
      return raw == null ? const EnigmaSessionLifetime._(null, true) : null;
    }
    if (data['unlimited'] != false || raw is! String) return null;
    final expiry = DateTime.tryParse(raw)?.toUtc();
    if (expiry == null || !expiry.isAfter(now.toUtc())) return null;
    if (expiry.isAfter(now.toUtc().add(const Duration(days: 31)))) return null;
    return EnigmaSessionLifetime._(expiry, false);
  }
  bool isActiveAt(DateTime now) => unlimited || expiresAt!.isAfter(now.toUtc());
  Duration? remainingAt(DateTime now) {
    if (unlimited) return null;
    final remaining = expiresAt!.difference(now.toUtc());
    return remaining.isNegative ? Duration.zero : remaining;
  }
}
