import 'dart:math' as math;

import 'package:flutter/material.dart';

class FenyvoCircularAvatarPreview extends StatelessWidget {
  const FenyvoCircularAvatarPreview({super.key, required this.image});
  final ImageProvider image;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final diameter = math.min(
          480.0,
          math.min(constraints.maxWidth, constraints.maxHeight) * 0.82,
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(context).pop(),
            ),
            Center(
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 0.72, end: 1.0),
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                builder: (_, scale, child) =>
                    Transform.scale(scale: scale, child: child),
                child: GestureDetector(
                  onTap: () {},
                  child: Container(
                    width: diameter,
                    height: diameter,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0xFF162539),
                      border: Border.all(
                        color: const Color(0xFFD8B36C),
                        width: 2,
                      ),
                      boxShadow: const [
                        BoxShadow(color: Color(0x33D8B36C), blurRadius: 22),
                      ],
                    ),
                    padding: const EdgeInsets.all(2),
                    child: ClipOval(
                      child: Image(
                        image: image,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Icon(
                          Icons.person_outline,
                          size: 80,
                          color: Color(0xFFD8B36C),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
