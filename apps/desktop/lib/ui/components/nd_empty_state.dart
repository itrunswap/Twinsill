import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_icons.dart';

class NdEmptyState extends StatelessWidget {
  const NdEmptyState({
    super.key,
    required this.glyph,
    required this.title,
    this.description,
    this.actions = const [],
  });

  final NdGlyph glyph;
  final String title;
  final String? description;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final palette = context.nd;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(NdSpace.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.sm,
          children: [
            Container(
              padding: const EdgeInsets.all(NdSpace.md),
              decoration: BoxDecoration(
                color: palette.accentSoft,
                borderRadius: BorderRadius.circular(NdRadius.lg),
              ),
              child: NdIcon(glyph, size: NdSpace.xl, color: palette.accentText),
            ),
            Text(
              title,
              textAlign: TextAlign.center,
              style: NdTextStyle.heading,
            ),
            if (description case final text?)
              Text(
                text,
                textAlign: TextAlign.center,
                style: NdTextStyle.caption.copyWith(
                  color: palette.textSecondary,
                ),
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
    );
  }
}
