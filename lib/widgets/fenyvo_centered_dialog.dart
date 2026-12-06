import 'package:flutter/material.dart';

class FenyvoCenteredDialog extends StatelessWidget {
  const FenyvoCenteredDialog({
    super.key,
    required this.child,
    this.maxWidth = 460,
    this.scrollable = false,
  });

  final Widget child;
  final double maxWidth;
  final bool scrollable;

  static Future<T?> open<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    double maxWidth = 460,
    bool dismissible = true,
    bool scrollable = false,
  }) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: dismissible,
      barrierColor: Colors.black54,
      builder: (dialogContext) => FenyvoCenteredDialog(
        maxWidth: maxWidth,
        scrollable: scrollable,
        child: Builder(builder: builder),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      alignment: Alignment.center,
      backgroundColor: const Color(0xFF162539),
      insetPadding: const EdgeInsets.all(16),
      constraints: BoxConstraints(maxWidth: maxWidth),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Color(0xFFD8B36C), width: 1.2),
      ),
      child: scrollable ? SingleChildScrollView(child: child) : child,
    );
  }
}
