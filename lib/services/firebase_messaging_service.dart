import 'dart:async';
import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';

import 'notification_service.dart';
import 'app_update_service.dart';
import 'system_call_service.dart';
import 'socket_service.dart';
import 'chat_mute_store.dart';
import 'chat_mute_policy.dart';
import 'background_push_resolver.dart';
import 'background_push_account_binding.dart';
import 'push_duplicate_guard.dart';

class FirebaseMessagingService {
  FirebaseMessagingService._();

  static final FirebaseMessagingService instance = FirebaseMessagingService._();

  FirebaseMessaging get _messaging => FirebaseMessaging.instance;

  final StreamController<String> _notificationTapController =
      StreamController<String>.broadcast();

  final _foregroundDuplicateGuard = PushDuplicateGuard();

  String? _duplicateOwner;

  String? _token;

  String? _initialPayload;

  String? get token => _token;

  Stream<String> get notificationTapStream => _notificationTapController.stream;

  Future<void> initialize() async {
    if (Platform.isWindows) {
      print('🪟 Windows: FCM отключён');
      return;
    }

    await _requestPermission();

    await _loadToken();

    await _loadInitialMessage();

    _listenTokenRefresh();

    _listenForegroundMessages();

    _listenNotificationTaps();
  }

  Future<void> _requestPermission() async {
    final settings = await _messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );

    print(
      '🔔 FCM permission: '
      '${settings.authorizationStatus}',
    );
  }

  Future<void> _loadToken() async {
    try {
      _token = await _messaging.getToken();

      if (_token != null && _token!.isNotEmpty) {
        print('🔥 FCM token получен');
      } else {
        print('⚠️ FCM token не получен');
      }
    } catch (error) {
      print(
        '❌ Ошибка получения FCM token: '
        '$error',
      );
    }
  }

  // ========================================
  // FCM — ЗАПУСК ПРИЛОЖЕНИЯ ЧЕРЕЗ PUSH
  // ========================================

  Future<void> _loadInitialMessage() async {
    try {
      final message = await _messaging.getInitialMessage();

      if (message == null) {
        return;
      }

      final payload = _buildPayload(message);

      if (payload == null || payload.isEmpty) {
        return;
      }

      _initialPayload = payload;

      print(
        '🔥 Приложение запущено через FCM: '
        '$payload',
      );
    } catch (error) {
      print(
        '❌ Ошибка getInitialMessage: '
        '$error',
      );
    }
  }

  // ========================================
  // FCM — НАЖАТИЕ НА PUSH ИЗ ФОНА
  // ========================================

  void _listenNotificationTaps() {
    FirebaseMessaging.onMessageOpenedApp.listen(
      (RemoteMessage message) {
        final payload = _buildPayload(message);

        if (payload == null || payload.isEmpty) {
          return;
        }

        print(
          '👆 Нажатие на FCM уведомление: '
          '$payload',
        );

        _notificationTapController.add(payload);
      },
      onError: (Object error) {
        print(
          '❌ Ошибка FCM notification tap: '
          '$error',
        );
      },
    );
  }

  // ========================================
  // ФОРМИРОВАНИЕ PAYLOAD
  // ========================================

  String? _buildPayload(RemoteMessage message) {
    final data = message.data;

    final type = data['type']?.toString().trim() ?? '';

    if (type == 'app_update') {
      AppUpdateService.instance.signalReleaseAvailable();
      return 'app_update';
    }

    if (type == 'group_call_started') {
      final groupId = data['groupId']?.toString().trim() ?? '';
      return groupId.isEmpty ? null : 'group:$groupId';
    }

    switch (type) {
      case 'enigma_direct_invite':
        return 'enigma:invite';
      case 'enigma_message':
        return 'enigma:message';
      case 'enigma_join_approval':
        return 'enigma:approval';
      case 'enigma_join_ready':
        return 'enigma:ready';
    }

    final sender = data['sender']?.toString().trim() ?? '';

    if (sender.isEmpty) {
      return null;
    }

    if (type == 'reaction') {
      return 'reaction:$sender';
    }

    return 'message:$sender';
  }

  // ========================================
  // ПОЛУЧИТЬ PAYLOAD ПРИ ЗАПУСКЕ
  // ========================================

  String? takeInitialPayload() {
    final payload = _initialPayload;

    _initialPayload = null;

    return payload;
  }

  void _listenTokenRefresh() {
    _messaging.onTokenRefresh.listen(
      (newToken) {
        _token = newToken;

        print('🔄 FCM token обновлён');
        SocketService.instance.registerCurrentFcmToken();
      },
      onError: (Object error) {
        print(
          '❌ Ошибка обновления FCM token: '
          '$error',
        );
      },
    );
  }

  Future<void> _notifyForegroundEnigmaInviteWithMute(String kind) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation;

    if (account == null || account.isEmpty || !current()) {
      return;
    }

    var silent = true;

    try {
      silent = await ChatMuteStore().globalSilent(
        accountId: account,
        enigma: true,
      );
    } catch (_) {
      // Keep the visual notification silent on read failure.
    }

    if (!current()) return;

    try {
      await NotificationService.instance.showEnigmaInviteNotification(
        kind: kind,
        silent: silent,
      );
    } catch (_) {}
  }

  Future<void> _notifyForegroundPrivateWithMute({
    required String sender,
    required Future<void> Function(bool silent) show,
  }) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        socket.isAuthenticated &&
        socket.currentUser == owner &&
        socket.currentAccountId == account &&
        socket.deviceTransferSessionGeneration == generation;

    if (owner == null || !current() || sender.isEmpty) {
      return;
    }

    var silent = true;

    if (account != null && account.isNotEmpty) {
      try {
        silent = !await ChatMuteStore().allowsSound(
          accountId: account,
          scope: ChatMuteScope.privateChat,
          chatId: sender,
          now: DateTime.now(),
        );
      } catch (_) {
        // An unreadable mute preference cannot authorize sound.
      }
    }

    if (!current()) return;

    try {
      await show(silent);
    } catch (_) {
      // Do not log private notification contents.
    }
  }

  Future<void> _handleNegotiatedForegroundPush(RemoteMessage message) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        socket.isAuthenticated &&
        account != null &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation;

    if (!current()) return;

    final registration = message.data['registrationId'];

    if (registration is! String ||
        !BackgroundPushAccountBinding.validRegistration(registration)) {
      return;
    }

    try {
      final binding = await BackgroundPushAccountStore().resolve(registration);

      if (!current() || binding == null || binding.accountId != account) {
        return;
      }

      // The authenticated socket delivers and presents the event.
      // A foreground wakeup must not play duplicate audio or
      // create another notification for the same activity.
    } catch (_) {
      // Never log protected notification metadata.
    }
  }

  void _listenForegroundMessages() {
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      if (message.data['type'] == 'call_invite' ||
          message.data['type'] == 'call_cancel') {
        unawaited(SystemCallService.instance.foregroundPush(message.data));
        return;
      }
      if (message.data['type'] == 'app_update') {
        AppUpdateService.instance.signalReleaseAvailable();
        return;
      }
      final socket = SocketService.instance;
      final owner = socket.currentAccountId;

      if (_duplicateOwner != owner) {
        _foregroundDuplicateGuard.clear();
        _duplicateOwner = owner;
      }

      if (socket.isAuthenticated &&
          !_foregroundDuplicateGuard.accept(
            accountId: owner,
            messageId: message.messageId,
            type: message.data['type']?.toString() ?? 'message',
            now: DateTime.now(),
          )) {
        return;
      }

      // Negotiated data-only events are wakeups.
      // While the authenticated foreground socket is active,
      // the socket owns message presentation and sound.
      // Do not create a second notification from Firebase.
      if (const bool.fromEnvironment(
            'FENYVO_BACKGROUND_PUSH_BINDING_TEST',
            defaultValue: false,
          ) &&
          message.data['localPushVersion'] == '1' &&
          BackgroundPushResolver.supportedTypes.contains(
            message.data['type'],
          )) {
        unawaited(_handleNegotiatedForegroundPush(message));
        return;
      }

      if (message.data['type'] == 'enigma_direct_invite') {
        SocketService.instance.requestPendingEnigmaInvites();
        unawaited(_notifyForegroundEnigmaInviteWithMute('invite'));
        return;
      }
      if (message.data['type'] == 'enigma_join_approval' ||
          message.data['type'] == 'enigma_join_ready') {
        SocketService.instance.requestPendingEnigmaInvites();
        final kind = message.data['type'] == 'enigma_join_ready'
            ? 'ready'
            : 'approval';
        unawaited(_notifyForegroundEnigmaInviteWithMute(kind));
        return;
      }
      if (message.data['type'] == 'enigma_message') {
        // Foreground ENIGMA notifications are emitted by the authenticated
        // and decrypted socket delivery path, not by the FCM wake-up hint.
        return;
      }
      print(
        '📩 FCM сообщение получено '
        'при открытом приложении',
      );

      final notification = message.notification;

      final type = message.data['type']?.toString().trim() ?? 'message';

      if (type == 'group_call_started') {
        final groupId = message.data['groupId']?.toString().trim() ?? '';
        final startedBy = message.data['startedBy']?.toString().trim() ?? '';
        if (groupId.isNotEmpty && startedBy.isNotEmpty) {
          unawaited(
            NotificationService.instance.showGroupMessageNotification(
              groupId: groupId,
              from: startedBy,
              message: notification?.body?.trim().isNotEmpty == true
                  ? notification!.body!.trim()
                  : '$startedBy начал(а) групповой видеозвонок',
            ),
          );
        }
        return;
      }

      final sender = message.data['sender']?.toString().trim() ?? '';

      if (sender.isEmpty) {
        return;
      }

      if (type == 'reaction') {
        unawaited(
          _notifyForegroundPrivateWithMute(
            sender: sender,
            show: (silent) => NotificationService.instance
                .showReactionNotification(from: sender, silent: silent),
          ),
        );

        return;
      }

      final messageType =
          message.data['messageType']?.toString().trim() ?? 'text';

      final voiceDurationMs = int.tryParse(
        message.data['voiceDurationMs']?.toString() ?? '',
      );

      final fileName = message.data['fileName']?.toString().trim();

      final body = notification?.body?.trim().isNotEmpty == true
          ? notification!.body!.trim()
          : message.data['preview']?.toString().trim() ?? 'Новое сообщение';

      unawaited(
        _notifyForegroundPrivateWithMute(
          sender: sender,
          show: (silent) =>
              NotificationService.instance.showMessageNotification(
                from: sender,
                message: body,
                messageType: messageType,
                voiceDurationMs: voiceDurationMs,
                fileName: fileName,
                silent: silent,
              ),
        ),
      );
    });
  }
}
