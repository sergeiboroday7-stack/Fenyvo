import '../services/background_push_tap_route.dart';
import '../widgets/fenyvo_platform_card.dart';
import '../widgets/fenyvo_profile_avatar.dart';
import '../widgets/fenyvo_centered_dialog.dart';
import '../services/message_content_gate.dart';
import 'recovery_setup_screen.dart';
import '../theme/fenyvo_theme.dart';

import 'dart:async';

import '../services/system_call_service.dart';
import '../services/call_service.dart';
import '../services/call_history_service.dart';
import '../services/pulse_service.dart';
import '../services/fenyvo_trust_service.dart';
import '../widgets/fenyvo_brand.dart';
import 'saved_messages_screen.dart';

import 'dart:convert';

import 'package:flutter/material.dart';

import '../widgets/fenyvo_mute_indicator.dart';

import '../services/chat_mute_policy.dart';
import '../services/chat_mute_store.dart';
import '../widgets/fenyvo_chat_mute_menu.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/socket_service.dart';
import '../services/temporary_chat_hub.dart';
import '../services/temporary_trust_l10n.dart';
import '../services/contact_link_service.dart';
import '../services/incoming_share_service.dart';
import '../services/notification_service.dart';
import '../services/firebase_messaging_service.dart';
import '../services/storage_service.dart';
import '../services/app_language_service.dart';
import '../services/presence_tracker.dart';
import '../settings_screen.dart';
import 'auth_screen.dart';
import 'chat_screen.dart';
import 'group_chat_screen.dart';
import 'group_create_screen.dart';
import 'contact_link_screen.dart';
import 'contacts_screen.dart';
import 'temporary_contact_screen.dart';

class ChatListScreen extends StatefulWidget {
  const ChatListScreen({
    super.key,
    this.enigmaEnded = false,
    this.enigmaPeerEnded = false,
  });

  final bool enigmaEnded;
  final bool enigmaPeerEnded;

  @override
  State<ChatListScreen> createState() => _ChatListScreenState();
}

class _ChatListScreenState extends State<ChatListScreen> {
  bool _showEnigmaEndNotice = true;
  // RECOVERY_MIGRATION_PROMPT_V1
  static final Set<String> _recoveryPromptedUsers = <String>{};

  Future<void> _offerRecoverySetup() async {
    final socket = SocketService.instance;
    final username = socket.currentUser;
    if (!mounted ||
        !socket.isAuthenticated ||
        socket.recoveryConfigured != false ||
        username == null ||
        username.isEmpty ||
        !_recoveryPromptedUsers.add(username))
      return;
    final configure = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(_tr('chatListRecoveryPromptTitle')),
        content: Text(_tr('chatListRecoveryPromptDescription')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(_tr('chatListRecoveryLater')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(_tr('chatListRecoverySetup')),
          ),
        ],
      ),
    );
    if (!mounted ||
        configure != true ||
        !socket.isAuthenticated ||
        socket.currentUser != username)
      return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const RecoverySetupScreen()),
    );
  }

  List<String> _chats = [];
  late final PresenceTracker _presence;
  List<String> get _onlineUsers =>
      _presence.onlineUsers.toList(growable: false);
  // SPARTAN_STAGE24_GROUPS
  List<Map<String, dynamic>> _groups = <Map<String, dynamic>>[];

  bool _isLoading = true;
  final _search = TextEditingController();
  int _filter = 0;
  int _section = 0;
  bool _desktopSaved = false;
  Map<String, dynamic>? _selectedDesktopGroup;

  String? _selectedDesktopUser;
  bool _desktopProfileVisible = true;
  static const _contactsWidthKey = 'fenyvo_desktop_contacts_width';
  double _contactsWidth = 370;

  Future<void> _restoreContactsWidth() async {
    final preferences = await SharedPreferences.getInstance();
    final saved = preferences.getDouble(_contactsWidthKey);
    if (mounted && saved != null && saved.isFinite) {
      setState(() => _contactsWidth = saved.clamp(260.0, 550.0));
    }
  }

  Future<void> _saveContactsWidth() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setDouble(_contactsWidthKey, _contactsWidth);
  }

  String _tr(String key, [Map<String, Object> values = const {}]) {
    var result = AppLanguageService.instance.text(key);
    for (final entry in values.entries) {
      result = result.replaceAll('{${entry.key}}', entry.value.toString());
    }
    return result;
  }

  // ========================================
  // КЭШ АВАТАРОК
  // ========================================

  final Map<String, MemoryImage> _avatarCache = {};

  final Map<String, String> _avatarBase64Cache = {};

  // ========================================
  // ПЕЧАТАЮЩИЕ ПОЛЬЗОВАТЕЛИ
  // ========================================

  final Set<String> _typingUsers = {};

  final Set<String> _trustedUsers = {};

  final Map<String, Timer> _typingTimers = {};

  StreamSubscription<String>? _notificationTapSubscription;

  StreamSubscription<String>? _firebaseNotificationTapSubscription;
  bool _incomingSharePickerOpen = false;

  void _handleIncomingShare() {
    if (!mounted ||
        _incomingSharePickerOpen ||
        !SocketService.instance.isAuthenticated ||
        SocketService.instance.currentAccountId == null)
      return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _incomingSharePickerOpen) return;
      unawaited(_chooseIncomingShareRecipient());
    });
  }

  Future<void> _chooseIncomingShareRecipient() async {
    if (_incomingSharePickerOpen ||
        !mounted ||
        !SocketService.instance.isAuthenticated)
      return;
    final error = IncomingShareService.instance.takeError();
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
    }
    final share = IncomingShareService.instance.takePending();
    if (share == null) return;
    _incomingSharePickerOpen = true;
    final accountId = SocketService.instance.currentAccountId;
    final owner = SocketService.instance.currentUser;
    try {
      final users =
          StorageService.getChatUsers(owner ?? '')
              .where(
                (user) =>
                    user.isNotEmpty &&
                    user != owner &&
                    !user.startsWith('group::'),
              )
              .toSet()
              .toList()
            ..sort();
      if (!mounted) return;
      final target = await showFenyvoPlatformCard<String>(
        context: context,
        isScrollControlled: true,
        builder: (sheetContext) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Отправить через FENYVO',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(
                  share.images.isNotEmpty
                      ? 'Изображений: ${share.images.length}. Выберите контакт.'
                      : 'Выберите контакт для отправки текста.',
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: users.isEmpty
                      ? const Padding(
                          padding: EdgeInsets.all(16),
                          child: Text(
                            'Нет доступных личных чатов. Сначала добавьте контакт.',
                          ),
                        )
                      : ListView.builder(
                          shrinkWrap: true,
                          itemCount: users.length,
                          itemBuilder: (_, index) => ListTile(
                            leading: const Icon(Icons.person_outline),
                            title: Text(users[index]),
                            onTap: () =>
                                Navigator.of(sheetContext).pop(users[index]),
                          ),
                        ),
                ),
                TextButton(
                  onPressed: () => Navigator.of(sheetContext).pop(),
                  child: const Text('Отмена'),
                ),
              ],
            ),
          ),
        ),
      );
      if (!mounted ||
          target == null ||
          !SocketService.instance.isAuthenticated ||
          SocketService.instance.currentAccountId != accountId ||
          SocketService.instance.currentUser != owner)
        return;
      // Return only for a canonical-looking Trust invitation. The actual
      // invitation validity is always checked by the Trust protocol itself.
      final isTrustLink =
          share.images.isEmpty &&
          RegExp(r'https://fenyvo\.com/t/[a-f0-9]{64}(?![a-f0-9])')
              .hasMatch(share.text);
      final returnToTrust = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => ChatScreen(
            targetUser: target,
            initialShare: share,
            returnToTrustAfterShare: isTrustLink,
          ),
        ),
      );
      if (returnToTrust == true &&
          mounted &&
          SocketService.instance.isAuthenticated &&
          SocketService.instance.currentAccountId == accountId &&
          SocketService.instance.currentUser == owner) {
        await Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const TemporaryContactScreen(),
          ),
        );
      }
    } finally {
      _incomingSharePickerOpen = false;
      if (mounted && IncomingShareService.instance.pending != null) {
        _handleIncomingShare();
      }
    }
  }

  void _handlePendingContactLink() {
    if (!mounted ||
        !SocketService.instance.isAuthenticated ||
        SocketService.instance.currentAccountId == null)
      return;
    final temporaryToken = ContactLinkService.instance
        .takePendingTemporaryToken();
    if (temporaryToken != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !SocketService.instance.isAuthenticated ||
            SocketService.instance.currentAccountId == null)
          return;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                TemporaryContactScreen(initialToken: temporaryToken),
          ),
        );
      });
      return;
    }
    final username = ContactLinkService.instance.takePendingUsername()?.trim();
    if (!mounted || username == null || username.isEmpty) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ContactLinkScreen(username: username),
        ),
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _presence = PresenceTracker()..addListener(_handlePresenceChanged);
    TemporaryChatHub.instance.attach();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _offerRecoverySetup();
    });
    unawaited(_restoreContactsWidth());

    ContactLinkService.instance.addListener(_handlePendingContactLink);
    IncomingShareService.instance.addListener(_handleIncomingShare);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _handleIncomingShare();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _handlePendingContactLink();
    });

    SocketService.instance.addMessageHandler(_handleMessage);

    SocketService.instance.getOfflineMessages();
    SocketService.instance.getCommunicationRequests();
    SocketService.instance.getGroups();

    _notificationTapSubscription = NotificationService
        .instance
        .notificationTapStream
        .listen(_handleNotificationPayload);

    _firebaseNotificationTapSubscription = FirebaseMessagingService
        .instance
        .notificationTapStream
        .listen(_handleNotificationPayload);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      SocketService.instance.requestPendingCall();
      unawaited(SystemCallService.instance.restorePending());
      unawaited(SystemCallService.instance.requestPermissions(context));
      final localPayload = NotificationService.instance.takeInitialPayload();

      final firebasePayload = FirebaseMessagingService.instance
          .takeInitialPayload();

      final payload = firebasePayload ?? localPayload;

      if (payload != null) {
        _handleNotificationPayload(payload);
      }
    });

    _loadChats(requestAvatars: true);

    _loadOnlineUsers();
  }

  @override
  void dispose() {
    ContactLinkService.instance.removeListener(_handlePendingContactLink);
    IncomingShareService.instance.removeListener(_handleIncomingShare);
    SocketService.instance.removeMessageHandler(_handleMessage);
    _presence
      ..removeListener(_handlePresenceChanged)
      ..dispose();

    _notificationTapSubscription?.cancel();
    _notificationTapSubscription = null;

    _firebaseNotificationTapSubscription?.cancel();
    _firebaseNotificationTapSubscription = null;

    for (final timer in _typingTimers.values) {
      timer.cancel();
    }

    _typingTimers.clear();
    _typingUsers.clear();

    _search.dispose();
    _avatarCache.clear();
    _avatarBase64Cache.clear();

    super.dispose();
  }

  // ========================================
  // ЗАГРУЗКА ЧАТОВ
  // ========================================

  void _loadChats({bool requestAvatars = false}) {
    final currentUser = SocketService.instance.currentUser;

    if (currentUser == null || currentUser.isEmpty) {
      if (!mounted) {
        return;
      }

      setState(() {
        _chats = [];
        _isLoading = false;
      });

      return;
    }

    final storedChats = StorageService.getChatUsers(currentUser);

    final combined = <String>{};

    combined.addAll(storedChats);

    combined.addAll(_onlineUsers);

    combined.remove(currentUser);

    final chats = combined.toList();

    if (!mounted) {
      return;
    }

    setState(() {
      final groupEntries = _groups
          .map((group) => "group::${group['id']?.toString() ?? ''}")
          .where((value) => value != 'group::')
          .toList();
      _chats = <String>[...groupEntries, ...chats];
      _isLoading = false;
    });

    if (requestAvatars) {
      _requestMissingAvatars(chats);
    }

    unawaited(_loadTrustStates(chats));
  }

  Future<void> _loadTrustStates(List<String> users) async {
    final trusted = <String>{};
    await Future.wait(
      users.map((user) async {
        if (await FenyvoTrustService.isTrusted(user)) trusted.add(user);
      }),
    );
    if (!mounted) return;
    setState(() {
      _trustedUsers
        ..clear()
        ..addAll(trusted);
    });
  }

  // ========================================
  // ОБНОВЛЕНИЕ СПИСКА
  // ========================================

  Future<void> _refreshChats() async {
    _loadChats(requestAvatars: true);

    _loadOnlineUsers();

    await Future<void>.delayed(const Duration(milliseconds: 350));
  }

  // ========================================
  // ЗАПРОС НЕДОСТАЮЩИХ АВАТАРОК
  // ========================================

  void _requestMissingAvatars(List<String> users) {
    for (final user in users) {
      final avatar = StorageService.getAvatar(user);

      if (avatar == null || avatar.isEmpty) {
        SocketService.instance.requestAvatar(user);
      }
    }
  }

  // ========================================
  // ОНЛАЙН-ПОЛЬЗОВАТЕЛИ
  // ========================================

  void _loadOnlineUsers() {
    SocketService.instance.getUsers();
  }

  void _handlePresenceChanged() {
    if (mounted) _loadChats();
  }

  // ========================================
  // ПЕЧАТАЕТ
  // ========================================

  void _setUserTyping(String user, bool isTyping) {
    if (user.isEmpty) {
      return;
    }

    _typingTimers[user]?.cancel();
    _typingTimers.remove(user);

    if (!mounted) {
      return;
    }

    if (isTyping) {
      setState(() {
        _typingUsers.add(user);
      });

      _typingTimers[user] = Timer(const Duration(seconds: 4), () {
        if (!mounted) {
          return;
        }

        setState(() {
          _typingUsers.remove(user);
        });

        _typingTimers.remove(user);
      });

      return;
    }

    if (_typingUsers.contains(user)) {
      setState(() {
        _typingUsers.remove(user);
      });
    }
  }

  // ========================================
  // ОБРАБОТКА СООБЩЕНИЙ СЕРВЕРА
  // ========================================

  Future<void> _showCommunicationRequest(
    String from, {
    String message = '',
  }) async {
    final user = from.trim();
    if (!mounted || user.isEmpty) return;

    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(_tr('chatListCommunicationRequestTitle')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_tr('chatListCommunicationRequestBody', {'user': user})),
            if (message.trim().isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(dialogContext)
                      .colorScheme
                      .surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(message.trim()),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(_tr('groupCallDecline')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(_tr('groupCallAccept')),
          ),
        ],
      ),
    );

    if (!mounted) return;

    SocketService.instance.respondCommunicationRequest(
      user,
      accepted: accepted == true,
    );
  }

  Future<void> _showIncomingE2eeInvite(String from) async {
    if (!mounted || SocketService.instance.activeChatUser != null) return;
    final t = AppLanguageService.instance.text;
    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(t('e2eeInviteTitle')),
        content: Text(t('e2eeInviteText').replaceAll('{user}', from)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('e2eeDecline')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.lock_rounded),
            label: Text(t('e2eeAccept')),
          ),
        ],
      ),
    );
    if (!mounted) return;
    final sent = await SocketService.instance.respondToE2eeInvite(
      from,
      accepted == true,
    );
    if (!mounted || sent) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(t('e2eeEnableError'))));
  }

  void _handleMessage(Map<String, dynamic> msg) {
    final type = msg['type']?.toString() ?? '';

    final rawData = msg['data'];

    final data = rawData is Map
        ? Map<String, dynamic>.from(rawData)
        : <String, dynamic>{};

    // PRESENCE_STEP13: discard stale online state after connection loss.
    if (type == 'disconnected') {
      _presence.clearImmediately();
      return;
    }

    // Refresh the visible online list after authentication.
    if (type == 'login_success') {
      _presence.clearImmediately();
      if (mounted) {
        _loadOnlineUsers();
      }
      return;
    }
    if (type == 'e2ee_invite') {
      final from = data['from']?.toString().trim() ?? '';
      if (from.isNotEmpty && SocketService.instance.activeChatUser == null) {
        unawaited(_showIncomingE2eeInvite(from));
      }
      return;
    }

    if (type == 'communication_request') {
      final from = data['from']?.toString().trim() ?? '';
      if (from.isNotEmpty) {
        unawaited(
          _showCommunicationRequest(
            from,
            message: data['message']?.toString() ?? '',
          ),
        );
      }
      return;
    }

    if (type == 'communication_requests') {
      final rawRequests = data['requests'];
      if (rawRequests is List) {
        for (final rawRequest in rawRequests) {
          if (rawRequest is! Map) continue;
          final request = Map<String, dynamic>.from(rawRequest);
          final from = request['from']?.toString().trim() ?? '';
          if (from.isNotEmpty) {
            unawaited(
              _showCommunicationRequest(
                from,
                message: request['message']?.toString() ?? '',
              ),
            );
          }
        }
      }
      return;
    }
    // SPARTAN_STAGE24_GROUPS
    if (type == 'groups') {
      final rawGroups = data['groups'];
      if (rawGroups is! List) {
        return;
      }

      _groups = rawGroups
          .whereType<Map>()
          .map((group) => Map<String, dynamic>.from(group))
          .where((group) => (group['id']?.toString() ?? '').isNotEmpty)
          .toList();

      _loadChats();
      return;
    }

    if (type == 'group_created') {
      final rawGroup = data['group'];
      if (rawGroup is! Map) {
        return;
      }

      final group = Map<String, dynamic>.from(rawGroup);
      final groupId = group['id']?.toString() ?? '';
      if (groupId.isEmpty) {
        return;
      }

      _groups.removeWhere((item) => item['id']?.toString() == groupId);
      _groups.insert(0, group);

      _loadChats();
      return;
    }
    // SPARTAN_STAGE24_1_ADD_MEMBERS
    if (type == 'group_updated') {
      final rawGroup = data['group'];
      if (rawGroup is! Map) {
        return;
      }

      final group = Map<String, dynamic>.from(rawGroup);
      final groupId = group['id']?.toString() ?? '';
      if (groupId.isEmpty) {
        return;
      }

      _groups.removeWhere((item) => item['id']?.toString() == groupId);
      _groups.insert(0, group);

      _loadChats();
      return;
    }
    if (type == 'users') {
      final rawUsers = data['users'];

      if (rawUsers is! List) {
        return;
      }

      final currentUser = SocketService.instance.currentUser ?? '';

      final users = rawUsers
          .map((user) => user.toString())
          .where((user) => user.isNotEmpty && user != currentUser)
          .toList();

      // Legacy servers used `users` for connected WebSocket sessions rather
      // than foreground presence. Trust a full snapshot only when the server
      // explicitly advertises the current presence contract. Point
      // `user_status` events below remain compatible with both protocols.
      if (data['presence_authoritative'] == true) {
        _presence.replaceOnline(users);
      }

      _loadChats();

      _requestMissingAvatars(users);

      return;
    }

    if (type == 'user_status') {
      final username = data['username']?.toString().trim() ?? '';
      if (username.isNotEmpty) {
        _presence.updateUser(username, online: data['online'] == true);
      }
      return;
    }

    if (type == 'avatar_data') {
      final username = data['username']?.toString() ?? '';

      if (username.isNotEmpty) {
        _avatarCache.remove(username);

        _avatarBase64Cache.remove(username);
      }

      if (mounted) {
        setState(() {});
      }

      return;
    }

    if (type == 'avatar_updated') {
      final username = data['username']?.toString() ?? '';

      if (username.isNotEmpty) {
        _avatarCache.remove(username);

        _avatarBase64Cache.remove(username);
      }

      return;
    }

    // ========================================
    // ПЕЧАТАЕТ В СПИСКЕ ЧАТОВ
    // ========================================

    if (type == 'typing') {
      final currentUser = SocketService.instance.currentUser ?? '';

      final from = data['from']?.toString().trim() ?? '';

      final to = data['to']?.toString().trim() ?? '';

      final isTyping = data['isTyping'] == true;

      if (currentUser.isEmpty ||
          from.isEmpty ||
          from == currentUser ||
          to != currentUser) {
        return;
      }

      _setUserTyping(from, isTyping);

      return;
    }

    if (type == 'message_edited') {
      final currentUser = SocketService.instance.currentUser ?? '';

      final messageId = data['messageId']?.toString().trim() ?? '';

      final from = data['from']?.toString().trim() ?? '';

      final to = data['to']?.toString().trim() ?? '';

      final newText = data['newText']?.toString().trim() ?? '';

      final editedAt =
          data['editedAt']?.toString().trim() ??
          DateTime.now().toIso8601String();

      if (currentUser.isEmpty ||
          messageId.isEmpty ||
          newText.isEmpty ||
          (from != currentUser && to != currentUser)) {
        return;
      }

      final otherUser = from == currentUser ? to : from;

      if (otherUser.isEmpty) {
        return;
      }

      // Read and edit the latest persisted history inside the shared queue.
      unawaited(
        StorageService.mutateMessagesDurably(currentUser, otherUser, (
              messages,
            ) {
              var changed = false;

              for (final message in messages) {
                final id = message['id']?.toString().trim() ?? '';

                if (id == messageId) {
                  message['text'] = newText;
                  message['isEdited'] = true;
                  message['editedAt'] = editedAt;
                  changed = true;
                }

                final rawReply = message['replyTo'];

                if (rawReply is Map &&
                    rawReply['id']?.toString().trim() == messageId) {
                  final reply = Map<String, dynamic>.from(rawReply);
                  reply['text'] = newText;
                  message['replyTo'] = reply;
                  changed = true;
                }
              }

              return changed ? messages : null;
            })
            .then((changed) {
              if (changed && mounted) {
                _loadChats();
              }
            })
            .catchError((Object error, StackTrace stack) {
              debugPrint('Message edit persistence failed: $error');
            }),
      );
      return;
    }

    if (type == 'message_deleted') {
      final currentUser = SocketService.instance.currentUser ?? '';

      final messageId = data['messageId']?.toString().trim() ?? '';

      final from = data['from']?.toString().trim() ?? '';

      final to = data['to']?.toString().trim() ?? '';

      if (currentUser.isEmpty ||
          messageId.isEmpty ||
          (from != currentUser && to != currentUser)) {
        return;
      }

      final otherUser = from == currentUser ? to : from;

      if (otherUser.isEmpty) {
        return;
      }

      // Save the deletion marker before modifying the persisted history.
      // A false result can also mean that the history was already clean.
      unawaited(
        StorageService.deleteForEveryoneDurably(
              currentUser: currentUser,
              peer: otherUser,
              messageId: messageId,
              from: from,
              to: to,
            )
            .then((changed) {
              // Refresh even if the message did not exist locally: a marker
              // may still have been committed to prevent future replay.
              final remaining = StorageService.getMessages(
                currentUser,
                otherUser,
              );

              if (remaining.isEmpty) {
                StorageService.clearUnreadCount(currentUser, otherUser);
              }

              if (mounted) {
                _loadChats();
              }
            })
            .catchError((Object error, StackTrace stack) {
              debugPrint('Guarded message delete persistence failed: $error');
            }),
      );
      return;
    }
    if (type == 'message') {
      final currentUser = SocketService.instance.currentUser?.trim() ?? '';
      final from = data['from']?.toString().trim() ?? '';
      final to = data['to']?.toString().trim() ?? currentUser;
      final text = data['text']?.toString() ?? '';
      final time = data['time']?.toString() ?? DateTime.now().toIso8601String();
      final id = data['id']?.toString().trim() ?? '';

      // Accept real media without a caption, but reject empty events.
      // ID-less media remains unsupported by the durable append path.
      if (currentUser.isEmpty ||
          from.isEmpty ||
          from == currentUser ||
          to != currentUser ||
          !hasMessageContent(data) ||
          (id.isEmpty && text.trim().isEmpty)) {
        return;
      }

      _setUserTyping(from, false);

      final incoming = <String, dynamic>{
        'id': id,
        'from': from,
        'to': to,
        'text': text,
        'messageType': data['messageType']?.toString().trim() ?? 'text',
        if (data['voiceData'] is String)
          'voiceData': data['voiceData'].toString(),
        if (data['voiceDurationMs'] != null)
          'voiceDurationMs': data['voiceDurationMs'],
        if (data['voiceMimeType'] != null)
          'voiceMimeType': data['voiceMimeType'].toString(),
        if (data['mediaId'] != null &&
            data['mediaId'].toString().trim().isNotEmpty)
          'mediaId': data['mediaId'].toString(),
        if (data['mediaData'] is String)
          'mediaData': data['mediaData'].toString(),
        if (data['e2eeMedia'] is Map)
          'e2eeMedia': Map<String, dynamic>.from(data['e2eeMedia'] as Map),
        if (data['fileName'] != null) 'fileName': data['fileName'].toString(),
        if (data['fileSize'] != null) 'fileSize': data['fileSize'],
        if (data['mimeType'] != null) 'mimeType': data['mimeType'].toString(),
        'time': time,
        'status': 'delivered',
        if (data['e2ee'] == true) 'e2ee': true,
        if (data['e2eeError'] == true) 'e2eeError': true,
        if (data['replyTo'] is Map)
          'replyTo': Map<String, dynamic>.from(data['replyTo'] as Map),
        if (data['forwardedFrom'] != null)
          'forwardedFrom': data['forwardedFrom'].toString(),
        if (data['forwardComment'] != null)
          'forwardComment': data['forwardComment'].toString(),
        if (data['isEdited'] == true) 'isEdited': true,
        if (data['editedAt'] != null) 'editedAt': data['editedAt'].toString(),
      };

      // Check the active owner's block state before a durable append.
      // This is an ingress guard, not a replacement for a storage-level
      // atomic replay/block policy.
      unawaited(() async {
        try {
          final blocked = await FenyvoTrustService.isBlocked(
            from,
            owner: currentUser,
          );

          // The account could change while SharedPreferences is loading.
          if (blocked ||
              SocketService.instance.currentUser?.trim() != currentUser) {
            return;
          }

          final appended = await StorageService.appendMessageDurably(
            currentUser,
            from,
            incoming,
            allowAppend: () async {
              if (SocketService.instance.currentUser?.trim() != currentUser) {
                return false;
              }

              final blockedAtWrite = await FenyvoTrustService.isBlocked(
                from,
                owner: currentUser,
              );

              return !blockedAtWrite &&
                  SocketService.instance.currentUser?.trim() == currentUser;
            },
          );

          final stillSameAccount =
              SocketService.instance.currentUser?.trim() == currentUser;

          if (!stillSameAccount) return;

          // Blocking may happen while the durable append is queued.
          // Prevent a stale unread increment and screen refresh.
          final blockedAfterAppend = await FenyvoTrustService.isBlocked(
            from,
            owner: currentUser,
          );

          if (SocketService.instance.currentUser?.trim() != currentUser) {
            return;
          }

          final hiddenForOwner =
              id.isNotEmpty &&
              StorageService.isMessageHiddenForMe(
                currentUser: currentUser,
                peer: from,
                messageId: id,
              );

          // ACK only after successful durable persistence.
          // Duplicates require an already stored verified record.
          if (!blockedAfterAppend &&
              !hiddenForOwner &&
              id.isNotEmpty &&
              incoming['e2ee'] == true &&
              SocketService.instance.currentUser?.trim() == currentUser) {
            final persistedForAck =
                StorageService.getMessagesVisibleForOwner(
                  currentUser,
                  from,
                ).any(
                  (stored) =>
                      stored['id']?.toString().trim() == id &&
                      stored['from']?.toString().trim() == from &&
                      stored['to']?.toString().trim() == currentUser &&
                      stored['e2ee'] == true,
                );
            if (persistedForAck) {
              SocketService.instance.sendMessageDelivered(
                messageId: id,
                from: from,
                to: currentUser,
              );
            }
          }

          if (appended && !blockedAfterAppend && !hiddenForOwner) {
            StorageService.incrementUnreadCount(currentUser, from);
          }

          if (mounted && !blockedAfterAppend) {
            _loadChats();
          }
        } catch (error, stack) {
          debugPrint('Guarded incoming message persistence failed: $error');
          debugPrint('$stack');
        }
      }());
      return;
    }

    if (type == 'message_sent') {
      final currentUser = SocketService.instance.currentUser?.trim() ?? '';
      final to = data['to']?.toString().trim() ?? '';
      final text = data['text']?.toString() ?? '';
      final time = data['time']?.toString() ?? DateTime.now().toIso8601String();
      final id = data['id']?.toString().trim() ?? '';

      // Media-only messages need a real ID for durable storage.
      if (currentUser.isEmpty ||
          to.isEmpty ||
          !hasMessageContent(data) ||
          (id.isEmpty && text.trim().isEmpty)) {
        return;
      }

      final outgoing = <String, dynamic>{
        'id': id,
        'from': currentUser,
        'to': to,
        'text': text,
        'messageType': data['messageType']?.toString().trim() ?? 'text',
        if (data['voiceData'] is String)
          'voiceData': data['voiceData'].toString(),
        if (data['voiceDurationMs'] != null)
          'voiceDurationMs': data['voiceDurationMs'],
        if (data['voiceMimeType'] != null)
          'voiceMimeType': data['voiceMimeType'].toString(),
        if (data['mediaId'] != null &&
            data['mediaId'].toString().trim().isNotEmpty)
          'mediaId': data['mediaId'].toString(),
        if (data['mediaData'] is String)
          'mediaData': data['mediaData'].toString(),
        if (data['e2eeMedia'] is Map)
          'e2eeMedia': Map<String, dynamic>.from(data['e2eeMedia'] as Map),
        if (data['fileName'] != null) 'fileName': data['fileName'].toString(),
        if (data['fileSize'] != null) 'fileSize': data['fileSize'],
        if (data['mimeType'] != null) 'mimeType': data['mimeType'].toString(),
        'time': time,
        'status': 'sent',
        if (data['e2ee'] == true) 'e2ee': true,
        if (data['e2eeError'] == true) 'e2eeError': true,
        if (data['replyTo'] is Map)
          'replyTo': Map<String, dynamic>.from(data['replyTo'] as Map),
        if (data['forwardedFrom'] != null)
          'forwardedFrom': data['forwardedFrom'].toString(),
        if (data['forwardComment'] != null)
          'forwardComment': data['forwardComment'].toString(),
        if (data['isEdited'] == true) 'isEdited': true,
        if (data['editedAt'] != null) 'editedAt': data['editedAt'].toString(),
      };

      // Persist against the latest Hive state, never a stale list.
      unawaited(
        StorageService.appendMessageDurably(currentUser, to, outgoing)
            .then((appended) {
              if (mounted) {
                _loadChats();
              }
            })
            .catchError((Object error, StackTrace stack) {
              debugPrint('Guarded sent message persistence failed: $error');
            }),
      );

      return;
    }
  }

  // ========================================
  // НАЖАТИЕ НА УВЕДОМЛЕНИЕ
  // ========================================

  Future<void> _resolveBackgroundNotificationTap(String payload) async {
    if (!const bool.fromEnvironment(
      'FENYVO_BACKGROUND_PUSH_BINDING_TEST',
      defaultValue: false,
    )) {
      return;
    }

    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        mounted &&
        socket.isAuthenticated &&
        account != null &&
        owner != null &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        !CallService.instance.hasCall;

    if (!current()) return;

    final route = await BackgroundPushTapRoute.resolve(
      payload,
      activeAccountId: account,
      isCurrent: current,
    );

    if (route == null || !current()) return;

    _handleNotificationPayload(route);
  }

  void _handleNotificationPayload(String payload) {
    if (BackgroundPushTapRoute.isLocalRoute(payload)) {
      unawaited(_resolveBackgroundNotificationTap(payload));
      return;
    }
    // ENIGMA_NOTIFICATION_ROUTE_STEP538: no sender identity in payload.
    final enigmaPayload = payload.trim();
    if (const {
      'enigma',
      'enigma:invite',
      'enigma:approval',
      'enigma:ready',
      'enigma:message',
    }.contains(enigmaPayload)) {
      final socket = SocketService.instance;
      if (!mounted ||
          !socket.isAuthenticated ||
          socket.currentAccountId == null ||
          socket.currentUser == null) {
        return;
      }
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) =>
              TemporaryContactScreen(notificationKind: enigmaPayload),
        ),
      );
      return;
    }

    if (CallService.instance.hasCall) return;
    if (!mounted) {
      return;
    }

    final value = payload.trim();

    if (value.isEmpty) {
      return;
    }

    String? user;

    if (value.startsWith('group:')) {
      final id = value.substring('group:'.length);
      for (final group in _groups) {
        if (group['id']?.toString() == id) {
          _openGroup(group);
          return;
        }
      }
      return;
    }

    if (value.startsWith('message:')) {
      user = value.substring('message:'.length).trim();
    } else if (value.startsWith('reaction:')) {
      user = value.substring('reaction:'.length).trim();
    }

    if (user == null || user.isEmpty) {
      return;
    }

    final currentUser = SocketService.instance.currentUser ?? '';

    if (currentUser.isEmpty || user == currentUser) {
      return;
    }

    print('🔔 Открываем чат из уведомления: $user');

    // При входе именно через шторку очищаем
    // уведомления приложения. Это также убирает
    // системное FCM-уведомление, которое нельзя
    // удалить по локальному ID собеседника.
    unawaited(NotificationService.instance.cancelAll());

    _openChat(user);
  }

  // ========================================
  // ОТКРЫТИЕ ЧАТА
  // ========================================

  void _openChat(String user) {
    final currentUser = SocketService.instance.currentUser ?? '';

    if (currentUser.isEmpty) {
      return;
    }

    StorageService.clearUnreadCount(currentUser, user);

    final isDesktopLayout = MediaQuery.sizeOf(context).width >= 900;

    if (isDesktopLayout) {
      if (!mounted) {
        return;
      }

      setState(() {
        _selectedDesktopUser = user;
        _selectedDesktopGroup = null;
        _desktopSaved = false;
        _section = 0;
      });

      return;
    }

    if (mounted) {
      setState(() {});
    }

    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ChatScreen(targetUser: user)),
    ).then((_) {
      if (!mounted) {
        return;
      }

      _loadChats();
      _loadOnlineUsers();
    });
  }

  // ========================================
  // УДАЛЕНИЕ ЧАТА
  // ========================================

  Future<void> _deleteChat(String user) async {
    final currentUser = SocketService.instance.currentUser ?? '';

    if (currentUser.isEmpty) {
      return;
    }

    await StorageService.removeChat(currentUser, user);

    if (!mounted) {
      return;
    }

    if (_selectedDesktopUser == user) {
      setState(() {
        _selectedDesktopUser = null;
      });
    }

    _loadChats();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(_tr('chatDeleted', {'user': user})),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 1),
      ),
    );
  }

  // ========================================
  // ПОСЛЕДНЕЕ СООБЩЕНИЕ
  // ========================================

  String _getLastMessage(String user) {
    final currentUser = SocketService.instance.currentUser ?? '';

    if (currentUser.isEmpty) {
      return '';
    }

    final messages = StorageService.getMessagesVisibleForOwner(
      currentUser,
      user,
    );

    if (messages.isEmpty) {
      return '';
    }

    return messages.last['text']?.toString() ?? '';
  }

  // ========================================
  // ВРЕМЯ
  // ========================================

  String _getLastMessageTime(String user) {
    final currentUser = SocketService.instance.currentUser ?? '';

    if (currentUser.isEmpty) {
      return '';
    }

    final messages = StorageService.getMessagesVisibleForOwner(
      currentUser,
      user,
    );

    if (messages.isEmpty) {
      return '';
    }

    final timeString = messages.last['time']?.toString();

    if (timeString == null || timeString.isEmpty) {
      return '';
    }

    try {
      final time = DateTime.parse(timeString).toLocal();

      return '${time.hour.toString().padLeft(2, '0')}:'
          '${time.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return '';
    }
  }

  // ========================================
  // СЧЁТЧИК
  // ========================================

  int _getUnreadCount(String user) {
    final currentUser = SocketService.instance.currentUser ?? '';

    if (currentUser.isEmpty) {
      return 0;
    }

    return StorageService.getUnreadCount(currentUser, user);
  }

  // ========================================
  // ОНЛАЙН
  // ========================================

  bool _isUserOnline(String user) {
    return _presence.isOnline(user);
  }

  // ========================================
  // АВАТАРКА С КЭШЕМ
  // ========================================

  Widget _buildAvatar(String username, {double radius = 30}) {
    final avatar = StorageService.getAvatar(username);

    if (avatar != null && avatar.isNotEmpty) {
      try {
        final cachedBase64 = _avatarBase64Cache[username];

        MemoryImage? image = _avatarCache[username];

        if (image == null || cachedBase64 != avatar) {
          final bytes = base64Decode(avatar);

          image = MemoryImage(bytes);

          _avatarCache[username] = image;

          _avatarBase64Cache[username] = avatar;
        }

        return CircleAvatar(
          key: ValueKey('avatar_$username'),
          radius: radius,
          backgroundColor: FenyvoPalette.canvas,
          backgroundImage: ResizeImage(
            image,
            width: 128,
            allowUpscaling: false,
          ),
        );
      } catch (error) {
        print('❌ Ошибка аватарки $username: $error');
      }
    }

    return CircleAvatar(
      key: ValueKey('avatar_fallback_$username'),
      radius: radius,
      backgroundColor: FenyvoPalette.blue,
      child: Text(
        username.isNotEmpty ? username[0].toUpperCase() : '?',
        style: TextStyle(
          color: FenyvoPalette.ink,
          fontSize: radius * 0.72,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  // ========================================
  // УВЕЛИЧЕННАЯ АВАТАРКА
  // ========================================

  Future<void> _showAvatarPreview(String username) async {
    if (!mounted) return;

    final avatar = StorageService.getAvatar(username);
    if (avatar == null || avatar.isEmpty) return;

    try {
      final bytes = base64Decode(avatar);
      if (bytes.isEmpty) return;

      await showFenyvoProfileAvatar(context, MemoryImage(bytes));
    } catch (_) {}
  }

  // ========================================
  // СТРОКА ЧАТА
  // ========================================

  // ========================================
  // GROUPS — STAGE 24
  // SPARTAN_STAGE24_GROUPS
  // ========================================

  Future<void> _openCreateGroup() async {
    final result = await Navigator.push<Map<String, dynamic>>(
      context,
      MaterialPageRoute(builder: (_) => const GroupCreateScreen()),
    );

    if (!mounted) {
      return;
    }

    if (result != null) {
      final groupId = result['id']?.toString() ?? '';
      if (groupId.isNotEmpty) {
        _groups.removeWhere((item) => item['id']?.toString() == groupId);
        _groups.insert(0, result);
      }
    }

    SocketService.instance.getGroups();
    _loadChats();
  }

  void _openGroup(Map<String, dynamic> group) {
    if (MediaQuery.sizeOf(context).width >= 900) {
      setState(() {
        _selectedDesktopGroup = group;
        _selectedDesktopUser = null;
        _desktopSaved = false;
        _section = 0;
      });
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => GroupChatScreen(group: group)),
    );
  }

  Future<void> _showGroupMuteOptions(String groupId) async {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        mounted &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation &&
        _groups.any((group) => group['id']?.toString() == groupId);

    if (account == null || account.isEmpty || groupId.isEmpty || !current()) {
      return;
    }

    final changed = await FenyvoChatMuteMenu.manage(
      context: context,
      accountId: account,
      scope: ChatMuteScope.groupChat,
      chatId: groupId,
      isCurrent: current,
    );

    if (changed && current()) {
      setState(() {});
    }
  }

  Widget _buildGroupTile(Map<String, dynamic> group) {
    final id = group['id']?.toString() ?? '';
    final name = group['name']?.toString() ?? _tr('group');
    final preview = group['lastMessage']?.toString() ?? '';
    final members = group['members'];
    return _conversationTile(
      title: name,
      subtitle: preview.isEmpty
          ? _tr('memberCount', {'count': members is List ? members.length : 0})
          : preview,
      avatar: const CircleAvatar(
        radius: 24,
        backgroundColor: FenyvoPalette.blue,
        child: Icon(Icons.groups_rounded, color: FenyvoPalette.gold),
      ),
      selected: _selectedDesktopGroup?['id'] == id,
      onTap: () => _openGroup(group),
      onLongPress: () => _showGroupMuteOptions(id),
      muteIndicator: _chatMuteIndicator(ChatMuteScope.groupChat, id),
    );
  }

  Widget _chatMuteIndicator(ChatMuteScope scope, String chatId) {
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final owner = socket.currentUser;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        mounted &&
        socket.isAuthenticated &&
        socket.currentAccountId == account &&
        socket.currentUser == owner &&
        socket.deviceTransferSessionGeneration == generation;

    if (account == null || account.isEmpty || chatId.isEmpty || !current()) {
      return const SizedBox.shrink();
    }

    return FenyvoMuteIndicator(
      key: ValueKey((account, generation, scope, chatId)),
      accountId: account,
      scope: scope,
      chatId: chatId,
      isCurrent: current,
    );
  }

  Widget _conversationTile({
    required String title,
    required String subtitle,
    required Widget avatar,
    required VoidCallback onTap,
    String time = '',
    int unread = 0,
    bool selected = false,
    bool pinned = false,
    VoidCallback? onLongPress,
    Widget? muteIndicator,
  }) {
    const cardRadius = BorderRadius.all(Radius.circular(17));
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Material(
        color: Colors.transparent,
        borderRadius: cardRadius,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          onSecondaryTap: onLongPress,
          borderRadius: cardRadius,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            padding: const EdgeInsets.fromLTRB(12, 11, 11, 11),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: selected
                    ? const [FenyvoPalette.surfaceRaised, FenyvoPalette.blue]
                    : const [
                        FenyvoPalette.surfaceSoft,
                        FenyvoPalette.canvasDeep,
                      ],
              ),
              borderRadius: cardRadius,
              border: Border.all(
                color: selected
                    ? FenyvoPalette.gold.withValues(alpha: .90)
                    : unread > 0
                    ? FenyvoPalette.gold.withValues(alpha: .45)
                    : FenyvoPalette.line,
                width: selected ? 1.35 : .8,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x24000000),
                  blurRadius: 12,
                  offset: Offset(0, 5),
                ),
              ],
            ),
            child: Row(
              children: [
                avatar,
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: FenyvoPalette.ink,
                              ),
                            ),
                          ),
                          if (muteIndicator != null) muteIndicator,
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          color: FenyvoPalette.secondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (time.isNotEmpty)
                      Text(
                        time,
                        style: const TextStyle(
                          fontSize: 11,
                          color: FenyvoPalette.secondary,
                        ),
                      ),
                    const SizedBox(height: 7),
                    if (unread > 0)
                      Container(
                        constraints: const BoxConstraints(minWidth: 23),
                        height: 23,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: FenyvoPalette.gold,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          unread > 99 ? '99+' : '$unread',
                          style: const TextStyle(
                            color: FenyvoPalette.onGold,
                            fontSize: 11,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      )
                    else if (pinned)
                      const Icon(
                        Icons.push_pin_outlined,
                        size: 15,
                        color: FenyvoPalette.gold,
                      )
                    else
                      const Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                        color: FenyvoPalette.muted,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<T?> _desktopCard<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    bool tall = false,
  }) {
    if (Theme.of(context).platform == TargetPlatform.windows) {
      return FenyvoCenteredDialog.open<T>(
        context: context,
        builder: builder,
        maxWidth: tall ? 600 : 460,
        scrollable: !tall,
      );
    }

    return showModalBottomSheet<T>(
      context: context,
      builder: builder,
      showDragHandle: true,
      isScrollControlled: tall,
    );
  }

  Future<void> _showChatOptions(String user) async {
    final owner = SocketService.instance.currentUser ?? '';
    final socket = SocketService.instance;
    final account = socket.currentAccountId;
    final generation = socket.deviceTransferSessionGeneration;

    bool current() =>
        mounted &&
        socket.isAuthenticated &&
        socket.currentUser == owner &&
        socket.currentAccountId == account &&
        socket.deviceTransferSessionGeneration == generation;

    if (account == null || account.isEmpty || !current()) return;

    bool? muted;
    try {
      muted = await ChatMuteStore().isMuted(
        accountId: account,
        scope: ChatMuteScope.privateChat,
        chatId: user,
        now: DateTime.now(),
      );
    } catch (_) {
      // Preserve existing menu actions if preferences are unavailable.
    }

    if (!current()) return;

    final pinned = StorageService.getPinnedChats(owner).contains(user);
    final action = await _desktopCard<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.push_pin_outlined),
              title: Text(pinned ? _tr('unpinChat') : _tr('pinChat')),
              onTap: () => Navigator.pop(context, 'pin'),
            ),

            if (muted != null)
              ListTile(
                leading: Icon(
                  muted == true
                      ? Icons.notifications_active_outlined
                      : Icons.notifications_off_outlined,
                  color: const Color(0xFFD8B36C),
                ),
                title: Text(FenyvoChatMuteMenu.muteLabel(muted == true)),
                onTap: () => Navigator.pop(context, 'mute'),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: Text(_tr('deleteLocalHistory')),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'mute') {
      if (!current()) return;

      final changed = await FenyvoChatMuteMenu.manage(
        context: context,
        accountId: account,
        scope: ChatMuteScope.privateChat,
        chatId: user,
        isCurrent: current,
      );

      if (changed && current()) {
        setState(() {});
      }
      return;
    }

    if (action == 'pin') {
      StorageService.togglePinChat(owner, user);
      setState(() {});
    }
    if (action == 'delete') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(_tr('deleteChatQuestion', {'user': user})),
          content: Text(_tr('localHistoryWarning')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_tr('cancel')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_tr('delete')),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted) await _deleteChat(user);
    }
  }

  Widget _buildChatTile(String user) {
    if (user.startsWith('group::')) {
      for (final group in _groups) {
        if ('group::${group['id']}' == user) return _buildGroupTile(group);
      }
      return const SizedBox.shrink();
    }
    final pinned = StorageService.getPinnedChats(
      SocketService.instance.currentUser ?? '',
    ).contains(user);
    return _conversationTile(
      title: user,
      subtitle: _typingUsers.contains(user)
          ? _tr('typing')
          : _getLastMessage(user),
      time: _getLastMessageTime(user),
      unread: _getUnreadCount(user),
      pinned: pinned,
      selected:
          _selectedDesktopUser == user &&
          !_desktopSaved &&
          _selectedDesktopGroup == null,
      avatar: GestureDetector(
        onTap: () {
          final avatar = StorageService.getAvatar(user);
          if (avatar == null || avatar.isEmpty) {
            _openChat(user);
          } else {
            _showAvatarPreview(user);
          }
        },
        onLongPress: () => _showAvatarPreview(user),
        child: Container(
          padding: const EdgeInsets.all(2.5),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: _trustedUsers.contains(user)
                  ? FenyvoPalette.gold
                  : _isUserOnline(user)
                  ? FenyvoPalette.online
                  : FenyvoPalette.line,
              width: _trustedUsers.contains(user) || _isUserOnline(user)
                  ? 2
                  : 1,
            ),
            boxShadow: _trustedUsers.contains(user) || _isUserOnline(user)
                ? [
                    BoxShadow(
                      color:
                          (_trustedUsers.contains(user)
                                  ? FenyvoPalette.gold
                                  : FenyvoPalette.online)
                              .withValues(alpha: .22),
                      blurRadius: 10,
                    ),
                  ]
                : const [],
          ),
          child: Stack(
            children: [
              _buildAvatar(user, radius: 23),
              if (_isUserOnline(user))
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: FenyvoPalette.online,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: FenyvoPalette.surfaceSoft,
                        width: 2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      onTap: () => _openChat(user),
      onLongPress: () => unawaited(_showChatOptions(user)),
      muteIndicator: _chatMuteIndicator(ChatMuteScope.privateChat, user),
    );
  }

  List<String> get _visibleChats {
    final query = _search.text.trim().toLowerCase();
    final result = _chats.where((entry) {
      final isGroup = entry.startsWith('group::');
      if (_filter == 1 && isGroup || _filter == 2 && !isGroup) return false;
      var name = entry;
      if (isGroup) {
        for (final group in _groups) {
          if ('group::${group['id']}' == entry)
            name = group['name']?.toString() ?? '';
        }
      }
      return name.toLowerCase().contains(query);
    }).toList();
    final pinned = StorageService.getPinnedChats(
      SocketService.instance.currentUser ?? '',
    );
    final times = {for (final entry in result) entry: _lastActivity(entry)};
    result.sort((a, b) {
      final pa = pinned.indexOf(a), pb = pinned.indexOf(b);
      if (pa >= 0 || pb >= 0) {
        if (pa < 0) return 1;
        if (pb < 0) return -1;
        return pa.compareTo(pb);
      }
      final time = times[b]!.compareTo(times[a]!);
      return time == 0 ? a.toLowerCase().compareTo(b.toLowerCase()) : time;
    });
    return result;
  }

  DateTime _lastActivity(String user) {
    if (user.startsWith('group::')) {
      for (final group in _groups) {
        if ('group::${group['id']}' == user) {
          return DateTime.tryParse(
                group['lastMessageTime']?.toString() ?? '',
              ) ??
              DateTime(2000);
        }
      }
      return DateTime(2000);
    }
    final messages = StorageService.getMessagesVisibleForOwner(
      SocketService.instance.currentUser ?? '',
      user,
    );
    return messages.isEmpty
        ? DateTime(2000)
        : DateTime.tryParse(messages.last['time']?.toString() ?? '') ??
              DateTime(2000);
  }

  void _openSaved() {
    if (MediaQuery.sizeOf(context).width >= 900) {
      setState(() {
        _desktopSaved = true;
        _selectedDesktopGroup = null;
        _selectedDesktopUser = null;
        _section = 0;
      });
    } else {
      Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => SavedMessagesScreen(
            owner: SocketService.instance.currentUser ?? '',
          ),
        ),
      );
    }
  }

  Widget _savedTile() => _conversationTile(
    title: _tr('saved'),
    subtitle: _tr('savedSubtitle'),
    avatar: const CircleAvatar(
      radius: 24,
      backgroundColor: FenyvoPalette.blue,
      child: Icon(Icons.bookmark_outline_rounded, color: FenyvoPalette.gold),
    ),
    selected: _desktopSaved,
    onTap: _openSaved,
  );

  Future<void> _showPulseRequests() async {
    final service = PulseService.instance;
    service.markAllSeen();
    await _desktopCard<void>(
      context: context,
      tall: true,
      builder: (sheetContext) => AnimatedBuilder(
        animation: service,
        builder: (context, _) {
          final currentUser = SocketService.instance.currentUser ?? '';
          final pulses = service.pulses;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .72,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 12, 12),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.bolt_rounded,
                          color: FenyvoPalette.gold,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${_tr('pulseRequests')} · ${pulses.length}',
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: _tr('close'),
                          onPressed: () => Navigator.pop(sheetContext),
                          icon: const Icon(Icons.close_rounded),
                        ),
                      ],
                    ),
                  ),
                  if (pulses.isEmpty)
                    Padding(
                      padding: EdgeInsets.fromLTRB(24, 24, 24, 40),
                      child: Text(
                        _tr('pulseNoActiveRequests'),
                        style: TextStyle(color: FenyvoPalette.secondary),
                      ),
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
                        itemCount: pulses.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final pulse = pulses[index];
                          final peer = pulse.peerFor(currentUser);
                          final incoming =
                              pulse.to == currentUser &&
                              pulse.state == 'pending';
                          final matched = pulse.state == 'matched';
                          final accepted = pulse.state == 'accepted';
                          final minutes = service.remainingMinutes(pulse);
                          final status = matched
                              ? _tr('pulseStatusConnecting')
                              : incoming
                              ? _tr('pulseStatusIncoming', {'minutes': minutes})
                              : accepted
                              ? _tr('pulseStatusAccepted')
                              : _tr('pulseStatusOutgoing', {
                                  'minutes': minutes,
                                });
                          return Material(
                            color: FenyvoPalette.canvas,
                            borderRadius: BorderRadius.circular(16),
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Row(
                                children: [
                                  _buildAvatar(peer, radius: 24),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: InkWell(
                                      onTap: () {
                                        Navigator.pop(sheetContext);
                                        _openChat(peer);
                                      },
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            peer,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w700,
                                              fontSize: 16,
                                            ),
                                          ),
                                          const SizedBox(height: 3),
                                          Text(
                                            status,
                                            style: const TextStyle(
                                              color: FenyvoPalette.secondary,
                                              fontSize: 12,
                                            ),
                                          ),
                                          Text(
                                            pulse.video
                                                ? _tr('groupCallVideoCall')
                                                : _tr('groupCallAudioCall'),
                                            style: const TextStyle(
                                              color: FenyvoPalette.gold,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (incoming) ...[
                                    IconButton(
                                      tooltip: _tr('pulseNotNow'),
                                      onPressed: () =>
                                          service.declinePulse(pulse.id),
                                      icon: const Icon(Icons.close_rounded),
                                    ),
                                    IconButton.filled(
                                      tooltip: _tr('imReady'),
                                      onPressed: () =>
                                          service.acceptPulse(pulse.id),
                                      style: IconButton.styleFrom(
                                        backgroundColor: FenyvoPalette.gold,
                                        foregroundColor: FenyvoPalette.onGold,
                                      ),
                                      icon: const Icon(Icons.check_rounded),
                                    ),
                                  ] else if (!matched)
                                    IconButton(
                                      tooltip: _tr('pulseCancelAction'),
                                      onPressed: () =>
                                          service.cancelPulse(pulse.id),
                                      icon: const Icon(Icons.close_rounded),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _pulseDock() => AnimatedBuilder(
    animation: PulseService.instance,
    builder: (context, _) {
      final service = PulseService.instance;
      final pulse = service.current;
      final currentUser = SocketService.instance.currentUser ?? '';
      if (pulse == null || currentUser.isEmpty) {
        return const SizedBox.shrink();
      }

      final peer = pulse.peerFor(currentUser);
      final incoming = service.phase == FenyvoPulsePhase.incoming;
      final matched = service.phase == FenyvoPulsePhase.matched;
      final minutes = service.remainingMinutes(pulse);
      final stateText = matched
          ? _tr('pulseDockCountdown', {'seconds': service.countdownSeconds})
          : incoming
          ? _tr('pulseDockIncoming', {'minutes': minutes})
          : _tr('pulseDockWaiting', {'minutes': minutes});
      final mode = pulse.video ? _tr('videoCall') : _tr('audioCall');
      final requestCount = service.requestCount;
      final unreadCount = service.unreadCount;

      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
        child: Material(
          color: FenyvoPalette.blue,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            key: const ValueKey('pulse-dock'),
            onTap: _showPulseRequests,
            borderRadius: BorderRadius.circular(18),
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: FenyvoPalette.gold),
              ),
              child: Row(
                children: [
                  Badge(
                    isLabelVisible: requestCount > 0,
                    label: Text(requestCount > 9 ? '9+' : '$requestCount'),
                    backgroundColor: unreadCount > 0
                        ? FenyvoPalette.gold
                        : FenyvoPalette.secondary,
                    textColor: FenyvoPalette.onGold,
                    child: Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: FenyvoPalette.gold.withValues(alpha: .14),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.bolt_rounded,
                        color: FenyvoPalette.gold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'FENYVO PULSE',
                          style: TextStyle(
                            color: FenyvoPalette.gold,
                            fontWeight: FontWeight.w900,
                            letterSpacing: .7,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '$peer · $mode',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: FenyvoPalette.ink,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          unreadCount > 0
                              ? _tr('pulseDockUnread', {
                                  'state': stateText,
                                  'count': unreadCount,
                                })
                              : _tr('pulseDockRequests', {
                                  'state': stateText,
                                  'count': requestCount,
                                }),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: FenyvoPalette.secondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (incoming) ...[
                    IconButton(
                      tooltip: _tr('pulseNotNow'),
                      onPressed: service.decline,
                      icon: const Icon(
                        Icons.close_rounded,
                        color: FenyvoPalette.secondary,
                      ),
                    ),
                    IconButton.filled(
                      tooltip: _tr('imReady'),
                      onPressed: service.accept,
                      style: IconButton.styleFrom(
                        backgroundColor: FenyvoPalette.gold,
                        foregroundColor: FenyvoPalette.onGold,
                      ),
                      icon: const Icon(Icons.check_rounded),
                    ),
                  ] else if (!matched)
                    IconButton(
                      tooltip: _tr('cancelPulse'),
                      onPressed: service.cancel,
                      icon: const Icon(
                        Icons.close_rounded,
                        color: FenyvoPalette.secondary,
                      ),
                    ),
                  if (!incoming)
                    const Icon(
                      Icons.chevron_right_rounded,
                      color: FenyvoPalette.secondary,
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _buildChatListPane() {
    final visible = _visibleChats;
    final query = _search.text.trim().toLowerCase();
    final onlineCount = _onlineUsers.length;
    final savedSearchText = '${_tr('saved')} ${_tr('savedSearchTerms')}'
        .toLowerCase();
    final showSaved =
        _filter != 2 && (query.isEmpty || savedSearchText.contains(query));
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [FenyvoPalette.canvasDeep, FenyvoPalette.surface],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            if (widget.enigmaEnded && _showEnigmaEndNotice)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFF111F32),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: FenyvoPalette.gold, width: 1.4),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(13),
                            child: Image.asset(
                              'assets/images/fenyvo_enigma_hood.png',
                              height: 52,
                              width: 52,
                              fit: BoxFit.cover,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'ENIGMA',
                                  style: TextStyle(
                                    color: FenyvoPalette.gold,
                                    fontSize: 12,
                                    letterSpacing: 1.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  widget.enigmaPeerEnded
                                      ? 'Собеседник завершил анонимный чат'
                                      : 'Анонимный чат завершён',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 15,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: 'Скрыть уведомление',
                            onPressed: () =>
                                setState(() => _showEnigmaEndNotice = false),
                            icon: const Icon(
                              Icons.close_rounded,
                              color: FenyvoPalette.gold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      const Text(
                        'Сеанс закрыт для обоих участников. Старая ссылка больше не действует.',
                        style: TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                      const SizedBox(height: 10),
                      FilledButton.icon(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const TemporaryContactScreen(),
                          ),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: FenyvoPalette.gold,
                          foregroundColor: const Color(0xFF0D1929),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(13),
                          ),
                        ),
                        icon: const Icon(Icons.add_comment_rounded),
                        label: const Text('Новый анонимный чат'),
                      ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
              child: Row(
                children: [
                  const Expanded(child: FenyvoBrand()),
                  ValueListenableBuilder<FenyvoConnectionPhase>(
                    valueListenable: SocketService.instance.connectionPhase,
                    builder: (context, phase, _) {
                      final connected =
                          phase == FenyvoConnectionPhase.connected;
                      final connecting =
                          phase == FenyvoConnectionPhase.connecting ||
                          phase == FenyvoConnectionPhase.authenticating;
                      final color = connected
                          ? FenyvoPalette.online
                          : connecting
                          ? FenyvoPalette.gold
                          : Colors.redAccent;
                      final label = connected
                          ? _tr('connectedShort')
                          : connecting
                          ? _tr('connectingShort')
                          : _tr('offlineShort');
                      return Tooltip(
                        message: connected
                            ? _tr('onlinePeopleDetails', {
                                'people': onlineCount,
                              })
                            : connecting
                            ? _tr('serverReconnecting')
                            : _tr('serverUnavailable'),
                        child: Container(
                          margin: const EdgeInsets.only(right: 2),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: FenyvoPalette.surfaceSoft,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: color.withValues(alpha: .62),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: color,
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(
                                      color: color.withValues(alpha: .35),
                                      blurRadius: 6,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                label,
                                style: TextStyle(
                                  color: color,
                                  fontSize: 9,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: .45,
                                ),
                              ),
                              if (connected) ...[
                                const SizedBox(width: 5),
                                Text(
                                  '$onlineCount',
                                  style: const TextStyle(
                                    color: FenyvoPalette.secondary,
                                    fontSize: 9,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                  IconButton(
                    tooltip: _tr('refreshContacts'),
                    onPressed: _refreshChats,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                  if (MediaQuery.sizeOf(context).width < 900)
                    IconButton(
                      tooltip: _tr('system'),
                      onPressed: () => _selectSection(2),
                      icon: const Icon(Icons.tune_rounded),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                key: const ValueKey('contact-search'),
                controller: _search,
                onChanged: (_) => setState(() {}),
                onTap: _loadOnlineUsers,
                decoration: InputDecoration(
                  hintText: _tr('searchContactsChats'),
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: _tr('clearSearch'),
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _search.clear();
                            setState(() {});
                          },
                        ),
                  fillColor: FenyvoPalette.surfaceSoft,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 13),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: const BorderSide(color: FenyvoPalette.line),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: const BorderSide(color: FenyvoPalette.line),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: FenyvoPalette.canvasDeep.withValues(alpha: .58),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: FenyvoPalette.line),
                ),
                child: Row(
                  children: List.generate(
                    3,
                    (index) => Expanded(
                      child: InkWell(
                        key: ValueKey('chat-filter-$index'),
                        onTap: () => setState(() => _filter = index),
                        borderRadius: BorderRadius.circular(14),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            color: _filter == index
                                ? FenyvoPalette.gold.withValues(alpha: .16)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(14),
                            border: _filter == index
                                ? Border.all(color: FenyvoPalette.gold)
                                : null,
                          ),
                          child: Text(
                            [
                              _tr('overview'),
                              _tr('people'),
                              _tr('teams'),
                            ][index],
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: _filter == index
                                  ? FenyvoPalette.gold
                                  : FenyvoPalette.secondary,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              letterSpacing: .7,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            _pulseDock(),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : RefreshIndicator(
                      onRefresh: _refreshChats,
                      child: ListView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        children: [
                          for (final user in visible) _buildChatTile(user),
                          if (showSaved) _savedTile(),
                          if (visible.isEmpty)
                            Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                query.isEmpty
                                    ? (_filter == 2
                                          ? _tr('noGroups')
                                          : _tr('noChats'))
                                    : _tr('nothingFound'),
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: FenyvoPalette.secondary,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('logged_in', false);
    await SocketService.instance.disconnect();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const AuthScreen()),
      (_) => false,
    );
  }

  Widget _settings() => SettingsScreen(
    username: SocketService.instance.currentUser ?? '',
    onLogout: _logout,
  );

  void _dial(String user, bool video) {
    if (!SocketService.instance.isAuthenticated) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            AppLanguageService.instance.text('callsNeedConnection'),
          ),
        ),
      );
      return;
    }
    if (CallService.instance.hasCall) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLanguageService.instance.text('callsAlreadyActive')),
        ),
      );
      return;
    }
    unawaited(CallService.instance.startCall(peer: user, video: video));
  }

  Widget _callsPane() => Scaffold(
    appBar: AppBar(
      title: Text(AppLanguageService.instance.text('callsPageTitle')),
    ),
    body: ValueListenableBuilder<int>(
      valueListenable: CallHistoryService.changes,
      builder: (context, _, child) {
        final history = CallHistoryService.items(
          SocketService.instance.currentUser ?? '',
        );
        final contacts = _chats.where((e) => !e.startsWith('group::')).toList()
          ..sort();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              AppLanguageService.instance.text('callsRecentHeading'),
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            if (history.isEmpty)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Text(
                  AppLanguageService.instance.text('callHistoryEmpty'),
                  style: TextStyle(color: FenyvoPalette.secondary),
                ),
              ),
            for (final item in history)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: _buildAvatar(item['peer'].toString(), radius: 22),
                title: Text(item['peer'].toString()),
                subtitle: Text(
                  '${item['incoming'] == true ? AppLanguageService.instance.text('callsIncoming') : AppLanguageService.instance.text('callsOutgoing')} · '
                  '${CallHistoryService.status(item)}'
                  '\n${_formatCallDate(item['time']?.toString() ?? '')}',
                  style: item['outcome'] == 'missed'
                      ? const TextStyle(color: Colors.redAccent)
                      : null,
                ),
                trailing: IconButton(
                  tooltip: AppLanguageService.instance.text(
                    'callsRetryTooltip',
                  ),
                  icon: Icon(
                    item['video'] == true
                        ? Icons.videocam_outlined
                        : Icons.call_outlined,
                  ),
                  onPressed: () =>
                      _dial(item['peer'].toString(), item['video'] == true),
                ),
              ),
            const SizedBox(height: 24),
            Text(
              AppLanguageService.instance.text('callsContactHeading'),
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            for (final user in contacts)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: _buildAvatar(user, radius: 22),
                title: Text(user),
                subtitle: Text(
                  _isUserOnline(user)
                      ? AppLanguageService.instance.text('contactsStatusOnline')
                      : AppLanguageService.instance.text(
                          'contactsStatusOffline',
                        ),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip:
                          "${AppLanguageService.instance.text('callsAudioTooltip')}$user",
                      onPressed: () => _dial(user, false),
                      icon: const Icon(Icons.call_outlined),
                    ),
                    IconButton(
                      tooltip:
                          "${AppLanguageService.instance.text('callsVideoTooltip')}$user",
                      onPressed: () => _dial(user, true),
                      icon: const Icon(Icons.videocam_outlined),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    ),
  );

  String _formatCallDate(String raw) {
    final date = DateTime.tryParse(raw)?.toLocal();
    if (date == null) return '';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(date.day)}.${two(date.month)} · ${two(date.hour)}:${two(date.minute)}';
  }

  void _selectSection(int value) {
    if (_section == value) return;
    setState(() => _section = value);
    // A hidden desktop conversation must not auto-mark incoming messages read.
    if (value != 0) SocketService.instance.setActiveChatUser('');
    _loadChats();
    _loadOnlineUsers();
  }

  Widget _desktopConversation() {
    if (_desktopSaved)
      return SavedMessagesScreen(
        owner: SocketService.instance.currentUser ?? '',
      );
    if (_selectedDesktopGroup != null)
      return GroupChatScreen(
        key: ValueKey('desktop-group-${_selectedDesktopGroup!['id']}'),
        group: _selectedDesktopGroup!,
      );
    if (_selectedDesktopUser != null)
      return ChatScreen(
        key: ValueKey('desktop_chat_$_selectedDesktopUser'),
        targetUser: _selectedDesktopUser!,
      );
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const FenyvoBrand(),
          const SizedBox(height: 20),
          Text(_tr('selectChat'), style: const TextStyle(fontSize: 22)),
          const SizedBox(height: 8),
          Text(
            _tr('selectChatSubtitle'),
            style: const TextStyle(color: FenyvoPalette.secondary),
          ),
        ],
      ),
    );
  }

  Widget _pulseBadgeIcon(IconData icon, {Color? color}) => AnimatedBuilder(
    animation: PulseService.instance,
    builder: (context, _) {
      final unread = PulseService.instance.unreadCount;
      return Badge(
        isLabelVisible: unread > 0,
        label: Text(unread > 9 ? '9+' : '$unread'),
        backgroundColor: FenyvoPalette.gold,
        textColor: FenyvoPalette.onGold,
        child: Icon(icon, color: color),
      );
    },
  );

  Widget _railButton(
    int index,
    IconData icon,
    String label, {
    bool pulseBadge = false,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Tooltip(
      message: label,
      child: InkWell(
        key: ValueKey('nav-$index'),
        onTap: () => _selectSection(index),
        borderRadius: BorderRadius.circular(13),
        child: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: _section == index
                ? FenyvoPalette.gold.withValues(alpha: .18)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(13),
            border: _section == index
                ? Border.all(color: FenyvoPalette.gold.withValues(alpha: .65))
                : null,
          ),
          child: pulseBadge
              ? Center(
                  child: _pulseBadgeIcon(
                    icon,
                    color: _section == index
                        ? FenyvoPalette.gold
                        : FenyvoPalette.ink,
                  ),
                )
              : Icon(
                  icon,
                  color: _section == index
                      ? FenyvoPalette.gold
                      : FenyvoPalette.ink,
                ),
        ),
      ),
    ),
  );

  Future<void> _showCommandActions() async {
    // Share one set of actions between the mobile sheet and desktop dialog.
    Widget commandMenu(BuildContext context) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Text(
                'FENYVO COMMAND',
                style: TextStyle(
                  color: FenyvoPalette.gold,
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 1,
                ),
              ),
            ),
            ListTile(
              leading: const Icon(
                Icons.bolt_rounded,
                color: FenyvoPalette.gold,
              ),
              title: Text(_tr('pulseRequests')),
              subtitle: Text(_tr('pulseSubtitle')),
              onTap: () => Navigator.pop(context, 'pulse'),
            ),
            ListTile(
              leading: const Icon(Icons.groups_rounded),
              title: Text(_tr('createTeam')),
              subtitle: Text(_tr('newGroupChat')),
              onTap: () => Navigator.pop(context, 'group'),
            ),
            Container(
              margin: const EdgeInsets.symmetric(vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF112239),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: FenyvoPalette.gold, width: 1.6),
                boxShadow: [
                  BoxShadow(
                    color: FenyvoPalette.gold.withValues(alpha: 0.24),
                    blurRadius: 18,
                    spreadRadius: 1,
                  ),
                ],
              ),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(20),
                  onTap: () => Navigator.pop(context, 'temporary'),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Image.asset(
                              'assets/images/fenyvo_enigma_hood.png',
                              width: 68,
                              height: 68,
                              fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.privacy_tip_outlined,
                                color: FenyvoPalette.gold,
                                size: 48,
                              ),
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'ENIGMA',
                                    style: TextStyle(
                                      color: FenyvoPalette.gold,
                                      fontWeight: FontWeight.w900,
                                      fontSize: 19,
                                      letterSpacing: 1.4,
                                    ),
                                  ),
                                  SizedBox(height: 4),
                                  Text(
                                    'Временные и скрытые чаты',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFF0D1929),
                                border: Border.all(color: FenyvoPalette.gold),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: const Text(
                                'НОВОЕ',
                                style: TextStyle(
                                  color: FenyvoPalette.gold,
                                  fontSize: 9,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const Icon(
                              Icons.chevron_right_rounded,
                              color: FenyvoPalette.gold,
                              size: 32,
                            ),
                          ],
                        ),
                        const SizedBox(height: 7),
                        const Divider(color: FenyvoPalette.gold, height: 1),
                        const SizedBox(height: 9),
                        const Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Icon(
                              Icons.shield_outlined,
                              color: FenyvoPalette.gold,
                              size: 16,
                            ),
                            Text('Анонимно', style: TextStyle(fontSize: 10)),
                            Icon(
                              Icons.timer_outlined,
                              color: FenyvoPalette.gold,
                              size: 16,
                            ),
                            Text(
                              'Ограничено по времени',
                              style: TextStyle(fontSize: 10),
                            ),
                            Icon(
                              Icons.lock_outline,
                              color: FenyvoPalette.gold,
                              size: 16,
                            ),
                            Text('E2EE', style: TextStyle(fontSize: 10)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: AnimatedBuilder(
                            animation: TemporaryChatHub.instance,
                            builder: (context, _) {
                              final count =
                                  TemporaryChatHub.instance.activeCount;
                              final unread =
                                  TemporaryChatHub.instance.unreadCount;
                              final pending =
                                  TemporaryChatHub.instance.pendingCount +
                                  TemporaryChatHub
                                      .instance
                                      .incomingDirectInvites
                                      .length;
                              return TemporaryTrustText(
                                pending > 0
                                    ? '$count · $pending ждут'
                                    : (unread > 0
                                          ? '$count · $unread новых'
                                          : '$count активных'),
                                style: const TextStyle(
                                  color: FenyvoPalette.gold,
                                  fontSize: 11,
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.sync_rounded),
              title: Text(_tr('refreshConnection')),
              subtitle: Text(_tr('syncContactsEvents')),
              onTap: () => Navigator.pop(context, 'refresh'),
            ),
            ListTile(
              leading: const Icon(Icons.tune_rounded),
              title: Text(_tr('system')),
              subtitle: Text(_tr('spartanSettings')),
              onTap: () => Navigator.pop(context, 'settings'),
            ),
          ],
        ),
      ),
    );

    final desktopCommandMenu =
        Theme.of(context).platform == TargetPlatform.windows;
    final action = desktopCommandMenu
        ? await showDialog<String>(
            context: context,
            builder: (dialogContext) => Dialog(
              backgroundColor: const Color(0xFF1B304A),
              insetPadding: const EdgeInsets.all(24),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 600,
                  maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.82,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: IconButton(
                        tooltip: 'Close',
                        onPressed: () => Navigator.of(dialogContext).pop(),
                        icon: const Icon(
                          Icons.close_rounded,
                          color: FenyvoPalette.gold,
                        ),
                      ),
                    ),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                        child: commandMenu(dialogContext),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          )
        : await showModalBottomSheet<String>(
            context: context,
            showDragHandle: true,
            builder: commandMenu,
          );
    if (!mounted || action == null) return;
    if (action == 'temporary') {
      final socket = SocketService.instance;
      if (!socket.isAuthenticated || socket.currentAccountId == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: TemporaryTrustText(
              'Войдите в аккаунт, чтобы открыть временный контакт',
            ),
          ),
        );
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const TemporaryContactScreen()),
      );
      return;
    }
    if (action == 'pulse') await _showPulseRequests();
    if (action == 'group') await _openCreateGroup();
    if (action == 'refresh') await _refreshChats();
    if (action == 'settings') _selectSection(2);
  }

  Widget _mobileDeckButton(int index, IconData icon, String label) => Expanded(
    child: InkWell(
      key: ValueKey('mobile-command-$index'),
      onTap: () => _selectSection(index),
      borderRadius: BorderRadius.circular(18),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _section == index && index == 1
                ? _pulseBadgeIcon(icon, color: FenyvoPalette.gold)
                : Icon(
                    icon,
                    color: _section == index
                        ? FenyvoPalette.gold
                        : FenyvoPalette.secondary,
                  ),
            const SizedBox(height: 3),
            Tooltip(
              message: label,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: _section == index
                      ? FenyvoPalette.gold
                      : FenyvoPalette.secondary,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: .8,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _mobileCommandDock() {
    final language = AppLanguageService.instance;
    return SafeArea(
      key: const ValueKey('fenyvo-mobile-command-dock'),
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          decoration: BoxDecoration(
            color: FenyvoPalette.rail,
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: FenyvoPalette.line),
            boxShadow: const [
              BoxShadow(
                color: Color(0x55000000),
                blurRadius: 18,
                offset: Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            children: [
              _mobileDeckButton(
                0,
                Icons.chat_bubble_outline_rounded,
                language.text('connection'),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: IconButton.filled(
                  key: const ValueKey('spartan-command-button'),
                  tooltip: 'FENYVO COMMAND',
                  onPressed: _showCommandActions,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(56, 56),
                    backgroundColor: FenyvoPalette.gold,
                    foregroundColor: FenyvoPalette.onGold,
                    side: const BorderSide(
                      color: Color(0xFFE3C87C),
                      width: 1.5,
                    ),
                    shadowColor: FenyvoPalette.gold,
                    elevation: 7,
                  ),
                  icon: const Icon(Icons.bolt_rounded, size: 30),
                ),
              ),
              _mobileDeckButton(
                3,
                Icons.people_outline_rounded,
                AppLanguageService.instance.text('navContacts'),
              ),
              _mobileDeckButton(1, Icons.call_outlined, language.text('calls')),
              _mobileDeckButton(
                2,
                Icons.settings_outlined,
                language.text('settingsNav'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Desktop-only companion profile. Kept outside ChatScreen so message,
  // encryption and media flows remain untouched.
  Widget _desktopContactPanel(String user) {
    final online = _isUserOnline(user);
    final trusted = _trustedUsers.contains(user);
    final owner = SocketService.instance.currentUser ?? '';
    final totalMessages = owner.isEmpty
        ? 0
        : StorageService.getMessagesVisibleForOwner(owner, user).length;
    return Container(
      width: 280,
      decoration: const BoxDecoration(
        color: FenyvoPalette.canvasDeep,
        border: Border(left: BorderSide(color: FenyvoPalette.line)),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 17, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      AppLanguageService.instance
                          .text('dashboardProfile')
                          .toUpperCase(),
                      style: TextStyle(
                        color: FenyvoPalette.gold,
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 2,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: AppLanguageService.instance.text(
                      'desktopProfileHide',
                    ),
                    onPressed: () =>
                        setState(() => _desktopProfileVisible = false),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 26),
            Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: FenyvoPalette.gold, width: 1.5),
              ),
              child: _buildAvatar(user, radius: 49),
            ),
            const SizedBox(height: 18),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 15),
              child: Text(
                user,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: FenyvoPalette.ink,
                ),
              ),
            ),
            const SizedBox(height: 7),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.circle,
                  size: 8,
                  color: online ? FenyvoPalette.online : FenyvoPalette.muted,
                ),
                const SizedBox(width: 7),
                Text(
                  online
                      ? AppLanguageService.instance.text('contactsStatusOnline')
                      : AppLanguageService.instance.text(
                          'contactsStatusOffline',
                        ),
                  style: const TextStyle(color: FenyvoPalette.secondary),
                ),
              ],
            ),
            if (trusted) ...[
              const SizedBox(height: 9),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.verified_rounded,
                    size: 16,
                    color: FenyvoPalette.gold,
                  ),
                  SizedBox(width: 5),
                  Text(
                    AppLanguageService.instance.text('desktopTrustedContact'),
                    style: TextStyle(color: FenyvoPalette.gold, fontSize: 12),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 27),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  Expanded(
                    child: _desktopProfileAction(
                      Icons.call_rounded,
                      _tr('audio'),
                      () => _dial(user, false),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _desktopProfileAction(
                      Icons.videocam_rounded,
                      _tr('video'),
                      () => _dial(user, true),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 29),
            const Divider(height: 1, color: FenyvoPalette.line),
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 24, 22, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _tr('desktopConversationHeading'),
                    style: TextStyle(
                      color: FenyvoPalette.gold,
                      fontWeight: FontWeight.w800,
                      fontSize: 11,
                      letterSpacing: 1.8,
                    ),
                  ),
                  const SizedBox(height: 17),
                  Row(
                    children: [
                      const Icon(
                        Icons.chat_bubble_outline_rounded,
                        color: FenyvoPalette.secondary,
                        size: 19,
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Text(
                          _tr('desktopMessagesOnDevice'),
                          style: const TextStyle(
                            color: FenyvoPalette.secondary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      Text(
                        '$totalMessages',
                        style: const TextStyle(
                          color: FenyvoPalette.ink,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 15),
                  Row(
                    children: [
                      Icon(
                        Icons.lock_outline_rounded,
                        color: FenyvoPalette.gold,
                        size: 19,
                      ),
                      SizedBox(width: 11),
                      Expanded(
                        child: Text(
                          _tr('desktopSecuritySettingsInChat'),
                          style: TextStyle(
                            color: FenyvoPalette.secondary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Spacer(),
            Padding(
              padding: EdgeInsets.fromLTRB(20, 10, 20, 23),
              child: Text(
                'FENYVO · ${_tr('brandBeyondCommunication')}',
                style: TextStyle(
                  color: FenyvoPalette.muted,
                  fontSize: 9,
                  letterSpacing: 1.2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _desktopProfileAction(
    IconData icon,
    String title,
    VoidCallback action,
  ) => Material(
    color: FenyvoPalette.surfaceSoft,
    borderRadius: BorderRadius.circular(15),
    child: InkWell(
      onTap: action,
      borderRadius: BorderRadius.circular(15),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          border: Border.all(color: FenyvoPalette.line),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Column(
          children: [
            Icon(icon, color: FenyvoPalette.gold, size: 23),
            const SizedBox(height: 7),
            Text(
              title,
              style: const TextStyle(color: FenyvoPalette.ink, fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final desktop = MediaQuery.sizeOf(context).width >= 900;
    final body = _section == 3
        ? ContactsScreen(
            key: const ValueKey('fenyvo-contacts-screen'),
            contacts: const <String>[],
            onlineUsers: _onlineUsers.toSet(),
            onOpenChat: _openChat,
          )
        : _section == 1
        ? _callsPane()
        : _section == 2
        ? _settings()
        : desktop
        ? LayoutBuilder(
            builder: (context, constraints) {
              // The rail is outside this body. Always leave a readable chat.
              final usable = constraints.maxWidth;
              final maxContacts = (usable - 360.0).clamp(260.0, 550.0);
              final contactsWidth = _contactsWidth.clamp(260.0, maxContacts);
              final hasProfileSpace =
                  _selectedDesktopUser != null &&
                  MediaQuery.sizeOf(context).width >= 1360 &&
                  usable - contactsWidth - 7 - 280 >= 390;
              return Row(
                children: [
                  SizedBox(width: contactsWidth, child: _buildChatListPane()),
                  MouseRegion(
                    cursor: SystemMouseCursors.resizeColumn,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragUpdate: (details) {
                        setState(() {
                          _contactsWidth = (_contactsWidth + details.delta.dx)
                              .clamp(260.0, maxContacts);
                        });
                      },
                      onHorizontalDragEnd: (_) =>
                          unawaited(_saveContactsWidth()),
                      child: SizedBox(
                        width: 7,
                        height: double.infinity,
                        child: Center(
                          child: Container(width: 1, color: FenyvoPalette.line),
                        ),
                      ),
                    ),
                  ),
                  Expanded(child: _desktopConversation()),
                  if (hasProfileSpace) ...[
                    if (_desktopProfileVisible)
                      _desktopContactPanel(_selectedDesktopUser!)
                    else
                      IconButton(
                        tooltip: AppLanguageService.instance.text(
                          'desktopProfileShow',
                        ),
                        onPressed: () =>
                            setState(() => _desktopProfileVisible = true),
                        icon: const Icon(
                          Icons.person_outline_rounded,
                          color: FenyvoPalette.gold,
                        ),
                      ),
                  ],
                ],
              );
            },
          )
        : _buildChatListPane();
    if (desktop)
      return Scaffold(
        body: Row(
          children: [
            ColoredBox(
              color: FenyvoPalette.rail,
              child: SafeArea(
                child: SizedBox(
                  width: 72,
                  child: Column(
                    children: [
                      const SizedBox(height: 22),
                      const FenyvoBrand(compact: true),
                      const SizedBox(height: 34),
                      // FENYVO COMMAND is available on desktop as well as mobile.
                      Tooltip(
                        message: 'FENYVO COMMAND · ENIGMA',
                        child: InkWell(
                          key: const ValueKey('fenyvo-desktop-command-button'),
                          onTap: _showCommandActions,
                          borderRadius: BorderRadius.circular(14),
                          child: Container(
                            width: 50,
                            height: 50,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: FenyvoPalette.gold,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: const Color(0xFFE3C87C),
                                width: 1.5,
                              ),
                            ),
                            child: const Icon(
                              Icons.shield_outlined,
                              size: 28,
                              color: FenyvoPalette.onGold,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      _railButton(
                        0,
                        Icons.chat_bubble_outline_rounded,
                        AppLanguageService.instance.text('chats'),
                      ),
                      _railButton(
                        3,
                        Icons.people_outline_rounded,
                        AppLanguageService.instance.text('navContacts'),
                      ),
                      _railButton(
                        1,
                        Icons.call_outlined,
                        AppLanguageService.instance.text('calls'),
                        pulseBadge: true,
                      ),
                      const Spacer(),
                      _railButton(
                        2,
                        Icons.settings_outlined,
                        AppLanguageService.instance.text('settingsNav'),
                      ),
                      const SizedBox(height: 20),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(child: body),
          ],
        ),
      );
    return Scaffold(body: body, bottomNavigationBar: _mobileCommandDock());
  }
}
