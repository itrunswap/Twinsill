import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';
import 'wall_controller.dart';
import 'wall_session.dart';

Widget wallIconButton({
  IconData? icon,
  NdGlyph? glyph,
  required String label,
  required VoidCallback? onPressed,
}) => NdIconButton(
  tooltip: label,
  icon: icon,
  glyph: glyph,
  onPressed: onPressed,
);

Future<void> popOutWallSession(
  BuildContext context,
  WallController wall,
  WallSession session,
) async {
  if (!await wall.popOut(session) && context.mounted) {
    NdToastOverlay.show(context, '无法打开独立窗口，会话仍在屏幕墙。');
  }
}
