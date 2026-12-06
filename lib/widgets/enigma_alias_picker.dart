import 'dart:math';

import 'package:flutter/material.dart';

import '../services/temporary_trust_message.dart';
import '../services/temporary_trust_l10n.dart';

Future<String?> showEnigmaAliasPicker(BuildContext context) async {
  final lang = TemporaryTrustL10n.languageCode;
  String t(String ru, String uk, String en) => lang == 'ru'
      ? ru
      : lang == 'uk'
      ? uk
      : en;
  final names = <List<String>>[
    lang == 'en'
        ? [
            'Hector',
            'Max',
            'Alex',
            'Leo',
            'Oscar',
            'Victor',
            'Arthur',
            'Mark',
            'Peter',
            'Sam',
          ]
        : [
            'Гектор',
            'Макс',
            'Алекс',
            'Леон',
            'Оскар',
            'Виктор',
            'Артур',
            'Марк',
            'Вася',
            'Петя',
          ],
    lang == 'en'
        ? [
            'Maria',
            'Dasha',
            'Alice',
            'Sofia',
            'Luna',
            'Athena',
            'Eva',
            'Emma',
            'Anna',
            'Glasha',
          ]
        : [
            'Маша',
            'Даша',
            'Алиса',
            'София',
            'Луна',
            'Афина',
            'Ева',
            'Эмма',
            'Анна',
            'Глаша',
          ],
    lang == 'en'
        ? [
            'Phoenix',
            'Phantom',
            'Shadow',
            'Echo',
            'Onyx',
            'Mirage',
            'Storm',
            'Cosmos',
          ]
        : [
            'Феникс',
            'Фантом',
            'Тень',
            'Эхо',
            'Оникс',
            'Мираж',
            'Шторм',
            'Космос',
          ],
  ];
  String alias = '';
  int group = 0;
  const gold = Color(0xFFD8B36C);
  return showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) => AlertDialog(
        backgroundColor: const Color(0xFF162539),
        title: Text(
          t('Псевдоним ENIGMA', 'Псевдонім ENIGMA', 'ENIGMA alias'),
          style: const TextStyle(color: gold),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: 6,
                children: List.generate(
                  3,
                  (i) => ChoiceChip(
                    label: Text(
                      [
                        t('Мужские', 'Чоловічі', 'Male'),
                        t('Женские', 'Жіночі', 'Female'),
                        t('Нейтральные', 'Нейтральні', 'Neutral'),
                      ][i],
                    ),
                    selected: group == i,
                    selectedColor: gold,
                    onSelected: (_) => update(() => group = i),
                  ),
                ),
              ),
              Wrap(
                spacing: 6,
                children: names[group]
                    .map(
                      (name) => ChoiceChip(
                        label: Text(name),
                        selected: alias == name,
                        selectedColor: gold,
                        onSelected: (_) => update(() => alias = name),
                      ),
                    )
                    .toList(),
              ),
              TextField(
                maxLength: 24,
                style: const TextStyle(color: Colors.white),
                onChanged: (v) => update(() => alias = v),
                decoration: InputDecoration(
                  labelText: t(
                    'Свой псевдоним',
                    'Власний псевдонім',
                    'Custom alias',
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: () => update(
                  () => alias =
                      names[group][Random.secure().nextInt(
                        names[group].length,
                      )],
                ),
                icon: const Icon(Icons.shuffle, color: gold),
                label: Text(t('Случайный', 'Випадковий', 'Random')),
              ),
              Text(alias, style: const TextStyle(color: gold, fontSize: 22)),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('Отмена', 'Скасувати', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: gold),
            onPressed: TemporaryTrustMessage.normalizeAlias(alias) == null
                ? null
                : () => Navigator.pop(
                    ctx,
                    TemporaryTrustMessage.normalizeAlias(alias),
                  ),
            child: Text(t('Продолжить', 'Продовжити', 'Continue')),
          ),
        ],
      ),
    ),
  );
}
