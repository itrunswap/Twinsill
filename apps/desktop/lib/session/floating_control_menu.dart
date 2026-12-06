import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../lan/session_tools.dart';
import '../lan/session_window.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'session_display_modes.dart';
import 'cascading_menu.dart';
import 'session_display_controller.dart';
import 'session_control_bar.dart';

class FloatingControlMenu extends StatefulWidget {
  const FloatingControlMenu({
    super.key,
    required this.session,
    required this.modes,
    required this.surface,
    required this.displayBranch,
    required this.paused,
    required this.fullscreen,
    required this.onOpenChanged,
    required this.onToggleControl,
    required this.onFullscreen,
    required this.onKeys,
    required this.onEnd,
    this.onDockToWall,
    this.onSwitchToTopBar,
  });
  final SessionDisplayController session;
  final SessionDisplayModes modes;
  final Widget surface, displayBranch;
  final bool paused, fullscreen;
  final ValueChanged<bool> onOpenChanged;
  final VoidCallback onToggleControl, onFullscreen, onEnd;
  final VoidCallback? onDockToWall, onSwitchToTopBar;
  final ValueChanged<List<int>> onKeys;
  @override
  State<FloatingControlMenu> createState() => _FloatingControlMenuState();
}

class _FloatingControlMenuState extends State<FloatingControlMenu> {
  final _root = NdMenuController();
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
      NdSubmenu('控制', [
        NdMenuItem(
          widget.paused ? '恢复控制' : '切换为只读',
          onPressed: session.displayAvailable && session.info.canInput
              ? widget.onToggleControl
              : null,
        ),
        if (!session.info.canInput)
          NdMenuItem(
            '申请控制',
            onPressed: session.displayAvailable && session.collaboration != null
                ? tools.requestControl
                : null,
          ),
        for (final (label, keys, hint) in sessionKeyCombinations)
          NdMenuItem(
            label,
            onPressed: canInput ? () => widget.onKeys(keys) : null,
            hint: hint,
          ),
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
      ], glyph: NdGlyph.mouse),
      widget.displayBranch,
      NdMenuItem(
        '远程终端',
        glyph: NdGlyph.terminal,
        onPressed: tools.hasTerminal ? tools.terminal : null,
      ),
      NdMenuItem(
        '文件传输',
        glyph: NdGlyph.folder,
        onPressed: tools.hasFiles ? tools.files : null,
      ),
      NdMenuItem(
        '复制被控信息',
        glyph: NdGlyph.copy,
        onPressed: session.ready ? tools.copyRemoteInfo : null,
      ),
      NdMenuItem(
        '连接与媒体统计',
        glyph: NdGlyph.metrics,
        onPressed: session.displayAvailable && session.collaboration != null
            ? tools.diagnostics
            : null,
      ),
      menuDivider,
      if (widget.onSwitchToTopBar case final show?)
        NdMenuItem(
          widget.fullscreen ? '退出全屏后显示顶部控制栏' : '显示顶部控制栏',
          glyph: NdGlyph.desktop,
          onPressed: show,
        ),
      if (widget.onDockToWall case final dock?)
        NdMenuItem('收回屏幕墙', glyph: NdGlyph.wall, onPressed: dock),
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
