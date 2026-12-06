import 'package:flutter/material.dart';

import 'fenyvo_centered_dialog.dart';

Future<T?> showFenyvoPlatformCard<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Color? backgroundColor,
  bool? showDragHandle,
  bool isScrollControlled = false,
  bool useRootNavigator = false,
  bool useSafeArea = false,
  bool isDismissible = true,
  bool enableDrag = true,
  Color? barrierColor,
  bool scrollable = true,
  double maxWidth = 460,
}) {
  if (Theme.of(context).platform == TargetPlatform.windows) {
    return FenyvoCenteredDialog.open<T>(
      context: context,
      builder: builder,
      maxWidth: maxWidth,
      scrollable: scrollable,
      dismissible: isDismissible,
    );
  }

  return showModalBottomSheet<T>(
    context: context,
    builder: builder,
    backgroundColor: backgroundColor,
    showDragHandle: showDragHandle,
    isScrollControlled: isScrollControlled,
    useRootNavigator: useRootNavigator,
    useSafeArea: useSafeArea,
    isDismissible: isDismissible,
    enableDrag: enableDrag,
    barrierColor: barrierColor,
  );
}
