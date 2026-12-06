enum ChatMuteScope { privateChat, groupChat, enigma }

enum ChatMuteDuration {
  fifteenMinutes,
  oneHour,
  eightHours,
  twentyFourHours,
  forever,
}

class ChatMutePolicy {
  static const int forever = -1;

  static int deadline(ChatMuteDuration duration, DateTime now) {
    final minutes = switch (duration) {
      ChatMuteDuration.fifteenMinutes => 15,
      ChatMuteDuration.oneHour => 60,
      ChatMuteDuration.eightHours => 480,
      ChatMuteDuration.twentyFourHours => 1440,
      ChatMuteDuration.forever => -1,
    };

    if (minutes == -1) return forever;

    return now.toUtc().add(Duration(minutes: minutes)).millisecondsSinceEpoch;
  }

  static bool isMuted(int? until, DateTime now) {
    if (until == null) return false;
    if (until == forever) return true;
    if (until <= 0) return false;

    return until > now.toUtc().millisecondsSinceEpoch;
  }

  static bool allowsSound({
    required ChatMuteScope scope,
    required DateTime now,
    int? chatMutedUntil,
    bool regularSilent = false,
    bool enigmaSilent = false,
    bool systemAllowsSound = true,
  }) {
    if (!systemAllowsSound) return false;

    final globallyMuted = scope == ChatMuteScope.enigma
        ? enigmaSilent
        : regularSilent;

    return !globallyMuted && !isMuted(chatMutedUntil, now);
  }
}
