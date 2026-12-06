import 'package:flutter/material.dart';

import '../services/temporary_trust_l10n.dart';

class EnigmaInfoDialog extends StatefulWidget {
  const EnigmaInfoDialog({super.key});
  @override
  State<EnigmaInfoDialog> createState() => _EnigmaInfoDialogState();
}

class _EnigmaInfoDialogState extends State<EnigmaInfoDialog> {
  bool _doNotShowAgain = false;
  @override
  Widget build(BuildContext context) {
    const gold = Color(0xFFD8B36C);
    const navy = Color(0xFF0D1929);
    return Dialog(
      backgroundColor: const Color(0xFF162539),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: gold, width: 1.5),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      Image.asset(
                        'assets/images/fenyvo_enigma_hood.png',
                        width: 86,
                        height: 86,
                      ),
                      const SizedBox(height: 12),
                      const TemporaryTrustText(
                        'Что такое ENIGMA?',
                        style: TextStyle(
                          color: gold,
                          fontSize: 23,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 14),
                      const TemporaryTrustText(
                        'Приватное пространство для временного защищённого общения.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white),
                      ),
                      const SizedBox(height: 16),
                      const ListTile(
                        dense: true,
                        leading: Icon(
                          Icons.visibility_off_outlined,
                          color: gold,
                        ),
                        title: TemporaryTrustText(
                          'Основной профиль скрыт до вашего согласия',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                      const ListTile(
                        dense: true,
                        leading: Icon(Icons.schedule_outlined, color: gold),
                        title: TemporaryTrustText(
                          'Приглашение имеет ограниченный срок действия',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                      const ListTile(
                        dense: true,
                        leading: Icon(Icons.lock_outline, color: gold),
                        title: TemporaryTrustText(
                          'E2EE и подтверждение входа владельцем',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                      const TemporaryTrustText(
                        'Передавайте ссылку только тем, кому доверяете. Получатель ссылки может отправить запрос на вход.',
                        style: TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ),
              CheckboxListTile(
                value: _doNotShowAgain,
                onChanged: (value) =>
                    setState(() => _doNotShowAgain = value ?? false),
                activeColor: gold,
                checkColor: navy,
                contentPadding: EdgeInsets.zero,
                title: const TemporaryTrustText(
                  'Больше не показывать',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () => Navigator.of(context).pop(_doNotShowAgain),
                  style: FilledButton.styleFrom(
                    backgroundColor: gold,
                    foregroundColor: navy,
                  ),
                  child: const TemporaryTrustText('Продолжить'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
