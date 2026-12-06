import 'package:flutter_test/flutter_test.dart';

import '../lib/services/background_push_presenter.dart';
import '../lib/services/background_push_resolver.dart';

void main() {
  BackgroundNotificationPlan? plan(
    String type, {
    BackgroundPushRoute route = BackgroundPushRoute.audible,
    String language = 'en',
  }) => BackgroundPushPresenter.plan(
    data: {
      'type': type,
      'sender': 'private-sender',
      'sessionId': 'private-session',
      'preview': 'private-message',
      'registrationId': 'private-registration',
    },
    route: route,
    language: language,
  );

  test('rejected and legacy events never create local cards', () {
    expect(plan('message', route: BackgroundPushRoute.reject), isNull);
    expect(plan('message', route: BackgroundPushRoute.legacy), isNull);
  });

  test('calls and updates cannot enter message presenter', () {
    expect(plan('call_invite'), isNull);
    expect(plan('call_cancel'), isNull);
    expect(plan('group_call_started'), isNull);
    expect(plan('app_update'), isNull);
  });

  test('ordinary messages retain Halo sound', () {
    final result = plan('message')!;

    expect(result.channel, 'spartan_messages_v2');
    expect(result.sound, 'fenyvo_halo');
    expect(result.silent, isFalse);
  });

  test('ENIGMA messages retain Phantom sound', () {
    final result = plan('enigma_message')!;

    expect(result.channel, 'fenyvo_enigma_messages_v2');
    expect(result.sound, 'fenyvo_enigma_phantom');
  });

  test('ENIGMA invitations retain Arrival sound', () {
    for (final type in [
      'enigma_direct_invite',
      'enigma_join_approval',
      'enigma_join_ready',
    ]) {
      final result = plan(type)!;

      expect(result.channel, 'fenyvo_enigma_invites_v2');
      expect(result.sound, 'fenyvo_enigma_arrival');
    }
  });

  test('all muted events use silent channels', () {
    for (final type in BackgroundPushResolver.supportedTypes) {
      final result = plan(type, route: BackgroundPushRoute.silent)!;

      expect(result.silent, isTrue);
      expect(result.sound, isNull);
      expect(result.channel, endsWith('_silent_v1'));
    }
  });

  test('protected notifications contain no private push fields', () {
    for (final type in BackgroundPushResolver.supportedTypes) {
      final result = plan(type)!;

      expect(result.toString(), isNot(contains('private-sender')));
      expect(result.toString(), isNot(contains('private-session')));
      expect(result.toString(), isNot(contains('private-message')));
      expect(result.toString(), isNot(contains('private-registration')));
    }
  });

  test('ENIGMA supports three languages', () {
    expect(
      plan('enigma_message', language: 'ru')!.body,
      'Новое защищенное сообщение',
    );

    expect(
      plan('enigma_message', language: 'uk')!.body,
      'Нове захищене повідомлення',
    );

    expect(plan('enigma_message', language: 'en')!.body, 'New secure message');
  });

  test('unsupported language uses English', () {
    expect(
      plan('enigma_message', language: 'unknown')!.body,
      'New secure message',
    );
  });

  test('notification categories have separate stable IDs', () {
    final ids = [
      plan('message')!.id,
      plan('group_message')!.id,
      plan('reaction')!.id,
      plan('enigma_message')!.id,
      plan('enigma_direct_invite')!.id,
    ];

    expect(ids.toSet().length, ids.length);
  });
}
