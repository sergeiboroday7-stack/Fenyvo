import 'package:flutter_test/flutter_test.dart';
import 'package:fenyvo/services/chat_mute_policy.dart';

void main() {
  final now = DateTime.utc(2026, 12, 5, 12);

  final durations = {
    ChatMuteDuration.fifteenMinutes: 15,
    ChatMuteDuration.oneHour: 60,
    ChatMuteDuration.eightHours: 480,
    ChatMuteDuration.twentyFourHours: 1440,
  };

  for (final entry in durations.entries) {
    test('exact duration ${entry.key.name}', () {
      final deadline = ChatMutePolicy.deadline(entry.key, now);

      expect(
        deadline,
        now.add(Duration(minutes: entry.value)).millisecondsSinceEpoch,
      );

      expect(ChatMutePolicy.isMuted(deadline, now), isTrue);

      expect(
        ChatMutePolicy.isMuted(
          deadline,
          DateTime.fromMillisecondsSinceEpoch(deadline - 1, isUtc: true),
        ),
        isTrue,
      );

      expect(
        ChatMutePolicy.isMuted(
          deadline,
          DateTime.fromMillisecondsSinceEpoch(deadline, isUtc: true),
        ),
        isFalse,
      );
    });
  }

  test('indefinite mute survives time advancement', () {
    final deadline = ChatMutePolicy.deadline(ChatMuteDuration.forever, now);

    expect(deadline, ChatMutePolicy.forever);
    expect(ChatMutePolicy.isMuted(deadline, now), isTrue);
    expect(
      ChatMutePolicy.isMuted(deadline, now.add(const Duration(days: 3650))),
      isTrue,
    );
  });

  test('manual unmute and invalid values', () {
    expect(ChatMutePolicy.isMuted(null, now), isFalse);
    expect(ChatMutePolicy.isMuted(0, now), isFalse);
    expect(ChatMutePolicy.isMuted(-2, now), isFalse);
    expect(ChatMutePolicy.isMuted(1, now), isFalse);
  });

  for (final scope in ChatMuteScope.values) {
    test('sound enabled by default ${scope.name}', () {
      expect(ChatMutePolicy.allowsSound(scope: scope, now: now), isTrue);
    });

    test('individual mute ${scope.name}', () {
      expect(
        ChatMutePolicy.allowsSound(
          scope: scope,
          now: now,
          chatMutedUntil: ChatMutePolicy.forever,
        ),
        isFalse,
      );
    });

    test('system silence takes priority ${scope.name}', () {
      expect(
        ChatMutePolicy.allowsSound(
          scope: scope,
          now: now,
          systemAllowsSound: false,
        ),
        isFalse,
      );
    });

    test('expired mute restores sound ${scope.name}', () {
      expect(
        ChatMutePolicy.allowsSound(
          scope: scope,
          now: now,
          chatMutedUntil: now.millisecondsSinceEpoch,
        ),
        isTrue,
      );
    });

    test('global regular silence ${scope.name}', () {
      expect(
        ChatMutePolicy.allowsSound(scope: scope, now: now, regularSilent: true),
        scope == ChatMuteScope.enigma,
      );
    });

    test('global ENIGMA silence ${scope.name}', () {
      expect(
        ChatMutePolicy.allowsSound(scope: scope, now: now, enigmaSilent: true),
        scope != ChatMuteScope.enigma,
      );
    });
  }

  test('individual unmute cannot bypass global silence', () {
    expect(
      ChatMutePolicy.allowsSound(
        scope: ChatMuteScope.enigma,
        now: now,
        enigmaSilent: true,
        chatMutedUntil: null,
      ),
      isFalse,
    );
  });

  test('both global modes can be enabled independently', () {
    for (final scope in ChatMuteScope.values) {
      expect(
        ChatMutePolicy.allowsSound(
          scope: scope,
          now: now,
          regularSilent: true,
          enigmaSilent: true,
        ),
        isFalse,
      );
    }
  });
}
