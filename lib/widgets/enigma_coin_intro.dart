import 'dart:math' as math;
import 'package:flutter/material.dart';

class EnigmaCoinIntro extends StatelessWidget {
  const EnigmaCoinIntro({super.key, required this.onFinished});
  final VoidCallback onFinished;

  @override
  Widget build(BuildContext context) {
    const gold = Color(0xFFD8B36C);
    return ColoredBox(
      color: const Color(0xFF0D1929),
      child: SafeArea(
        child: Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 4 * math.pi),
            duration: const Duration(milliseconds: 2300),
            curve: Curves.easeInOutCubic,
            onEnd: onFinished,
            builder: (context, angle, coin) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.identity()..setEntry(3, 2, 0.001)..rotateY(angle),
                    child: coin,
                  ),
                  const SizedBox(height: 34),
                  const Text('FENYVO ENIGMA',
                    style: TextStyle(color: gold, fontSize: 24, fontWeight: FontWeight.bold, letterSpacing: 2)),
                ],
              );
            },
            child: Container(
              width: 190, height: 190,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF162539),
                border: Border.all(color: gold, width: 3),
                boxShadow: [BoxShadow(color: gold.withValues(alpha: .4), blurRadius: 40, spreadRadius: 5)],
              ),
              child: Image.asset('assets/images/fenyvo_enigma_hood.png', fit: BoxFit.contain),
            ),
          ),
        ),
      ),
    );
  }
}
