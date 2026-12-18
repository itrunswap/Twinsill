import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../devices/device_identity.dart';
import '../theme/nd_theme.dart';
import 'nd_card.dart';
import 'nd_icons.dart';
import 'nd_input.dart';
import 'nd_segmented.dart';
import 'nd_tappable.dart';

int ndDeviceGridColumns(double width) => width >= 568
    ? 3
    : width >= 380
    ? 2
    : 1;

/// Double-click the device surface with a mouse. Wrap nested controls in
/// [shortcut] to exclude them even when disabled, without delaying their taps.
class NdDeviceActivation extends StatefulWidget {
  const NdDeviceActivation({
    super.key,
    required this.onActivate,
    required this.child,
  });

  final VoidCallback? onActivate;
  final Widget child;

  static Widget shortcut(Widget child) => Builder(
    builder: (context) => Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        // Hit testing visits this child before the enclosing device surface.
        context.findAncestorStateOfType<_NdDeviceActivationState>()?._excluded =
            event.pointer;
      },
      child: child,
    ),
  );

  @override
  State<NdDeviceActivation> createState() => _NdDeviceActivationState();
}

class _NdDeviceActivationState extends State<NdDeviceActivation> {
  int? _excluded;
  late final _doubleClick = DoubleTapGestureRecognizer(
    supportedDevices: const {PointerDeviceKind.mouse},
  )..onDoubleTap = () => widget.onActivate?.call();

  @override
  void dispose() {
    _doubleClick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerDown: (event) {
      if (event.pointer != _excluded && widget.onActivate != null) {
        _doubleClick.addPointer(event);
      }
    },
    child: widget.child,
  );
}

class NdViewModeToggle extends StatelessWidget {
  const NdViewModeToggle({
    super.key,
    required this.listView,
    required this.onChanged,
    this.keyPrefix = 'device-view',
  });

  final bool listView;
  final ValueChanged<bool>? onChanged;
  final String keyPrefix;

  @override
  Widget build(BuildContext context) {
    final grid = '$keyPrefix-grid';
    final list = '$keyPrefix-list';
    return NdSegmented<String>(
      value: listView ? list : grid,
      options: {grid: '卡片视图', list: '列表视图'},
      onChanged: onChanged == null ? null : (view) => onChanged!(view == list),
      optionBuilder: (view, label) {
        final active = listView == (view == list);
        return Tooltip(
          message: label,
          child: NdIcon(
            view == grid ? NdGlyph.grid : NdGlyph.list,
            size: 15,
            color: active ? context.nd.accentText : context.nd.textSecondary,
            filled: active,
          ),
        );
      },
    );
  }
}

class NdDeviceCollectionToolbar extends StatelessWidget {
  const NdDeviceCollectionToolbar({
    super.key,
    required this.filters,
    this.search,
    this.viewMode,
  });

  final List<Widget> filters;
  final NdSearchInput? search;
  final NdViewModeToggle? viewMode;

  @override
  Widget build(BuildContext context) {
    final pills = Wrap(
      spacing: NdSpace.xs,
      runSpacing: NdSpace.xs,
      children: filters,
    );
    if (search == null && viewMode == null) return pills;
    return LayoutBuilder(
      builder: (context, size) {
        final width = size.maxWidth;
        final fontSize = NdTextStyle.label.fontSize!;
        final scale =
            MediaQuery.textScalerOf(context).scale(fontSize) / fontSize;
        // Reserve the search controls' width before scaling the space for filters.
        final stacked = width < 260 + 300 * scale.clamp(1.0, 2.0);
        final tools = width < 220
            ? Wrap(
                spacing: NdSpace.sm,
                runSpacing: NdSpace.sm,
                children: [?search, ?viewMode],
              )
            : Row(
                spacing: NdSpace.sm,
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (search case final field?) Expanded(child: field),
                  ?viewMode,
                ],
              );
        if (stacked) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: NdSpace.sm,
            children: [pills, tools],
          );
        }
        return Row(
          spacing: NdSpace.sm,
          children: [
            Expanded(child: pills),
            SizedBox(width: viewMode == null ? 190 : 260, child: tools),
          ],
        );
      },
    );
  }
}

/// In a scrolling page use [nested] so the page owns scrolling and focus reveal.
class NdDeviceCollection extends StatelessWidget {
  const NdDeviceCollection({
    super.key,
    required this.listView,
    required this.itemCount,
    required this.itemBuilder,
    this.nested = false,
    this.empty = const SizedBox.shrink(),
  });

  final bool listView, nested;
  final int itemCount;
  final Widget Function(BuildContext context, int index, bool listView)
  itemBuilder;
  final Widget empty;

  @override
  Widget build(BuildContext context) {
    if (itemCount == 0) return empty;
    if (listView) {
      return Align(
        alignment: Alignment.topCenter,
        child: NdCard(
          padding: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: ListView.separated(
            primary: false,
            shrinkWrap: true,
            physics: nested ? const NeverScrollableScrollPhysics() : null,
            padding: EdgeInsets.zero,
            itemCount: itemCount,
            itemBuilder: (context, index) => itemBuilder(context, index, true),
            separatorBuilder: (context, _) =>
                Divider(color: context.nd.border, height: 1, thickness: 1),
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, size) {
        final columns = ndDeviceGridColumns(size.maxWidth);
        final rows = (itemCount + columns - 1) ~/ columns;
        Widget row(BuildContext context, int index) => Row(
          spacing: NdSpace.sm,
          children: [
            for (var i = index * columns; i < (index + 1) * columns; i++)
              Expanded(
                child: i < itemCount
                    ? itemBuilder(context, i, false)
                    : const SizedBox.shrink(),
              ),
          ],
        );
        if (nested) {
          return Column(
            spacing: NdSpace.sm,
            children: [for (var i = 0; i < rows; i++) row(context, i)],
          );
        }
        return ListView.separated(
          primary: false,
          padding: const EdgeInsets.all(2),
          itemCount: rows,
          itemBuilder: row,
          separatorBuilder: (_, _) => const SizedBox(height: NdSpace.sm),
        );
      },
    );
  }
}

class NdDeviceListRow extends StatelessWidget {
  const NdDeviceListRow({
    super.key,
    required this.display,
    required this.online,
    required this.subtitle,
    this.leading,
    this.badges = const [],
    this.actions,
    this.selected = false,
    this.muted = false,
    this.onPressed,
  });

  final DeviceDisplayInfo display;
  final bool online, selected, muted;
  final String subtitle;
  final Widget? leading, actions;
  final List<Widget> badges;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => NdTappable(
    onPressed: onPressed,
    selected: selected,
    builder: (context, states) {
      final p = context.nd;
      final hover = states.contains(WidgetState.hovered);
      final focused = states.contains(WidgetState.focused);
      final fill = selected
          ? Color.alphaBlend(p.bgActive, p.bgCard)
          : hover
          ? Color.alphaBlend(p.bgHover, p.bgCard)
          : p.bgCard;
      final title = Tooltip(
        message: display.title,
        child: Text(
          display.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: NdTextStyle.button,
        ),
      );
      final info = Opacity(
        opacity: muted ? .78 : 1,
        child: Row(
          spacing: NdSpace.md,
          children: [
            ?leading,
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 30,
                  height: 30,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: online ? p.accentSoft : p.bgSubtle,
                    borderRadius: BorderRadius.circular(NdRadius.md),
                  ),
                  child: NdIcon(
                    deviceOsGlyph(display.os, lan: display.isLan),
                    size: 15,
                    color: online ? p.accentText : p.iconMuted,
                  ),
                ),
                Positioned(
                  right: -1,
                  bottom: -1,
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: fill, width: 1.5),
                      color: online ? p.green : p.iconMuted,
                    ),
                  ),
                ),
              ],
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2,
                children: [
                  if (badges.isEmpty)
                    title
                  else
                    Wrap(
                      spacing: NdSpace.xs,
                      runSpacing: NdSpace.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [title, ...badges],
                    ),
                  Tooltip(
                    message: subtitle,
                    child: Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyle.caption
                          .merge(
                            display.hasName
                                ? NdTextStyle.mono
                                : NdTextStyle.tnum,
                          )
                          .copyWith(color: p.textSecondary),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
      return Container(
        padding: const EdgeInsets.symmetric(
          horizontal: NdSpace.md,
          vertical: NdSpace.sm,
        ),
        decoration: BoxDecoration(
          color: fill,
          border: Border.all(
            color: focused ? p.borderFocus : NexDeskPalette.clear,
          ),
          boxShadow: [p.keyboardFocusShadow(focused)],
        ),
        child: LayoutBuilder(
          builder: (context, size) {
            final trailing = actions;
            if (trailing == null) return info;
            if (size.maxWidth < 260) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: NdSpace.xs,
                children: [info, trailing],
              );
            }
            return Row(
              spacing: NdSpace.xs,
              children: [
                Expanded(child: info),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: size.maxWidth * .55),
                  child: trailing,
                ),
              ],
            );
          },
        ),
      );
    },
  );
}

class NdQuickConnectCapsule extends StatelessWidget {
  const NdQuickConnectCapsule({
    super.key,
    required this.onControl,
    required this.onFiles,
    this.compact = false,
    this.returnToSession = false,
  });

  final VoidCallback? onControl, onFiles;
  final bool compact, returnToSession;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final controlLabel = returnToSession ? '返回会话' : '远程控制';
    Widget segment(bool control) {
      final action = control ? onControl : onFiles;
      final enabled = action != null;
      return Tooltip(
        message: control ? controlLabel : '文件传输',
        excludeFromSemantics: true,
        child: NdTappable(
          semanticLabel: control ? controlLabel : '文件',
          onPressed: action,
          builder: (context, states) {
            final highlighted =
                enabled &&
                (states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.focused));
            final foreground = !enabled
                ? p.textMuted
                : highlighted && control
                ? p.accentFg
                : control || highlighted
                ? p.accentText
                : p.textSecondary;
            return Container(
              constraints: const BoxConstraints(minHeight: 27),
              padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 8),
              color: highlighted && control
                  ? p.accent
                  : highlighted || control && enabled
                  ? p.accentSoft
                  : p.bgSubtle,
              alignment: Alignment.center,
              child: ExcludeSemantics(
                child: control
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 3,
                        children: [
                          NdIcon(
                            NdGlyph.play,
                            size: 12,
                            filled: true,
                            color: foreground,
                          ),
                          Text(
                            returnToSession ? '返回' : '远控',
                            style: NdTextStyle.tableHeader.copyWith(
                              color: foreground,
                            ),
                          ),
                        ],
                      )
                    : NdIcon(NdGlyph.folder, size: 14, color: foreground),
              ),
            );
          },
        ),
      );
    }

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p.bgSubtle,
        borderRadius: BorderRadius.circular(NdRadius.md),
        border: Border.all(color: p.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          segment(true),
          SizedBox(
            width: 1,
            height: 15,
            child: ColoredBox(color: p.borderStrong),
          ),
          segment(false),
        ],
      ),
    );
  }
}
