import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/native_desktop.dart';
import '../lan/remote_surface.dart';
import '../lan/session_status.dart';
import '../lan/session_tools.dart';
import '../session/session_control_bar.dart';
import '../session/session_clipboard.dart';
import '../session/session_display_controller.dart';
import '../session/display_preview_bar.dart';
import '../session/session_display_menu.dart';
import '../session/session_file_overlay.dart';
import '../session/session_popovers.dart';
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'sync_popover.dart';
import 'wall_controller.dart';
import 'wall_session.dart';
import 'wall_session_actions.dart';

class FocusSessionView extends StatefulWidget {
  const FocusSessionView({
    super.key,
    required this.wall,
    required this.session,
  });
  final WallController wall;
  final WallSession session;

  @override
  State<FocusSessionView> createState() => _FocusSessionViewState();
}

class _FocusSessionViewState extends State<FocusSessionView> {
  final _focus = FocusNode(debugLabel: 'focused remote desktop');
  late final _popovers = SessionPopoverController(
    focusRemote: _requestRemoteFocus,
  );
  late final _modes = session.displayModes;
  late final _updates = Listenable.merge([session, _modes, widget.wall]);
  final _shortcuts = <PhysicalKeyboardKey>{};
  WallSession get session => widget.session;
  String? _checkedDisplay;
  bool _menuOpen = false;
  bool _fullscreen = false, _switchingWindowMode = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_surfaceFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _requestRemoteFocus());
    _updates.addListener(_refreshLocalMode);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _refreshLocalMode();
      if (session.fullscreen) unawaited(_fullScreen(true, remember: false));
    });
  }

  void _refreshLocalMode() {
    final display = session.info.selected;
    if (!_modes.supported ||
        _modes.busy ||
        _modes.preview != null ||
        _checkedDisplay == display) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_modes.supported ||
          _modes.busy ||
          _modes.preview != null ||
          _checkedDisplay == session.info.selected) {
        return;
      }
      _checkedDisplay = session.info.selected;
      unawaited(_modes.load(autoMatch: View.of(context).display.size));
    });
  }

  void _requestRemoteFocus() {
    if (mounted && !_menuOpen && ModalRoute.isCurrentOf(context) != false) {
      _focus.requestFocus();
    }
  }

  void _surfaceFocusChanged() {
    if (!_focus.hasFocus) _shortcuts.clear();
  }

  void _release() {
    _shortcuts.clear();
    widget.wall.sendInput(session.viewer, DesktopAction.release);
  }

  void _menuVisibilityChanged(bool open) {
    _release();
    if (mounted) setState(() => _menuOpen = open);
  }

  bool _syncEnabled() => widget.wall.syncEnabled;

  void _changeIme(RemoteImeMode mode) {
    if (widget.wall.syncEnabled) return;
    if (mode == RemoteImeMode.local && !session.canLocalIme) return;
    _release();
    setState(() => session.imeModeOverride = mode);
    _requestRemoteFocus();
  }

  void _back() {
    _release();
    widget.wall.back();
  }

  void _toggleControl() {
    if (!session.controlAvailable || !session.info.canInput) return;
    if (session.controlPaused && (_modes.busy || _modes.preview != null)) {
      return;
    }
    _release();
    session.toggleControl();
    if (session.canControl) _requestRemoteFocus();
  }

  Future<void> _fullScreen(bool value, {bool remember = true}) async {
    if (_switchingWindowMode) return;
    _switchingWindowMode = true;
    _release();
    final renderer = session.native.preview;
    try {
      await renderer.setFullscreen(value);
      if (mounted) {
        setState(() => _fullscreen = value);
        widget.wall.setFullscreen(value);
        if (remember) {
          session.fullscreen = value;
          session.remember();
        }
      } else if (value) {
        await renderer.setFullscreen(false);
      }
    } on PlatformException {
      if (mounted) _notice('无法切换全屏。');
    } on MissingPluginException {
      if (mounted) _notice('当前构建缺少全屏支持。');
    } finally {
      _switchingWindowMode = false;
    }
  }

  void _notice(String issue) => NdToastOverlay.show(context, issue);

  bool _shortcut(KeyEvent event) {
    if (_menuOpen || ModalRoute.isCurrentOf(context) == false) return false;
    if (_popovers.handleEscape(event)) {
      if (event is KeyDownEvent) _release();
      return true;
    }
    if (event is KeyUpEvent) return _shortcuts.remove(event.physicalKey);
    if (event is! KeyDownEvent) return _shortcuts.contains(event.physicalKey);
    // A key released while another view had focus can arrive as a fresh down.
    _shortcuts.remove(event.physicalKey);
    final modifiers = SessionHotkey.activeModifiers();
    if (session.preferences.ignoresShortcut(event.logicalKey, modifiers)) {
      return false;
    }
    for (final action in const [
      SessionShortcut.wall,
      SessionShortcut.fullscreen,
      SessionShortcut.windowsSecurity,
      SessionShortcut.nextDisplay,
      SessionShortcut.synchronize,
    ]) {
      final binding = session.preferences.shortcut(action);
      if (binding.modifiers != modifiers ||
          binding.key != event.logicalKey.keyId) {
        continue;
      }
      widget.wall.sendInput(session.viewer, DesktopAction.release);
      switch (action) {
        case SessionShortcut.wall:
          _back();
        case SessionShortcut.fullscreen:
          unawaited(_fullScreen(!_fullscreen));
        case SessionShortcut.windowsSecurity:
          _sendKeys(windowsSecurityKeys);
        case SessionShortcut.nextDisplay:
          final displays = session.info.displays;
          if (displays.length > 1 && _modes.preview == null && !_modes.busy) {
            final index = displays.indexWhere(
              (item) => item.id == session.info.selected,
            );
            session.selectDisplay(displays[(index + 1) % displays.length].id);
          }
        case SessionShortcut.synchronize:
          widget.wall.setSyncEnabled(!widget.wall.syncEnabled);
      }
      _shortcuts.add(event.physicalKey);
      return true;
    }
    return false;
  }

  void _sendKeys(List<int> keys) {
    if (!session.canControl || _modes.busy || _modes.preview != null) return;
    widget.wall.sendRemoteKeys(session.viewer, keys);
  }

  Future<void> _disconnect() async {
    _release();
    final confirmed = await confirmSessionEnd(context, session.label);
    if (mounted && confirmed == true) await widget.wall.disconnect(session);
  }

  @override
  void didUpdateWidget(FocusSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _fullscreen = widget.wall.fullscreen;
  }

  @override
  void dispose() {
    _updates.removeListener(_refreshLocalMode);
    _focus.removeListener(_surfaceFocusChanged);
    _shortcuts.clear();
    widget.wall.sendInput(session.viewer, DesktopAction.release);
    _modes.leaveView();
    if (_fullscreen) {
      unawaited(
        session.native.preview.setFullscreen(false).catchError((Object _) {}),
      );
    }
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _updates,
    builder: (context, _) => Focus(
      autofocus: true,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (!focused) _shortcuts.clear();
      },
      onKeyEvent: (_, event) =>
          _shortcut(event) ? KeyEventResult.handled : KeyEventResult.ignored,
      child: FocusTraversalGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SessionDisplayMenu(
              session: session,
              modes: _modes,
              onOpenChanged: _menuVisibilityChanged,
              layout: (context, actions, _) => SessionControlBar(
                session: session,
                modes: _modes,
                popovers: _popovers,
                label: session.label,
                displayActions: actions,
                paused: session.controlPaused,
                fullscreen: _fullscreen,
                onMenuChanged: _menuVisibilityChanged,
                onToggleControl: _toggleControl,
                onKeys: _sendKeys,
                onImeChanged: _changeIme,
                syncEnabled: _syncEnabled,
                onFullscreen: () => _fullScreen(!_fullscreen),
                onBack: _back,
                onEnd: session.handoff ? null : _disconnect,
                sync: (compact) => SyncPopover(
                  wall: widget.wall,
                  onOpenChanged: _menuVisibilityChanged,
                  compact: compact,
                  size: NdButtonSize.sm,
                ),
                onFiles: () {
                  unawaited(requestSessionFiles(context, session));
                },
                onPopOut: () {
                  _release();
                  popOutWallSession(context, widget.wall, session);
                },
              ),
            ),
            if (_modes.preview != null) DisplayPreviewBar(_modes),
            Expanded(
              child: SessionPopovers(
                controller: _popovers,
                session: session,
                paused: session.controlPaused,
                onToggleControl: _toggleControl,
                child: ClipRect(
                  child: ColoredBox(
                    color: NexDeskPalette.videoBackdrop,
                    child: SessionFileArea(
                      session: session,
                      preview: session.native.preview,
                      child: _canvas(),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _canvas() {
    final frames = session.frames;
    final texture = session.texture;
    final issue = session.textureIssue;
    if (!session.ready || texture == null || frames.width == 0) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.md,
          children: [
            Text(
              issue ??
                  (session.ready
                      ? '正在载入远程画面…'
                      : sessionProgress(frames.status)),
              style: const TextStyle(color: NexDeskPalette.glassText),
            ),
            if (issue != null)
              NdButton(
                variant: NdButtonVariant.accent,
                onPressed: session.retryTexture,
                child: const Text('重新加载画面'),
              ),
          ],
        ),
      );
    }
    final preferences = session.preferences;
    final current = ModalRoute.isCurrentOf(context) != false;
    final tools = SessionToolActions(
      context,
      session,
      syncEnabled: _syncEnabled,
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        SessionClipboardBinding(
          session: session,
          focus: _focus,
          active:
              current &&
              !_menuOpen &&
              !_modes.busy &&
              _modes.preview == null &&
              !widget.wall.syncEnabled,
          child: RemoteSurface(
            send: widget.wall.sendInput,
            cursorChanges: session.native.cursorChanges,
            viewer: session.viewer,
            texture: texture,
            focus: _focus,
            frameWidth: frames.width,
            frameHeight: frames.height,
            generation: session.info.generation,
            remoteOs: session.info.remoteOs,
            modifierMapping: preferences.modifierMapping,
            ignoredShortcuts: preferences.ignoredShortcuts,
            mapAtDestination: true,
            beforePaste: widget.wall.syncEnabled
                ? null
                : session.clipboard.beforePaste,
            afterCopy: widget.wall.syncEnabled
                ? null
                : session.clipboard.afterCopy,
            imeMode: tools.effectiveImeMode,
            onCommitText: tools.imeSender(),
            canInput:
                current &&
                !_menuOpen &&
                session.canControl &&
                !_modes.busy &&
                _modes.preview == null,
            scale: session.scale,
            measurements: session.measurements,
            zoomPercent: session.zoomPercent,
            liftShadows: session.liftShadows,
            wheelSpeed: preferences.wheelSpeed,
            invertWheel: preferences.enabled('invert_wheel'),
            swapButtons: preferences.enabled('swap_buttons'),
            scaleCursor: session.scaleCursor,
            forwardShortcuts: preferences.enabled(
              'forward_shortcuts',
              defaultValue: true,
            ),
            onShortcut: _shortcut,
          ),
        ),
        Positioned(
          top: NdSpace.md,
          left: NdSpace.sm,
          right: NdSpace.sm,
          child: IgnorePointer(
            child: Center(
              child: _FocusStatus(
                session.info.mediaInterrupted
                    ? mediaRecoveryNotice
                    : '${session.controlAction(session.controlPaused).status} · ${frames.width} × ${frames.height} · ${session.preferredQuality.profile.label}',
                persistent:
                    session.info.mediaInterrupted ||
                    !session.info.canInput ||
                    session.controlPaused,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _FocusStatus extends StatefulWidget {
  const _FocusStatus(this.label, {this.persistent = false});
  final String label;
  final bool persistent;

  @override
  State<_FocusStatus> createState() => _FocusStatusState();
}

class _FocusStatusState extends State<_FocusStatus> {
  Timer? _hide;

  @override
  void initState() {
    super.initState();
    _showBriefly();
  }

  @override
  void didUpdateWidget(_FocusStatus old) {
    super.didUpdateWidget(old);
    if (old.label != widget.label || old.persistent != widget.persistent) {
      _showBriefly();
    }
  }

  void _showBriefly() {
    _hide?.cancel();
    if (widget.persistent) {
      _hide = null;
      return;
    }
    _hide = Timer(
      const Duration(seconds: 3),
      () => setState(() => _hide = null),
    );
  }

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => !widget.persistent && _hide == null
      ? const SizedBox.shrink()
      : NdGlassChip(label: widget.label, mono: true);
}
