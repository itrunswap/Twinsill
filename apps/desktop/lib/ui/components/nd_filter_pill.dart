import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_tappable.dart';

class NdFilterPill extends StatelessWidget {
  const NdFilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onPressed,
    this.count,
  });

  final String label;
  final bool selected;
  final VoidCallback? onPressed;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return NdTappable(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      onPressed: onPressed,
      builder: (context, states) {
        final focused = states.contains(WidgetState.focused);
        final enabled = onPressed != null;
        final style = NdTextStyle.caption.copyWith(
          color: !enabled
              ? p.textMuted
              : selected
              ? p.accentText
              : p.textSecondary,
          fontWeight: FontWeight.w500,
        );
        return Container(
          constraints: const BoxConstraints(minHeight: 26),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: selected
                ? p.accentSoft
                : enabled && states.contains(WidgetState.hovered)
                ? Color.alphaBlend(p.bgHover, p.bgSubtle)
                : p.bgSubtle,
            borderRadius: BorderRadius.circular(NdRadius.pill),
            border: Border.all(
              color: focused ? p.borderFocus : NexDeskPalette.clear,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: NdSpace.xs,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
              if (count != null)
                Text('$count', style: style.merge(NdTextStyle.tnum)),
            ],
          ),
        );
      },
    );
  }
}
