import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_icons.dart';
import 'nd_tappable.dart';

class NdDropZone extends StatelessWidget {
  const NdDropZone.inline({
    super.key,
    required this.label,
    this.onPressed,
    this.highlighted = false,
    this.actions = const [],
  }) : _overlay = false;

  const NdDropZone.overlay({super.key, required this.label})
    : _overlay = true,
      highlighted = true,
      onPressed = null,
      actions = const [];

  final String label;
  final VoidCallback? onPressed;
  final List<Widget> actions;
  final bool highlighted, _overlay;

  @override
  Widget build(BuildContext context) {
    final palette = context.nd;
    Widget surface(bool active) => CustomPaint(
      painter: _DropOutline(
        active ? palette.accent : palette.borderStrong,
        active ? palette.accentSoft : palette.bgSubtle,
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(NdSpace.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: NdSpace.sm,
            children: [
              NdIcon(
                NdGlyph.uploadCloud,
                size: NdSpace.xxl,
                color: palette.accentText,
              ),
              Text(
                label,
                style: NdTextStyle.label.copyWith(color: palette.text),
                textAlign: TextAlign.center,
              ),
              if (actions.isNotEmpty)
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: NdSpace.sm,
                  runSpacing: NdSpace.sm,
                  children: actions,
                ),
            ],
          ),
        ),
      ),
    );
    return _overlay
        ? IgnorePointer(child: surface(true))
        : NdTappable(
            onPressed: onPressed,
            builder: (context, states) => surface(
              highlighted ||
                  states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused),
            ),
          );
  }
}

class _DropOutline extends CustomPainter {
  const _DropOutline(this.stroke, this.fill);

  final Color stroke, fill;

  @override
  void paint(Canvas canvas, Size size) {
    final inset = NexDeskPalette.line / 2;
    if (size.shortestSide <= NexDeskPalette.line) return;
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(inset),
          const Radius.circular(NdRadius.lg),
        ),
      );
    canvas.drawPath(outline, Paint()..color = fill);
    final pen = Paint()
      ..color = stroke
      ..style = PaintingStyle.stroke
      ..strokeWidth = NexDeskPalette.line;
    for (final segment in outline.computeMetrics()) {
      for (var offset = 0.0; offset < segment.length; offset += NdSpace.md) {
        canvas.drawPath(
          segment.extractPath(
            offset,
            math.min(offset + NdSpace.sm, segment.length),
          ),
          pen,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DropOutline oldDelegate) =>
      stroke != oldDelegate.stroke || fill != oldDelegate.fill;
}
