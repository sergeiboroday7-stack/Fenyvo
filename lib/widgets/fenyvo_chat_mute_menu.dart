import 'package:flutter/material.dart';

import '../services/app_language_service.dart';
import '../services/chat_mute_policy.dart';
import '../services/chat_mute_store.dart';

class FenyvoChatMuteMenu {
  static const gold = Color(0xFFD8B36C);
  static const navy = Color(0xFF101E34);

  static String tr(String ru, String uk, String en) {
    return switch (AppLanguageService.instance.code.value) {
      'uk' => uk,
      'en' => en,
      _ => ru,
    };
  }

  static String muteLabel(bool muted) => muted
      ? tr('Включить звук', 'Увімкнути звук', 'Unmute')
      : tr('Отключить звук', 'Вимкнути звук', 'Mute');

  static String durationLabel(ChatMuteDuration duration) {
    return switch (duration) {
      ChatMuteDuration.fifteenMinutes => tr(
        'На 15 минут',
        'На 15 хвилин',
        'For 15 minutes',
      ),
      ChatMuteDuration.oneHour => tr('На 1 час', 'На 1 годину', 'For 1 hour'),
      ChatMuteDuration.eightHours => tr(
        'На 8 часов',
        'На 8 годин',
        'For 8 hours',
      ),
      ChatMuteDuration.twentyFourHours => tr(
        'На 24 часа',
        'На 24 години',
        'For 24 hours',
      ),
      ChatMuteDuration.forever => tr(
        'До ручного включения',
        'До ручного увімкнення',
        'Until manually enabled',
      ),
    };
  }

  static Future<ChatMuteDuration?> chooseDuration(BuildContext context) {
    return showDialog<ChatMuteDuration>(
      context: context,
      barrierColor: Colors.black54,
      builder: (dialogContext) => Dialog(
        alignment: Alignment.center,
        backgroundColor: navy,
        insetPadding: const EdgeInsets.all(20),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: const BorderSide(color: gold, width: 1.2),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 22, 18, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.notifications_off_outlined,
                    color: gold,
                    size: 34,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    muteLabel(false),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: gold,
                      fontSize: 21,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    tr(
                      'Локальные уведомления будут без звука.',
                      'Локальні сповіщення будуть без звуку.',
                      'Local notifications will be silent.',
                    ),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  const SizedBox(height: 16),
                  for (final duration in ChatMuteDuration.values)
                    ListTile(
                      leading: Icon(
                        duration == ChatMuteDuration.forever
                            ? Icons.notifications_off_outlined
                            : Icons.access_time_rounded,
                        color: gold,
                      ),
                      title: Text(
                        durationLabel(duration),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                        ),
                      ),
                      trailing: const Icon(Icons.chevron_right, color: gold),
                      onTap: () => Navigator.pop(dialogContext, duration),
                    ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(
                      tr('Отмена', 'Скасувати', 'Cancel'),
                      style: const TextStyle(color: gold),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static Future<bool> manage({
    required BuildContext context,
    required String accountId,
    required ChatMuteScope scope,
    required String chatId,
    required bool Function() isCurrent,
  }) async {
    if (!context.mounted || !isCurrent()) return false;

    final store = ChatMuteStore();

    try {
      final muted = await store.isMuted(
        accountId: accountId,
        scope: scope,
        chatId: chatId,
        now: DateTime.now(),
      );

      if (!context.mounted || !isCurrent()) return false;

      if (muted) {
        await store.unmute(accountId: accountId, scope: scope, chatId: chatId);
        return context.mounted && isCurrent();
      }

      final duration = await chooseDuration(context);

      if (duration == null || !context.mounted || !isCurrent()) {
        return false;
      }

      await store.mute(
        accountId: accountId,
        scope: scope,
        chatId: chatId,
        duration: duration,
        now: DateTime.now(),
        isCurrent: () => context.mounted && isCurrent(),
      );

      return context.mounted && isCurrent();
    } catch (_) {
      if (context.mounted && isCurrent()) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              tr(
                'Не удалось сохранить настройки звука',
                'Не вдалося зберегти налаштування звуку',
                'Could not save sound settings',
              ),
            ),
          ),
        );
      }

      return false;
    }
  }
}
