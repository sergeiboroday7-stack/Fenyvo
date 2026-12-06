import 'package:flutter/material.dart';

import 'fenyvo_circular_avatar_preview.dart';

Future<void> showFenyvoProfileAvatar(
  BuildContext context,
  ImageProvider image,
) async {
  if (!context.mounted) return;

  try {
    await showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierColor: Colors.black87,
      builder: (_) => FenyvoCircularAvatarPreview(image: image),
    );
  } finally {
    await image.evict();
  }
}

class FenyvoProfileAvatar extends StatelessWidget {
  const FenyvoProfileAvatar({
    super.key,
    required this.image,
    required this.fallback,
    this.radius = 25,
    this.backgroundColor = const Color(0xFF162539),
  });

  final ImageProvider? image;
  final Widget fallback;
  final double radius;
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) {
    final original = image;

    final avatar = CircleAvatar(
      radius: radius,
      backgroundColor: backgroundColor,
      backgroundImage: original == null
          ? null
          : ResizeImage(original, width: 128, allowUpscaling: false),
      child: original == null ? fallback : null,
    );

    if (original == null) return avatar;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => showFenyvoProfileAvatar(context, original),
        child: avatar,
      ),
    );
  }
}
