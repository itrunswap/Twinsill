import 'package:flutter/material.dart';

import '../connection/device_id.dart';
import 'components/nd_components.dart';
import 'brand.dart';
import 'theme/nd_theme.dart';

enum WorkspaceDestination {
  assist('远程协助', NdGlyph.link),
  wall('屏幕墙', NdGlyph.wall),
  devices('设备', NdGlyph.desktop),
  transfer('文件中心', NdGlyph.transfer),
  settings('设置', NdGlyph.settings),
  feedback('诊断与反馈', NdGlyph.feedback);

  const WorkspaceDestination(this.label, this.glyph);
  final String label;
  final NdGlyph glyph;
}

class WorkspaceSidebar extends StatelessWidget {
  static const wideWidth = 224.0;
  static const compactWidth = 64.0;

  const WorkspaceSidebar({
    super.key,
    required this.destination,
    required this.onSelect,
    required this.onCommands,
    required this.compact,
    required this.online,
    required this.status,
    required this.sessions,
    required this.onlineDevices,
    required this.transfers,
    required this.receiverEnabled,
    required this.onReceiverChanged,
    this.identity,
    this.version,
    this.accountCard,
  });

  final WorkspaceDestination destination;
  final ValueChanged<WorkspaceDestination> onSelect;
  final VoidCallback onCommands;
  final bool compact, online, receiverEnabled;
  final String status;
  final int sessions, onlineDevices, transfers;
  final String? identity, version;
  final Widget? accountCard;
  final ValueChanged<bool>? onReceiverChanged;

  static String commandKey(TargetPlatform platform) =>
      platform == TargetPlatform.macOS ? '⌘K' : 'Ctrl+K';

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final receiverLabel = identity;
    return Container(
      width: compact ? compactWidth : wideWidth,
      padding: const EdgeInsets.all(NdSpace.sm),
      decoration: BoxDecoration(
        color: p.bgSidebar,
        border: Border(right: BorderSide(color: p.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.all(compact ? NdSpace.xs : NdSpace.sm),
            child: Row(
              spacing: NdSpace.sm,
              children: [
                const TwinsillMark(),
                if (!compact) ...[
                  Expanded(
                    child: Text(
                      twinsillDisplayName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyle.heading.copyWith(color: p.text),
                    ),
                  ),
                  if (version case final version?)
                    Flexible(
                      child: NdBadge(
                        version.startsWith('v') ? version : 'v$version',
                        mono: true,
                      ),
                    ),
                ],
              ],
            ),
          ),
          const SizedBox(height: NdSpace.xs),
          if (accountCard != null) ...[
            accountCard!,
            const SizedBox(height: NdSpace.sm),
          ],
          _commandButton(context),
          const SizedBox(height: NdSpace.md),
          Expanded(
            child: ListView.separated(
              padding: EdgeInsets.zero,
              itemCount: WorkspaceDestination.values.length,
              itemBuilder: (_, index) =>
                  _navigation(WorkspaceDestination.values[index]),
              separatorBuilder: (_, _) => const SizedBox(height: NdSpace.xs),
            ),
          ),
          const SizedBox(height: NdSpace.sm),
          const Divider(height: 1),
          Tooltip(
            message: status,
            child: Padding(
              padding: EdgeInsets.all(compact ? NdSpace.xs : NdSpace.sm),
              child: compact
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: NdSpace.xs,
                      children: [
                        NdStatusDot(
                          color: online ? p.green : p.textMuted,
                          pulse: online,
                        ),
                        _receiverSwitch(),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      spacing: NdSpace.xs,
                      children: [
                        Row(
                          spacing: NdSpace.sm,
                          children: [
                            NdStatusDot(
                              color: online ? p.green : p.textMuted,
                              pulse: online,
                            ),
                            Expanded(
                              child: Text(
                                '本机可被控',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: NdTextStyle.label.copyWith(
                                  color: p.text,
                                ),
                              ),
                            ),
                            _receiverSwitch(),
                          ],
                        ),
                        Text(
                          receiverLabel == null
                              ? status
                              : formatDeviceId(receiverLabel),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyle.caption
                              .merge(NdTextStyle.tnum)
                              .copyWith(color: p.textSecondary),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _commandButton(BuildContext context) {
    final p = context.nd;
    final shortcut = commandKey(Theme.of(context).platform);
    final tooltip = '搜索与命令（$shortcut）';
    const key = ValueKey('workspace-commands');
    if (compact) {
      return Center(
        child: NdIconButton(
          key: key,
          glyph: NdGlyph.search,
          size: NdButtonSize.lg,
          variant: NdButtonVariant.secondary,
          tooltip: tooltip,
          onPressed: onCommands,
        ),
      );
    }
    return Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: NdButton(
        key: key,
        variant: NdButtonVariant.secondary,
        size: NdButtonSize.lg,
        padding: const EdgeInsets.symmetric(
          horizontal: NdSpace.sm,
          vertical: NdSpace.xs,
        ),
        expand: true,
        onPressed: onCommands,
        child: Row(
          spacing: NdSpace.sm,
          children: [
            NdIcon(NdGlyph.search, size: NdSpace.lg, color: p.accentText),
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: NdSpace.sm,
                runSpacing: NdSpace.xs,
                children: [
                  const Text(
                    '搜索与命令',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Container(
                    key: const ValueKey('workspace-commands-shortcut'),
                    decoration: BoxDecoration(
                      color: p.accentSoft,
                      border: Border.all(color: p.borderStrong),
                      borderRadius: BorderRadius.circular(NdRadius.xs),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: NdSpace.xs,
                      vertical: NdSpace.xs / 2,
                    ),
                    child: Text(
                      shortcut,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyle.caption.copyWith(
                        color: p.text,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  NdSwitch _receiverSwitch() => NdSwitch(
    key: const ValueKey('workspace-receiver'),
    value: receiverEnabled,
    label: '本机可被控',
    onChanged: onReceiverChanged,
  );

  Widget _navigation(WorkspaceDestination item) {
    final active = item == destination;
    final count = switch (item) {
      WorkspaceDestination.wall => sessions,
      WorkspaceDestination.devices => onlineDevices,
      WorkspaceDestination.transfer => transfers,
      _ => null,
    };
    final childKey = ValueKey('workspace-nav-${item.name}');
    if (compact) {
      final button = NdIconButton(
        key: childKey,
        glyph: item.glyph,
        variant: NdButtonVariant.navigation,
        tooltip: count == null || count == 0
            ? item.label
            : '${item.label} $count',
        active: active,
        onPressed: () => onSelect(item),
      );
      if (item != WorkspaceDestination.wall || sessions == 0) {
        return Center(child: button);
      }
      return Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          button,
          PositionedDirectional(
            top: -2,
            end: -4,
            child: IgnorePointer(
              child: Transform.scale(
                scale: .8,
                alignment: Alignment.topRight,
                child: NdBadge('$sessions', mono: true, tone: NdBadgeTone.blue),
              ),
            ),
          ),
        ],
      );
    }
    return NdButton(
      key: childKey,
      variant: NdButtonVariant.navigation,
      glyph: item.glyph,
      expand: true,
      active: active,
      onPressed: () => onSelect(item),
      trailing: count == null || count == 0
          ? null
          : NdBadge('$count', mono: true),
      child: Text(item.label, overflow: TextOverflow.ellipsis),
    );
  }
}
