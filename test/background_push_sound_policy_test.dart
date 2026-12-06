import 'package:flutter_test/flutter_test.dart';

import '../lib/services/background_push_sound_policy.dart';

void main() {
  const audible = BackgroundPushSoundDecision.audible;
  const silent = BackgroundPushSoundDecision.silent;
  const legacy = BackgroundPushSoundDecision.legacy;

  BackgroundPushSoundDecision decide(
    String type, {
    bool local = true,
    bool account = true,
    bool readable = true,
    bool system = true,
    bool regularMuted = false,
    bool enigmaMuted = false,
    bool individual = false,
    bool target = false,
    bool anyEnigmaMute = false,
  }) => BackgroundPushSoundPolicy.decide(
    type: type,
    localProtocol: local,
    accountVerified: account,
    preferencesReadable: readable,
    systemAllowsSound: system,
    globalRegularMuted: regularMuted,
    globalEnigmaMuted: enigmaMuted,
    individualMuted: individual,
    enigmaTargetVerified: target,
    enigmaHasIndividualMutes: anyEnigmaMute,
  );

  test('legacy clients keep existing notification route', () {
    expect(decide('message', local: false), legacy);
    expect(decide('enigma_message', local: false), legacy);
  });

  test('calls never enter message mute policy', () {
    for (final type in ['call_invite', 'call_cancel', 'group_call_started']) {
      expect(
        decide(type, regularMuted: true, enigmaMuted: true, system: false),
        legacy,
      );
    }
  });

  test('updates and unknown events remain unchanged', () {
    expect(decide('app_update'), legacy);
    expect(decide('unknown'), legacy);
  });

  test('ordinary notification retains audio by default', () {
    expect(decide('message'), audible);
    expect(decide('reaction'), audible);
    expect(decide('group_message'), audible);
  });

  test('individual ordinary mute is respected', () {
    expect(decide('message', individual: true), silent);
    expect(decide('reaction', individual: true), silent);
    expect(decide('group_message', individual: true), silent);
  });

  test('regular global mute is independent of ENIGMA', () {
    expect(decide('message', regularMuted: true), silent);
    expect(decide('enigma_message', regularMuted: true), audible);
  });

  test('ENIGMA global mute covers all four event kinds', () {
    for (final type in [
      'enigma_message',
      'enigma_direct_invite',
      'enigma_join_approval',
      'enigma_join_ready',
    ]) {
      expect(decide(type, enigmaMuted: true), silent);
    }

    expect(decide('message', enigmaMuted: true), audible);
  });

  test('verified ENIGMA target can be muted individually', () {
    expect(decide('enigma_message', individual: true, target: true), silent);
  });

  test('ambiguous anonymous message stays silent if needed', () {
    expect(decide('enigma_message', anyEnigmaMute: true), silent);
  });

  test('verified unmuted target remains audible', () {
    expect(
      decide('enigma_message', target: true, anyEnigmaMute: true),
      audible,
    );
  });

  test('individual message mute does not mute new invitations', () {
    expect(decide('enigma_direct_invite', anyEnigmaMute: true), audible);
  });

  test('unverified account never authorizes audio', () {
    expect(decide('message', account: false), silent);
    expect(decide('enigma_message', account: false), silent);
  });

  test('unreadable preferences fail safely', () {
    expect(decide('message', readable: false), silent);
    expect(decide('enigma_message', readable: false), silent);
  });

  test('system sound restrictions take precedence', () {
    expect(decide('message', system: false), silent);
    expect(decide('enigma_join_ready', system: false), silent);
  });
}
