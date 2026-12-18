import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_icons.dart';
import 'nd_tappable.dart';

class NdDropZone extends StatelessWidget {
  const NdDropZone.inline({
    super.key,
    required this.label,
    this.subtitle,
    this.minHeight,
    this.onPressed,
    this.highlighted = false,
    this.actions = const [],
  }) : _overlay = false;

  const NdDropZone.overlay({super.key, required this.label})
    : _overlay = true,
      subtitle = null,
      minHeight = null,
      highlighted = true,
      onPressed = null,
      actions = const [];

  final String label;
  final String? subtitle;
  final double? minHeight;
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
              if (_overlay)
                NdIcon(
                  NdGlyph.uploadCloud,
                  size: NdSpace.xxl,
                  color: palette.accentText,
                )
              else
                AnimatedScale(
                  scale: active ? 1.05 : 1,
                  duration: NdMotion.feedback,
                  curve: NdMotion.ease,
                  child: Container(
                    width: 44,
                    height: 44,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: palette.accentSoft,
                      borderRadius: BorderRadius.circular(NdRadius.lg),
                    ),
                    child: NdIcon(
                      NdGlyph.uploadCloud,
                      size: 22,
                      color: palette.accentText,
                    ),
                  ),
                ),
              Column(
                mainAxisSize: MainAxisSize.min,
                spacing: NdSpace.xs,
                children: [
                  Text(
                    label,
                    style: (_overlay ? NdTextStyle.label : NdTextStyle.heading)
                        .copyWith(color: palette.text),
                    textAlign: TextAlign.center,
                  ),
                  if (subtitle case final text?)
                    Text(
                      text,
                      style: NdTextStyle.caption.copyWith(
                        color: palette.textSecondary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                ],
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
            builder: (context, states) => ConstrainedBox(
              constraints: BoxConstraints(minHeight: minHeight ?? 0),
              child: surface(
                highlighted ||
                    states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.focused),
              ),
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
