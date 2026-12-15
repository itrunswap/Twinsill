import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_button.dart';
import 'nd_icons.dart';

class NdGlassChip extends StatelessWidget {
  const NdGlassChip({
    super.key,
    required this.label,
    this.icon,
    this.glyph,
    this.onPressed,
    this.mono = false,
    this.iconOnly = false,
    this.frosted = true,
  }) : assert(icon == null || glyph == null),
       assert(!iconOnly || icon != null || glyph != null);

  final String label;
  final IconData? icon;
  final NdGlyph? glyph;
  final VoidCallback? onPressed;
  final bool mono, iconOnly, frosted;

  @override
  Widget build(BuildContext context) {
    const radius = BorderRadius.all(Radius.circular(NdRadius.md));
    const background = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        color: NexDeskPalette.glassBackground,
        border: Border.fromBorderSide(
          BorderSide(color: NexDeskPalette.glassBorder),
        ),
      ),
    );
    final ink = NdTextStyle.caption
        .merge(mono ? NdTextStyle.mono : null)
        .copyWith(color: NexDeskPalette.glassText);
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: frosted
              ? ClipRRect(
                  borderRadius: radius,
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                    child: background,
                  ),
                )
              : background,
        ),
        if (onPressed != null || iconOnly)
          Theme(
            data: Theme.of(context)
                .copyWith(extensions: [NexDeskPalette.obsidian]),
            child: iconOnly
                ? NdIconButton(
                    tooltip: label,
                    icon: icon,
                    glyph: glyph,
                    size: NdButtonSize.sm,
                    onPressed: onPressed,
                  )
                : NdButton(
                    variant: NdButtonVariant.ghost,
                    size: NdButtonSize.sm,
                    icon: icon,
                    glyph: glyph,
                    onPressed: onPressed,
                    child: Text(
                      label,
                      style: ink,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
          )
        else
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: NdSpace.sm,
              vertical: NdSpace.xs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: NdSpace.xs,
              children: [
                if (glyph case final leading?)
                  NdIcon(leading, size: 14, color: NexDeskPalette.glassText)
                else if (icon case final leading?)
                  Icon(leading, size: 14, color: NexDeskPalette.glassText),
                Flexible(
                  child: Text(
                    label,
                    style: ink,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
