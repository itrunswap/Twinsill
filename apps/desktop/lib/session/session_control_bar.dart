import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../lan/session_tools.dart';
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'cascading_menu.dart';
import 'session_display_controller.dart';
import 'session_display_modes.dart';
import 'session_popovers.dart';
import 'session_volume_menu.dart';

class SessionControlBar extends StatelessWidget {
  const SessionControlBar({
    super.key,
    required this.session,
    required this.modes,
    required this.popovers,
    required this.label,
    required this.displayActions,
    required this.paused,
    required this.fullscreen,
    required this.onMenuChanged,
    required this.onToggleControl,
    required this.onKeys,
    required this.onImeChanged,
    required this.onFullscreen,
    required this.onEnd,
    this.onBack,
    this.onFiles,
    this.onPopOut,
    this.sync,
    this.syncEnabled,
  });

  final SessionDisplayController session;
  final SessionDisplayModes modes;
  final SessionPopoverController popovers;
  final String label;
  final List<Widget> displayActions;
  final bool paused, fullscreen;
  final ValueChanged<bool> onMenuChanged;
  final ValueChanged<List<int>> onKeys;
  final ValueChanged<RemoteImeMode> onImeChanged;
  final VoidCallback onToggleControl, onFullscreen;
  final VoidCallback? onEnd, onBack, onFiles, onPopOut;
  final Widget Function(bool compact)? sync;
  final bool Function()? syncEnabled;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final tools = SessionToolActions(
      context,
      session,
      syncEnabled: syncEnabled,
    );
    final displays = session.info.displays;
    final available = session.displayAvailable;
    final previewing = modes.busy || modes.preview != null;
    final canInspect = available && session.collaboration != null;
    final canInput = session.canControl && !previewing;
    final clipboard =
        available && session.allows(CollaborationCapability.clipboard);
    final canSwitch =
        available &&
        !previewing &&
        !session.switchingDisplay &&
        displays.length > 1;
    final route = switch (session.info.route) {
      'relay' => '中继',
      'direct' => '直连',
      _ when session.ready && session.launch.origin == null => '局域网',
      _ when session.ready => '已连接',
      _ => '连接中',
    };
    return Material(
      color: p.bgSidebar,
      shape: Border(bottom: BorderSide(color: p.border)),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 980;
          final focused = onBack != null;
          final split = focused && constraints.maxWidth < 776;
          final leading = Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: NdSpace.sm,
            children: [
              if (onBack case final back?)
                _action(
                  compact: compact,
                  glyph: NdGlyph.back,
                  label: '返回',
                  onPressed: back,
                ),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: compact ? 104 : 156),
                child: Tooltip(
                  message: label,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyle.heading.copyWith(color: p.text),
                  ),
                ),
              ),
              SizedBox(
                width: 52,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: NdBadge(route, tone: NdBadgeTone.blue),
                ),
              ),
            ],
          );
          final display = SizedBox(
            key: const ValueKey('session-display-controls'),
            width: split ? double.infinity : null,
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: NdSpace.xs,
              runSpacing: NdSpace.xs,
              children: [
                ...displayActions,
                TapRegion(
                  groupId: popovers.tapGroup,
                  child: Tooltip(
                    message: '连接与媒体统计',
                    child: SizedBox(
                      key: const ValueKey('session-media-button'),
                      width: 122,
                      child: Builder(
                        builder: (anchor) => NdButton(
                          onPressed: canInspect
                              ? () => popovers.toggleDiagnostics(
                                  anchor: SessionPopoverController.anchorOf(
                                    anchor,
                                  ),
                                )
                              : null,
                          size: NdButtonSize.sm,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          expand: true,
                          child: Row(
                            spacing: NdSpace.xs,
                            children: [
                              NdStatusDot(
                                color: session.ready ? p.green : p.iconMuted,
                              ),
                              Expanded(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    session.timing,
                                    style: NdTextStyle.caption.merge(
                                      NdTextStyle.tnum,
                                    ),
                                    maxLines: 1,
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
                TapRegion(
                  groupId: popovers.tapGroup,
                  child: Builder(
                    builder: (anchor) => NdIconButton(
                      tooltip: '隐私与安全',
                      glyph: NdGlyph.shield,
                      size: NdButtonSize.sm,
                      onPressed: available
                          ? () => popovers.toggleSecurity(
                              anchor: SessionPopoverController.anchorOf(anchor),
                            )
                          : null,
                    ),
                  ),
                ),
                SessionVolumeMenu(
                  session: session,
                  onOpenChanged: onMenuChanged,
                ),
                NdMenu(
                  width: 200,
                  onOpenChanged: onMenuChanged,
                  anchor: (menu) => NdIconButton(
                    tooltip: '切换显示器',
                    glyph: NdGlyph.desktop,
                    size: NdButtonSize.sm,
                    onPressed: canSwitch ? menu.toggle : null,
                  ),
                  items: [
                    for (final display in displays)
                      NdMenuItem(
                        display.label,
                        selected: display.id == session.info.selected,
                        onPressed: canSwitch
                            ? () => session.selectDisplay(display.id)
                            : null,
                      ),
                  ],
                ),
                NdIconButton(
                  tooltip: '远程终端',
                  glyph: NdGlyph.terminal,
                  size: NdButtonSize.sm,
                  onPressed: tools.hasTerminal ? tools.terminal : null,
                ),
                NdIconButton(
                  tooltip: !session.info.canInput && canInspect
                      ? '申请控制'
                      : paused
                      ? '恢复控制'
                      : '仅观看',
                  glyph: paused || !session.info.canInput
                      ? NdGlyph.eye
                      : NdGlyph.mouse,
                  size: NdButtonSize.sm,
                  active: paused,
                  onPressed: available && session.info.canInput
                      ? onToggleControl
                      : canInspect
                      ? tools.requestControl
                      : null,
                ),
                NdMenu(
                  width: 200,
                  onOpenChanged: onMenuChanged,
                  anchor: (menu) => NdIconButton(
                    tooltip: '更多工具',
                    glyph: NdGlyph.more,
                    size: NdButtonSize.sm,
                    onPressed: available ? menu.toggle : null,
                  ),
                  items: [
                    tools.imeMenu(onImeChanged),
                    NdMenuItem(
                      '发送文本',
                      glyph: NdGlyph.text,
                      onPressed: canInput && tools.canType ? tools.text : null,
                    ),
                    NdSubmenu('同步剪贴板', [
                      NdMenuItem(
                        '发送本机剪贴板文本',
                        onPressed: clipboard
                            ? () => tools.clipboard(send: true)
                            : null,
                      ),
                      NdMenuItem(
                        '取回远端剪贴板文本',
                        onPressed: clipboard
                            ? () => tools.clipboard(send: false)
                            : null,
                      ),
                    ], glyph: NdGlyph.paste),
                    for (final (label, keys, hint) in sessionKeyCombinations)
                      NdMenuItem(
                        label,
                        glyph: NdGlyph.keyboard,
                        hint: hint,
                        onPressed: canInput ? () => onKeys(keys) : null,
                      ),
                    NdMenuItem(
                      '复制被控信息',
                      glyph: NdGlyph.copy,
                      onPressed: session.ready ? tools.copyRemoteInfo : null,
                    ),
                    menuDivider,
                    ...tools.powerItems(canInput: canInput),
                    menuDivider,
                    TapRegion(
                      groupId: popovers.tapGroup,
                      child: NdMenuItem(
                        '连接与媒体统计',
                        glyph: NdGlyph.metrics,
                        onPressed: canInspect
                            ? popovers.toggleDiagnostics
                            : null,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
          final trailing = Wrap(
            key: const ValueKey('session-window-actions'),
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: NdSpace.xs,
            runSpacing: NdSpace.xs,
            children: [
              if (sync case final buildSync?) buildSync(compact),
              _action(
                compact: compact,
                glyph: NdGlyph.folder,
                label: '传文件',
                onPressed: tools.hasFiles ? onFiles ?? tools.files : null,
              ),
              NdIconButton(
                tooltip: fullscreen ? '退出全屏' : '全屏',
                glyph: fullscreen ? NdGlyph.fullscreenExit : NdGlyph.fullscreen,
                size: NdButtonSize.sm,
                onPressed: onFullscreen,
              ),
              if (onBack != null)
                NdIconButton(
                  tooltip: '弹出独立窗口',
                  glyph: NdGlyph.external,
                  size: NdButtonSize.sm,
                  onPressed: available && !previewing ? onPopOut : null,
                ),
              NdIconButton(
                tooltip: '断开连接',
                glyph: NdGlyph.linkOff,
                variant: NdButtonVariant.danger,
                size: NdButtonSize.sm,
                onPressed: onEnd,
              ),
            ],
          );
          if (focused) {
            // At half-screen widths keep the window actions alongside the
            // identity and give the display controls their own line.
            return Padding(
              padding: const EdgeInsets.all(NdSpace.sm),
              child: SizedBox(
                width: double.infinity,
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: NdSpace.md,
                  runSpacing: NdSpace.xs,
                  children: [
                    leading,
                    if (split) trailing,
                    display,
                    if (!split) trailing,
                  ],
                ),
              ),
            );
          }
          return SizedBox(
            height: 44,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: NdSpace.sm),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: (constraints.maxWidth - 2 * NdSpace.sm).clamp(
                    0.0,
                    double.infinity,
                  ),
                ),
                child: Row(
                  spacing: NdSpace.md,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [leading, display, trailing],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _action({
    required bool compact,
    required NdGlyph glyph,
    required String label,
    required VoidCallback? onPressed,
  }) => compact
      ? NdIconButton(
          tooltip: label,
          glyph: glyph,
          size: NdButtonSize.sm,
          onPressed: onPressed,
        )
      : NdButton(
          glyph: glyph,
          size: NdButtonSize.sm,
          onPressed: onPressed,
          child: Text(label),
        );
}
