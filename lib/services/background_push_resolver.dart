import 'background_push_account_binding.dart';
import 'background_push_sound_policy.dart';
import 'chat_mute_policy.dart';
import 'chat_mute_store.dart';

enum BackgroundPushRoute { legacy, reject, audible, silent }

class BackgroundPushResolver {
  static const supportedTypes = <String>{
    'message',
    'group_message',
    'reaction',
    'enigma_message',
    'enigma_direct_invite',
    'enigma_join_approval',
    'enigma_join_ready',
  };

  Future<BackgroundPushRoute> resolve(
    Map<String, dynamic> data, {
    required bool systemAllowsSound,
    required DateTime now,
  }) async {
    final type = data['type'];

    if (type is! String || !supportedTypes.contains(type)) {
      return BackgroundPushRoute.legacy;
    }

    if (data['localPushVersion'] != '1') {
      return BackgroundPushRoute.legacy;
    }

    final registration = data['registrationId'];

    if (registration is! String ||
        !BackgroundPushAccountBinding.validRegistration(registration)) {
      return BackgroundPushRoute.reject;
    }

    final accountStore = BackgroundPushAccountStore();

    BackgroundPushAccountBinding? binding;

    try {
      binding = await accountStore.resolve(registration);
    } catch (_) {
      return BackgroundPushRoute.reject;
    }

    if (binding == null) {
      return BackgroundPushRoute.reject;
    }

    ChatMuteScope? scope;
    String? chatId;

    if (type == 'message' || type == 'reaction') {
      scope = ChatMuteScope.privateChat;

      final sender = data['sender'];

      if (sender is String) {
        chatId = sender.trim();
      }
    } else if (type == 'group_message') {
      scope = ChatMuteScope.groupChat;

      final group = data['groupId'];

      if (group is String) {
        chatId = group.trim();
      }
    }

    final targetInvalid =
        scope != null &&
        (chatId == null || chatId.isEmpty || chatId.length > 256);

    var route = BackgroundPushRoute.silent;

    if (!targetInvalid) {
      try {
        final state = await ChatMuteStore().backgroundSnapshot(
          accountId: binding.accountId,
          now: now,
          scope: scope,
          chatId: chatId,
        );

        final decision = BackgroundPushSoundPolicy.decide(
          type: type,
          localProtocol: true,
          accountVerified: true,
          preferencesReadable: true,
          systemAllowsSound: systemAllowsSound,
          globalRegularMuted: state.regularMuted,
          globalEnigmaMuted: state.enigmaMuted,
          individualMuted: state.individualMuted,
          enigmaTargetVerified: false,
          enigmaHasIndividualMutes: state.anyEnigmaMute,
        );

        if (decision == BackgroundPushSoundDecision.audible) {
          route = BackgroundPushRoute.audible;
        }
      } catch (_) {
        // A preference failure must not authorize audio.
        route = BackgroundPushRoute.silent;
      }
    }

    // Account ownership can change while reading preferences.
    try {
      final latest = await accountStore.resolve(registration);

      if (latest == null ||
          latest.accountId != binding.accountId ||
          latest.registrationId != binding.registrationId) {
        return BackgroundPushRoute.reject;
      }
    } catch (_) {
      return BackgroundPushRoute.reject;
    }

    return route;
  }
}
