enum BackgroundPushSoundDecision { legacy, audible, silent }

class BackgroundPushSoundPolicy {
  static const _enigma = <String>{
    'enigma_message',
    'enigma_direct_invite',
    'enigma_join_approval',
    'enigma_join_ready',
  };

  static const _regular = <String>{'message', 'group_message', 'reaction'};

  static BackgroundPushSoundDecision decide({
    required String type,
    required bool localProtocol,
    required bool accountVerified,
    required bool preferencesReadable,
    required bool systemAllowsSound,
    bool globalRegularMuted = false,
    bool globalEnigmaMuted = false,
    bool individualMuted = false,
    bool enigmaTargetVerified = false,
    bool enigmaHasIndividualMutes = false,
  }) {
    // Calls, updates and unknown events retain their existing route.
    if (!localProtocol ||
        (!_regular.contains(type) && !_enigma.contains(type))) {
      return BackgroundPushSoundDecision.legacy;
    }

    if (!accountVerified || !preferencesReadable || !systemAllowsSound) {
      return BackgroundPushSoundDecision.silent;
    }

    if (_enigma.contains(type)) {
      if (globalEnigmaMuted) {
        return BackgroundPushSoundDecision.silent;
      }

      if (type == 'enigma_message') {
        if (enigmaTargetVerified && individualMuted) {
          return BackgroundPushSoundDecision.silent;
        }

        // An anonymous wake-up hint does not identify a session.
        // Do not guess which protected conversation generated it.
        if (!enigmaTargetVerified && enigmaHasIndividualMutes) {
          return BackgroundPushSoundDecision.silent;
        }
      }

      return BackgroundPushSoundDecision.audible;
    }

    if (globalRegularMuted || individualMuted) {
      return BackgroundPushSoundDecision.silent;
    }

    return BackgroundPushSoundDecision.audible;
  }
}
