import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../lib/services/background_push_account_binding.dart';
import '../lib/services/background_push_tap_route.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accountA = '12345678-1234-4234-8234-123456789abc';
  const accountB = '12345678-1234-4234-8234-123456789abd';

  late BackgroundPushAccountBinding binding;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});

    binding = BackgroundPushAccountBinding.create(accountA);

    await BackgroundPushAccountStore().bind(binding, isCurrent: () => true);
  });

  String? encode(
    String type, {
    String sender = 'alice',
    String group = 'group-a',
    bool local = true,
  }) => BackgroundPushTapRoute.encode({
    'type': type,
    if (local) 'localPushVersion': '1',
    'registrationId': binding.registrationId,
    'sender': sender,
    'groupId': group,
    'sessionId': 'secret-session',
    'preview': 'secret-message',
    'inviteToken': 'secret-invite',
  });

  Future<String?> resolve(
    String payload, {
    String? account = accountA,
    bool Function()? current,
  }) => BackgroundPushTapRoute.resolve(
    payload,
    activeAccountId: account,
    isCurrent: current ?? () => true,
  );

  test('private message opens existing private route', () async {
    expect(await resolve(encode('message')!), 'message:alice');
  });

  test('reaction opens existing reaction route', () async {
    expect(await resolve(encode('reaction')!), 'reaction:alice');
  });

  test('group notification uses group identity', () async {
    expect(await resolve(encode('group_message')!), 'group:group-a');
  });

  test('ENIGMA notification routes remain anonymous', () async {
    const routes = {
      'enigma_message': 'enigma:message',
      'enigma_direct_invite': 'enigma:invite',
      'enigma_join_approval': 'enigma:approval',
      'enigma_join_ready': 'enigma:ready',
    };

    for (final entry in routes.entries) {
      final payload = encode(entry.key)!;

      expect(await resolve(payload), entry.value);
      expect(payload, isNot(contains('alice')));
      expect(payload, isNot(contains('secret-session')));
      expect(payload, isNot(contains('secret-message')));
      expect(payload, isNot(contains('secret-invite')));
      expect(payload, isNot(contains(accountA)));
    }
  });

  test('legacy push does not create new tap route', () {
    expect(encode('message', local: false), isNull);
  });

  test('calls remain outside message navigation', () {
    expect(encode('call_invite'), isNull);
    expect(encode('call_cancel'), isNull);
    expect(encode('group_call_started'), isNull);
  });

  test('unknown and update events are rejected', () {
    expect(encode('unknown'), isNull);
    expect(encode('app_update'), isNull);
  });

  test('invalid target cannot inject navigation route', () {
    expect(encode('message', sender: ''), isNull);
    expect(encode('message', sender: 'group:alice'), isNull);
    expect(encode('message', sender: ' alice'), isNull);
    expect(encode('message', sender: 'alice\n'), isNull);
  });

  test('logout invalidates previous notification route', () async {
    final payload = encode('message')!;

    await BackgroundPushAccountStore().clear();

    expect(await resolve(payload), isNull);
  });

  test('another account cannot consume old tap', () async {
    expect(await resolve(encode('message')!, account: accountB), isNull);
  });

  test('unauthenticated screen cannot consume local route', () async {
    expect(await resolve(encode('enigma_message')!, account: null), isNull);
  });

  test('account change during resolution rejects tap', () async {
    var checks = 0;

    expect(
      await resolve(encode('message')!, current: () => ++checks == 1),
      isNull,
    );
  });

  test('ENIGMA target injection is rejected', () async {
    final payload =
        BackgroundPushTapRoute.prefix +
        jsonEncode({
          'registration': binding.registrationId,
          'type': 'enigma_message',
          'target': 'secret-session',
        });

    expect(await resolve(payload), isNull);
  });

  test('malformed local route fails closed', () async {
    expect(await resolve('${BackgroundPushTapRoute.prefix}invalid'), isNull);

    expect(await resolve('message:alice'), isNull);
  });
}
