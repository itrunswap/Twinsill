import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_button.dart';
import 'nd_icons.dart';

class NdBreadcrumbItem {
  const NdBreadcrumbItem({required this.label, this.onPressed});

  final String label;
  final VoidCallback? onPressed;
}

class NdBreadcrumb extends StatelessWidget {
  const NdBreadcrumb({super.key, required this.items});

  final List<NdBreadcrumbItem> items;

  @override
  Widget build(BuildContext context) {
    final palette = context.nd;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < items.length; index++) ...[
            if (index > 0)
              NdIcon(
                NdGlyph.chevronRight,
                size: NdSpace.md,
                color: palette.iconMuted,
              ),
            if (index < items.length - 1 && items[index].onPressed != null)
              NdButton(
                size: NdButtonSize.sm,
                variant: NdButtonVariant.ghost,
                onPressed: items[index].onPressed,
                child: Text(items[index].label),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: NdSpace.xs),
                child: Text(
                  items[index].label,
                  style: index == items.length - 1
                      ? NdTextStyle.heading.copyWith(color: palette.text)
                      : NdTextStyle.label.copyWith(
                          color: palette.textSecondary,
                        ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
