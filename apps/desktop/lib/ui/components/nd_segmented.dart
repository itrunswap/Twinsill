import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_tappable.dart';

class NdSegmented<T> extends StatelessWidget {
  const NdSegmented({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.disabledOptions = const {},
    this.optionBuilder,
    this.expanded = false,
  });

  final T value;
  final bool expanded;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  final Set<T> disabledOptions;
  final Widget Function(T value, String label)? optionBuilder;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final hover = Color.alphaBlend(p.bgHover, p.bgSubtle);
    final segments = <Widget>[
      for (final entry in options.entries)
        NdTappable(
          key: ValueKey(entry.key),
          selected: entry.key == value,
          onPressed: onChanged == null || disabledOptions.contains(entry.key)
              ? null
              : () => onChanged!(entry.key),
          builder: (context, states) {
            final selected = states.contains(WidgetState.selected);
            final focused = states.contains(WidgetState.focused);
            final style = NdTextStyle.inheritFont(
              context,
              NdTextStyle.label.copyWith(
                color: states.contains(WidgetState.disabled)
                    ? p.textMuted
                    : selected
                    ? p.text
                    : p.textSecondary,
              ),
            );
            return AnimatedContainer(
              duration: NdMotion.selection,
              curve: NdMotion.slide,
              constraints: const BoxConstraints(minHeight: 26),
              padding: const EdgeInsets.symmetric(horizontal: NdSpace.sm),
              decoration: BoxDecoration(
                color: selected
                    ? p.bgElevated
                    : states.contains(WidgetState.hovered)
                    ? hover
                    : p.bgSubtle,
                borderRadius: BorderRadius.circular(NdRadius.sm),
                border: Border.all(
                  color: focused
                      ? p.borderFocus
                      : selected && p.isDark
                      ? p.border
                      : p.borderFocus.withValues(alpha: 0),
                ),
                boxShadow: [
                  BoxShadow(
                    color: selected ? p.shadow : p.shadow.withValues(alpha: 0),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  ),
                  p.keyboardFocusShadow(focused),
                ],
              ),
              // Size to the label so the segments can wrap in narrow panes.
              child: Align(
                widthFactor: 1,
                child: AnimatedDefaultTextStyle(
                  duration: NdMotion.selection,
                  curve: NdMotion.slide,
                  style: style,
                  child:
                      optionBuilder?.call(entry.key, entry.value) ??
                      Text(entry.value, overflow: TextOverflow.ellipsis),
                ),
              ),
            );
          },
        ),
    ];
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: p.bgSubtle,
        border: Border.all(
          color: p.border,
          strokeAlign: BorderSide.strokeAlignInside,
        ),
        borderRadius: BorderRadius.circular(NdRadius.md),
      ),
      child: expanded
          ? Row(
              spacing: NdSpace.xs,
              children: [
                for (final segment in segments) Expanded(child: segment),
              ],
            )
          : Wrap(
              spacing: NdSpace.xs,
              runSpacing: NdSpace.xs,
              children: segments,
            ),
    );
  }
}
