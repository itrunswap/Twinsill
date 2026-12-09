import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';

class NdPopoverSurface extends StatelessWidget {
  const NdPopoverSurface({
    super.key,
    required this.progress,
    required this.child,
    this.surfaceKey,
    this.radius = NdRadius.md,
    this.alignment = Alignment.topLeft,
    this.enterOffset = Offset.zero,
    this.frosted = false,
  });

  final Animation<double> progress;
  final Widget child;
  final Key? surfaceKey;
  final double radius;
  final Alignment alignment;
  final Offset enterOffset;
  final bool frosted;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final panel = ScaleTransition(
      scale: Tween(begin: .97, end: 1.0).animate(progress),
      alignment: alignment,
      child: DecoratedBox(
        key: surfaceKey,
        decoration: BoxDecoration(
          color: frosted ? null : p.bgElevated,
          border: Border.all(
            color: frosted ? NexDeskPalette.glassBorder : p.borderStrong,
          ),
          borderRadius: BorderRadius.circular(radius),
          boxShadow: p.elevation,
        ),
        child: Padding(
          padding: const EdgeInsets.all(NexDeskPalette.line),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(radius - NexDeskPalette.line),
            child: frosted
                ? BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                    child: ColoredBox(
                      color: NexDeskPalette.glassPanelBackground,
                      child: child,
                    ),
                  )
                : child,
          ),
        ),
      ),
    );
    return FadeTransition(
      opacity: progress,
      child: enterOffset == Offset.zero
          ? panel
          : SlideTransition(
              position: Tween(
                begin: enterOffset,
                end: Offset.zero,
              ).animate(progress),
              child: panel,
            ),
    );
  }
}

/// Keeps a nested overlay inside its ancestor popovers' outside-click regions.
class NdPopoverRegion extends StatelessWidget {
  const NdPopoverRegion({
    super.key,
    required this.groupId,
    required this.child,
  });

  final Object groupId;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ancestors =
        context.dependOnInheritedWidgetOfExactType<_PopoverGroups>()?.groups ??
        const <Object>{};
    final groups = {...ancestors, groupId};
    Widget panel = _PopoverGroups(groups: groups, child: child);
    for (final group in groups) {
      panel = TapRegion(groupId: group, child: panel);
    }
    return panel;
  }
}

class _PopoverGroups extends InheritedWidget {
  const _PopoverGroups({required this.groups, required super.child});

  final Set<Object> groups;

  @override
  bool updateShouldNotify(_PopoverGroups oldWidget) =>
      groups.length != oldWidget.groups.length ||
      !groups.containsAll(oldWidget.groups);
}
