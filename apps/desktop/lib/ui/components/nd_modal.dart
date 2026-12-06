import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_button.dart';
import 'nd_icons.dart';

class NdModal extends StatelessWidget {
  const NdModal({
    super.key,
    required this.title,
    required this.child,
    this.badge,
    this.actions = const [],
    this.width = md,
    this.closable = true,
    this.scrollable = true,
  });

  static const sm = 380.0;
  static const md = 440.0;
  static const lg = 560.0;

  final String title;
  final Widget child;
  final Widget? badge;
  final List<Widget> actions;
  final double width;
  final bool closable, scrollable;

  static Future<T?> show<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
  }) => Navigator.of(context, rootNavigator: true).push(
    route<T>(context, builder: builder, barrierDismissible: barrierDismissible),
  );

  static RawDialogRoute<T> route<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
  }) {
    final captured = InheritedTheme.capture(
      from: context,
      to: Navigator.of(context, rootNavigator: true).context,
    );
    return RawDialogRoute<T>(
      barrierDismissible: barrierDismissible,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: NexDeskPalette.glassBase.withValues(alpha: .48),
      transitionDuration: NdMotion.feedback,
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      pageBuilder: (context, _, _) => captured.wrap(builder(context)),
      transitionBuilder: (_, animation, _, child) {
        final progress = animation.drive(CurveTween(curve: NdMotion.ease));
        return FadeTransition(
          opacity: progress,
          child: ScaleTransition(
            scale: progress.drive(Tween(begin: .98, end: 1.0)),
            child: child,
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final radius = BorderRadius.circular(NdRadius.lg);
    return SafeArea(
      child: Dialog(
        insetPadding: const EdgeInsets.all(NdSpace.xxl),
        backgroundColor: NexDeskPalette.clear,
        elevation: 0,
        surfaceTintColor: NexDeskPalette.clear,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: p.bgElevated,
            borderRadius: radius,
            boxShadow: p.elevation,
          ),
          child: ClipRRect(
            borderRadius: radius,
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(color: p.borderStrong),
              ),
              child: SizedBox(
                width: width,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        NdSpace.lg,
                        NdSpace.md,
                        NdSpace.sm,
                        NdSpace.md,
                      ),
                      child: Row(
                        spacing: NdSpace.sm,
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              style: NdTextStyle.title.copyWith(color: p.text),
                            ),
                          ),
                          ?badge,
                          if (closable)
                            NdIconButton(
                              glyph: NdGlyph.close,
                              tooltip: '关闭',
                              size: NdButtonSize.sm,
                              onPressed: () => Navigator.of(context).pop(),
                            ),
                        ],
                      ),
                    ),
                    Divider(height: 1, color: p.border),
                    Flexible(
                      child: scrollable
                          ? SingleChildScrollView(
                              padding: const EdgeInsets.all(NdSpace.lg),
                              child: child,
                            )
                          : child,
                    ),
                    if (actions.isNotEmpty)
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: p.bgSubtle,
                          border: Border(top: BorderSide(color: p.border)),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: NdSpace.lg,
                            vertical: NdSpace.md,
                          ),
                          child: Wrap(
                            spacing: NdSpace.sm,
                            runSpacing: NdSpace.sm,
                            alignment: WrapAlignment.end,
                            children: actions,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
