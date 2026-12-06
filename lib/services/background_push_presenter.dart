import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'background_push_resolver.dart';
import 'background_push_tap_route.dart';

typedef BackgroundNotificationPlan = ({
  int id,
  String title,
  String body,
  String channel,
  String? sound,
  bool silent,
});

class BackgroundPushPresenter {
  static const _texts = <String, Map<String, String>>{
    'ru': {
      'message': 'Новое сообщение',
      'group_message': 'Новое сообщение в группе',
      'reaction': 'Новая реакция',
      'enigma_message': 'Новое защищенное сообщение',
      'enigma_direct_invite': 'Новое анонимное приглашение',
      'enigma_join_approval': 'Приглашение принято. Подтвердите вход',
      'enigma_join_ready': 'Ваш защищенный чат готов',
    },
    'uk': {
      'message': 'Нове повідомлення',
      'group_message': 'Нове повідомлення у групі',
      'reaction': 'Нова реакція',
      'enigma_message': 'Нове захищене повідомлення',
      'enigma_direct_invite': 'Нове анонімне запрошення',
      'enigma_join_approval': 'Запрошення прийнято. Підтвердьте вхід',
      'enigma_join_ready': 'Ваш захищений чат готовий',
    },
    'en': {
      'message': 'New message',
      'group_message': 'New group message',
      'reaction': 'New reaction',
      'enigma_message': 'New secure message',
      'enigma_direct_invite': 'New anonymous invitation',
      'enigma_join_approval': 'Invitation accepted. Confirm connection',
      'enigma_join_ready': 'Your secure chat is ready',
    },
  };

  static BackgroundNotificationPlan? plan({
    required Map<String, dynamic> data,
    required BackgroundPushRoute route,
    required String language,
  }) {
    if (route != BackgroundPushRoute.audible &&
        route != BackgroundPushRoute.silent) {
      return null;
    }

    final type = data['type'];

    if (type is! String ||
        !BackgroundPushResolver.supportedTypes.contains(type)) {
      return null;
    }

    final silent = route == BackgroundPushRoute.silent;
    final enigma = type.startsWith('enigma_');
    final body = (_texts[language] ?? _texts['en']!)[type];

    if (body == null) return null;

    late String channel;
    String? sound;
    late int id;

    switch (type) {
      case 'enigma_message':
        id = 873535;
        channel = silent
            ? 'fenyvo_enigma_messages_silent_v1'
            : 'fenyvo_enigma_messages_v2';
        sound = 'fenyvo_enigma_phantom';
        break;

      case 'enigma_direct_invite':
      case 'enigma_join_approval':
      case 'enigma_join_ready':
        id = 873534;
        channel = silent
            ? 'fenyvo_enigma_invites_silent_v1'
            : 'fenyvo_enigma_invites_v2';
        sound = 'fenyvo_enigma_arrival';
        break;

      case 'group_message':
        id = 873538;
        channel = silent
            ? 'fenyvo_group_messages_silent_v1'
            : 'spartan_group_messages';
        break;

      case 'reaction':
        id = 873539;
        channel = silent ? 'fenyvo_reactions_silent_v1' : 'spartan_reactions';
        break;

      default:
        id = 873537;
        channel = silent
            ? 'fenyvo_private_messages_silent_v1'
            : 'spartan_messages_v2';
        sound = 'fenyvo_halo';
    }

    return (
      id: id,
      title: enigma ? 'FENYVO ENIGMA' : 'FENYVO',
      body: body,
      channel: channel,
      sound: silent ? null : sound,
      silent: silent,
    );
  }

  Future<bool> show({
    required Map<String, dynamic> data,
    required String language,
    required bool systemAllowsSound,
    required DateTime now,
  }) async {
    if (!Platform.isAndroid) return false;

    if (!const bool.fromEnvironment(
      'FENYVO_BACKGROUND_PUSH_BINDING_TEST',
      defaultValue: false,
    )) {
      return false;
    }

    final route = await BackgroundPushResolver().resolve(
      data,
      systemAllowsSound: systemAllowsSound,
      now: now,
    );

    final notification = plan(data: data, route: route, language: language);

    if (notification == null) return false;

    final plugin = FlutterLocalNotificationsPlugin();

    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );

    // Revalidate registration and mute policy after initialization.
    final latest = await BackgroundPushResolver().resolve(
      data,
      systemAllowsSound: systemAllowsSound,
      now: DateTime.now(),
    );

    final current = plan(data: data, route: latest, language: language);

    if (current == null) return false;

    await plugin.show(
      id: current.id,
      payload: BackgroundPushTapRoute.encode(data),
      title: current.title,
      body: current.body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          current.channel,
          current.title,
          importance: Importance.high,
          priority: Priority.high,
          playSound: !current.silent,
          enableVibration: !current.silent,
          visibility: NotificationVisibility.private,
          sound: current.sound == null
              ? null
              : RawResourceAndroidNotificationSound(current.sound!),
        ),
      ),
    );

    return true;
  }
}
