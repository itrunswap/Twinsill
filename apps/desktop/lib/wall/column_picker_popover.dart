import 'package:flutter/material.dart';

import '../ui/anchored_popover.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'wall_controller.dart';

class ColumnPickerPopover extends StatelessWidget {
  const ColumnPickerPopover({
    super.key,
    required this.wall,
    this.compact = false,
  });
  final WallController wall;
  final bool compact;

  @override
  Widget build(BuildContext context) => AnchoredPopover(
    width: 320,
    anchor: (_, menu) => compact
        ? NdIconButton(
            glyph: NdGlyph.columns,
            tooltip: wall.columns == 0 ? '自动列数' : '${wall.columns} 列',
            onPressed: () => menu.isOpen ? menu.close() : menu.open(),
          )
        : NdButton(
            onPressed: () => menu.isOpen ? menu.close() : menu.open(),
            glyph: NdGlyph.columns,
            trailing: const NdIcon(NdGlyph.chevronDown, size: 16),
            child: Text(
              wall.columns == 0 ? '自动列数' : '${wall.columns} 列',
              style: NdTextStyle.tnum,
            ),
          ),
    panel: (context, menu) {
      final p = context.nd;
      final automatic = wall.columns == 0;
      const counts = [2, 3, 4, 5, 6, 7, 8];
      void select(int columns) {
        wall.setColumns(columns);
        menu.close();
      }

      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.sm,
        children: [
          NdButton(
            key: const ValueKey('wall-column-0'),
            size: NdButtonSize.lg,
            variant: automatic
                ? NdButtonVariant.navigation
                : NdButtonVariant.secondary,
            active: automatic,
            expand: true,
            glyph: NdGlyph.fitScreen,
            onPressed: () => select(0),
            trailing: automatic
                ? NdIcon(NdGlyph.check, size: NdSpace.lg, color: p.accentText)
                : null,
            child: const Text('自动', maxLines: 1, softWrap: false),
          ),
          LayoutBuilder(
            builder: (context, box) {
              final digitWidth = MediaQuery.textScalerOf(context)
                  .scale(NdTextStyle.button.fontSize!);
              final cellWidth =
                  (digitWidth + 2 * (NdSpace.xs + NexDeskPalette.line)).clamp(
                    NdButtonSize.md.height,
                    double.infinity,
                  );
              final columns =
                  ((box.maxWidth + NdSpace.sm) / (cellWidth + NdSpace.sm))
                      .floor();
              return PopoverGrid(
                columns: columns >= counts.length
                    ? counts.length
                    : columns.clamp(1, 4),
                children: [
                  for (final count in counts)
                    NdButton(
                      key: ValueKey('wall-column-$count'),
                      size: NdButtonSize.lg,
                      active: count == wall.columns,
                      variant: count == wall.columns
                          ? NdButtonVariant.navigation
                          : NdButtonVariant.secondary,
                      padding: const EdgeInsets.symmetric(
                        horizontal: NdSpace.xs,
                      ),
                      onPressed: () => select(count),
                      child: Text(
                        '$count',
                        maxLines: 1,
                        softWrap: false,
                        style: NdTextStyle.tnum,
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      );
    },
  );
}
