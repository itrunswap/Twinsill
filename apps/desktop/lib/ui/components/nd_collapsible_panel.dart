import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_card.dart';
import 'nd_icons.dart';
import 'nd_tappable.dart';

class NdCollapsiblePanel extends StatelessWidget {
  const NdCollapsiblePanel({
    super.key,
    required this.expanded,
    required this.onToggle,
    required this.title,
    this.summary,
    this.trailing,
    required this.child,
    required this.maxBodyHeight,
  });

  final bool expanded;
  final VoidCallback onToggle;
  final Widget title, child;
  final Widget? summary, trailing;
  final double maxBodyHeight;

  @override
  Widget build(BuildContext context) {
    final palette = context.nd;
    return NdCard(
      padding: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: NdTappable(
                  expanded: expanded,
                  onPressed: onToggle,
                  builder: (context, states) => Container(
                    color: states.contains(WidgetState.hovered)
                        ? palette.bgHover
                        : palette.bgCard,
                    padding: const EdgeInsets.symmetric(
                      vertical: NdSpace.md,
                      horizontal: NdSpace.lg,
                    ),
                    child: Row(
                      spacing: NdSpace.sm,
                      children: [
                        AnimatedRotation(
                          turns: expanded ? .25 : 0,
                          duration: NdMotion.feedback,
                          child: NdIcon(
                            NdGlyph.chevronRight,
                            size: NdSpace.lg,
                            color: palette.textSecondary,
                          ),
                        ),
                        Flexible(
                          child: DefaultTextStyle.merge(
                            style: NdTextStyle.heading,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            child: title,
                          ),
                        ),
                        if (summary case final value?)
                          Expanded(
                            child: DefaultTextStyle.merge(
                              style: NdTextStyle.caption
                                  .merge(NdTextStyle.tnum)
                                  .copyWith(color: palette.textSecondary),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              child: value,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (trailing case final value?)
                Padding(
                  padding: const EdgeInsets.only(right: NdSpace.sm),
                  child: value,
                ),
            ],
          ),
          if (expanded)
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: palette.border)),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxBodyHeight),
                child: SingleChildScrollView(child: child),
              ),
            ),
        ],
      ),
    );
  }
}
