import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../lan/session_tools.dart';
import '../lan/session_window.dart';
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'session_display_modes.dart';
import 'cascading_menu.dart';
import 'session_display_controller.dart';
import 'session_popovers.dart';

class FloatingControlMenu extends StatefulWidget {
  const FloatingControlMenu({
    super.key,
    this.controller,
    required this.session,
    required this.modes,
    required this.popovers,
    required this.surface,
    required this.displayBranch,
    required this.paused,
    required this.fullscreen,
    required this.onOpenChanged,
    required this.onToggleControl,
    required this.onFullscreen,
    required this.onKeys,
    required this.onImeChanged,
    required this.onEnd,
    this.onDockToWall,
  });
  final SessionDisplayController session;
  final NdMenuController? controller;
  final SessionDisplayModes modes;
  final SessionPopoverController popovers;
  static const anchorClearance = 28.0 + NdSpace.sm;
  final Widget surface, displayBranch;
  final bool paused, fullscreen;
  final ValueChanged<bool> onOpenChanged;
  final VoidCallback onToggleControl, onFullscreen, onEnd;
  final VoidCallback? onDockToWall;
  final ValueChanged<List<int>> onKeys;
  final ValueChanged<RemoteImeMode> onImeChanged;
  @override
  State<FloatingControlMenu> createState() => _FloatingControlMenuState();
}

class _FloatingControlMenuState extends State<FloatingControlMenu> {
  late final _root = widget.controller ?? NdMenuController();
  Offset _position = const Offset(NdSpace.md, NdSpace.md);
  static const _size = 28.0;
  static const _menuGap = NdSpace.sm;
  SessionDisplayController get session => widget.session;

  Offset _clamp(Offset value, Size size) => Offset(
    value.dx.clamp(0, math.max(0.0, size.width - _size)).toDouble(),
    value.dy.clamp(0, math.max(0.0, size.height - _size)).toDouble(),
  );

  void _notice(String text) {
    if (mounted) {
      NdToastOverlay.show(context, text);
    }
  }

  Widget _quick(NdGlyph glyph, String name, VoidCallback? action) =>
      NdIconButton(
        tooltip: name,
        size: NdButtonSize.sm,
        glyph: glyph,
        onPressed: action == null
            ? null
            : () {
                _root.close();
                action();
              },
      );

  List<Widget> _items() {
    final tools = SessionToolActions(context, session);
    final displays = session.info.displays;
    final index = displays.indexWhere((d) => d.id == session.info.selected);
    final canSwitch =
        session.displayAvailable &&
        !session.switchingDisplay &&
        !widget.modes.busy &&
        widget.modes.preview == null;
    final canInput =
        session.canControl &&
        !widget.modes.busy &&
        widget.modes.preview == null;
    final clipboard = session.allows(CollaborationCapability.clipboard);
    return [
      Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _quick(
            NdGlyph.desktop,
            '切换显示器 · ${index < 0 ? '—' : index + 1}/${displays.length}',
            displays.length > 1 && canSwitch
                ? () => session.selectDisplay(
                    displays[(index + 1) % displays.length].id,
                  )
                : null,
          ),
          _quick(
            session.volume == 0 ? NdGlyph.mute : NdGlyph.audio,
            '音量与静音',
            session.allows(CollaborationCapability.audio) ? tools.audio : null,
          ),
          _quick(NdGlyph.minimize, '最小化窗口', () async {
            if (!await SessionWindow.minimize()) _notice('无法最小化此窗口。');
          }),
          _quick(
            widget.fullscreen ? NdGlyph.fullscreenExit : NdGlyph.fullscreen,
            widget.fullscreen ? '退出全屏' : '切换全屏',
            widget.onFullscreen,
          ),
        ],
      ),
      menuDivider,
      NdSubmenu(
        '安全',
        [
          NdMenuItem(
            sessionLockOnDisconnectLabel,
            toggle: session.lockOnDisconnect ?? false,
            hint: tools.lockOnDisconnectHint,
            onPressed: tools.canSetLockOnDisconnect
                ? () => tools.setLockOnDisconnect(
                    !(session.lockOnDisconnect ?? false),
                  )
                : null,
          ),
          TapRegion(
            groupId: widget.popovers.tapGroup,
            child: NdMenuItem(
              '隐私与安全详情',
              glyph: NdGlyph.shield,
              onPressed: session.displayAvailable
                  ? widget.popovers.toggleSecurity
                  : null,
            ),
          ),
          TapRegion(
            groupId: widget.popovers.tapGroup,
            child: NdMenuItem(
              '网络诊断',
              glyph: NdGlyph.metrics,
              onPressed:
                  session.displayAvailable && session.collaboration != null
                  ? widget.popovers.toggleDiagnostics
                  : null,
            ),
          ),
        ],
        glyph: NdGlyph.shield,
        width: 280,
      ),
      NdSubmenu(
        '控制',
        [
          if (session.info.canInput)
            NdMenuItem(
              widget.paused ? '恢复控制' : '切换为只读',
              onPressed: session.displayAvailable
                  ? widget.onToggleControl
                  : null,
            )
          else
            NdMenuItem(
              '申请控制',
              onPressed:
                  session.displayAvailable && session.collaboration != null
                  ? tools.requestControl
                  : null,
            ),
          for (final (label, keys, hint) in sessionKeyCombinations)
            NdMenuItem(
              label,
              onPressed: canInput ? () => widget.onKeys(keys) : null,
              hint: hint,
            ),
          tools.imeMenu(widget.onImeChanged),
          NdMenuItem(
            '输入文本',
            onPressed: canInput && tools.canType ? tools.text : null,
          ),
          NdSubmenu('同步剪贴板', [
            NdMenuItem(
              '发送本机剪贴板文本',
              onPressed: clipboard ? () => tools.clipboard(send: true) : null,
            ),
            NdMenuItem(
              '取回远端剪贴板文本',
              onPressed: clipboard ? () => tools.clipboard(send: false) : null,
            ),
          ]),
          menuDivider,
          ...tools.powerItems(canInput: canInput),
        ],
        glyph: NdGlyph.mouse,
        width: 232,
      ),
      widget.displayBranch,
      NdMenuItem(
        '文件传输',
        glyph: NdGlyph.folder,
        onPressed: tools.hasFiles ? tools.files : null,
      ),
      NdMenuItem(
        '远程终端',
        glyph: NdGlyph.terminal,
        onPressed: tools.hasTerminal ? tools.terminal : null,
      ),
      NdMenuItem(
        '复制被控信息',
        glyph: NdGlyph.copy,
        onPressed: session.ready ? tools.copyRemoteInfo : null,
      ),
      if (widget.onDockToWall case final dock?)
        NdMenuItem('移入屏幕墙监看', glyph: NdGlyph.wall, onPressed: dock),
      NdMenuItem(
        '结束远控',
        glyph: NdGlyph.power,
        danger: true,
        onPressed: widget.onEnd,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, layout) {
      final size = layout.biggest;
      final offset = _clamp(_position, size);
      return Stack(
        fit: StackFit.expand,
        children: [
          widget.surface,
          Positioned(
            left: offset.dx,
            top: offset.dy,
            child: NdMenu(
              controller: _root,
              alignmentOffset: const Offset(0, _menuGap),
              onOpenChanged: widget.onOpenChanged,
              items: _items(),
              anchor: (menu) => GestureDetector(
                onPanStart: (_) {
                  _position = offset;
                  if (menu.isOpen) menu.close();
                },
                onPanUpdate: (e) => setState(
                  () => _position = _clamp(_position + e.delta, size),
                ),
                child: NdGlassChip(
                  label: '独立窗口悬浮控制菜单',
                  glyph: NdGlyph.adjustments,
                  iconOnly: true,
                  onPressed: () => menu.toggle(),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}
