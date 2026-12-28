import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/material.dart';

import '../connection/add_device_dialogs.dart';
import '../connection/target_validator.dart';
import '../connection/window_connection.dart';
import '../devices/device_history.dart';
import '../lan/native_desktop.dart';
import '../lan/session_window.dart';
import '../session/session_file_overlay.dart';
import '../settings/workspace_preferences.dart';
import '../transfer/transfer_center.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../ui/window_title_bar.dart';
import 'wall_controller.dart';
import 'wall_page.dart';
import 'wall_session.dart';
import 'wall_window.dart';

class WallWindowScreen extends StatefulWidget {
  const WallWindowScreen({
    super.key,
    required this.native,
    required this.initial,
    this.validator,
    this.appearance,
  });

  final NativeDesktop? native;
  final TargetValidator? validator;
  final WallWindowLaunch initial;
  final ValueListenable<ThemeMode>? appearance;

  @override
  State<WallWindowScreen> createState() => _WallWindowScreenState();
}

class _WallWindowScreenState extends State<WallWindowScreen> {
  late var _preferences = widget.initial.preferences;
  late final _history = DeviceHistory(widget.native);
  late final _passwords = WindowPasswordPolicy(
    widget.native,
    _preferences.savePasswords,
  );
  late final _validator = widget.validator ?? RustTargetValidator.tryLoad();
  ConnectionAttempt? _adding;
  late final _transfers = TransferCenter(widget.native);
  late final _wall = WallController(
    widget.native,
    onEnded: _ended,
    appearance: () => widget.appearance?.value ?? _preferences.themeMode,
    onPopOut: WallWindow.popOutSession,
    onFocusDeck: WallWindow.focusDeckTab,
  );
  final _deck = ValueNotifier(<SessionTarget, DeckTarget>{});
  List<int>? _reported;
  bool _confirming = false, _closing = false;

  @override
  void initState() {
    super.initState();
    _passwords.addListener(_syncPasswordPolicy);
    widget.appearance?.addListener(_syncAppearance);
    _syncAppearance();
    _wall.show(true);
    for (final launch in widget.initial.sessions) {
      _add(launch);
    }
    WallWindow.onEvents(
      prompt: (data) async {
        if (!mounted || _closing || _confirming) return null;
        return showConnectionPrompt(context, data, passwordPolicy: _passwords);
      },
      onSavePasswords: _passwords.update,
      addSession: _add,
      requestClose: _close,
      selectSession: _select,
      snapshot: _snapshot,
      deckState: (active, returned) {
        _deck.value = active;
        for (final tile in _wall.tiles) {
          final tab = active[tile.target];
          if (tab?.viewer == tile.viewer) {
            _wall.setDeck(tile, true, tabEpoch: tab?.epoch);
          } else if (tile.inDeck) {
            _wall.windowClosed(
              returned != null &&
                      returned.viewer == tile.viewer &&
                      (returned.tabEpoch == null ||
                          returned.tabEpoch == tile.tabEpoch)
                  ? returned
                  : SessionTabReturn(tile.viewer),
            );
          }
        }
      },
      removeSession: (viewer) async {
        if (_session(viewer) case final session?) {
          await _wall.disconnect(session);
        }
      },
      onImeSettings: (settings) {
        _preferences = _preferences.withImeSettings(settings);
        _wall.applyPreferences(_preferences);
      },
      tabShowDeviceCode: (enabled) {
        _preferences = _preferences.withValue(
          WorkspacePreferences.tabShowDeviceCodeKey,
          enabled,
        );
        _wall.applyPreferences(_preferences);
      },
      fullscreenChanged: _wall.setFullscreen,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _wall.addListener(_report);
      unawaited(WallWindow.ready());
      _report();
    });
  }

  @override
  void didUpdateWidget(WallWindowScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.appearance != oldWidget.appearance) {
      oldWidget.appearance?.removeListener(_syncAppearance);
      widget.appearance?.addListener(_syncAppearance);
      _syncAppearance();
    }
  }

  void _syncAppearance() {
    if (widget.appearance?.value case final mode?) {
      _preferences = _preferences.withThemeMode(mode);
    }
    _wall.applyPreferences(_preferences);
  }

  void _syncPasswordPolicy() {
    _preferences = _preferences.withValue('save_passwords', _passwords.value);
    _wall.applyPreferences(_preferences);
  }

  WallSession? _session(int viewer) =>
      _wall.tiles.where((item) => item.viewer == viewer).firstOrNull;

  Future<void> _addDevices(AddDeviceEntry entry) async {
    if (_adding?.active == true || _closing || _confirming || _wall.isFull) {
      return;
    }
    final attempt = _adding = ConnectionAttempt();
    bool active() => attempt.active && !_closing && !_confirming;
    try {
      await Future.wait([loadDeviceChoices(_history), _passwords.refresh()]);
      if (!mounted || !active()) return;
      final selection = await showAddDeviceFlow(
        context,
        attempt: attempt,
        destination: AddDeviceDestination.wall,
        initial: entry,
        validator: _validator,
        passwordPolicy: _passwords,
        changes: Listenable.merge([_history, _wall, _deck]),
        choices: () => recentDeviceChoices(
          _history,
          opened: {for (final tile in _wall.tiles) tile.target},
          disabledReason: '已在屏幕墙',
          deck: _deck.value.keys.toSet(),
        ),
      );
      if (_adding == attempt) _history.cancelChecks();
      if (!mounted || selection == null || !active()) return;
      if (selection.recent.length >
          WallController.maxSessions - _wall.tiles.length) {
        NdToastOverlay.show(context, '屏幕墙最多可监看 16 台设备，请减少选择。');
        return;
      }
      final requests = await prepareDeviceRequests(
        context,
        selection,
        alreadyConnected: (target) => _deck.value.containsKey(target),
        attempt: attempt,
        passwordPolicy: _passwords,
      );
      if (!mounted || requests == null || !active()) return;
      final issue = await WallWindow.connectTargets(requests);
      if (mounted && active() && issue != null) {
        NdToastOverlay.show(context, issue);
      }
    } finally {
      if (_adding == attempt) _adding = null;
    }
  }

  bool _add(SessionWindowLaunch launch, [bool inDeck = false]) {
    if (_closing || _confirming || launch.viewer <= 0) return false;
    final target = sessionTarget(launch.origin, launch.address, launch.port);
    if (_wall.sessionFor(target) case final existing?) {
      if (existing.viewer != launch.viewer) return false;
      if (!existing.inDeck) _wall.select(existing);
      return true;
    }
    if (_wall.isFull || _session(launch.viewer) != null) return false;
    final tab = _deck.value[target];
    final shared = tab?.viewer == launch.viewer;
    final session = _wall.add(launch, inDeck: inDeck || shared);
    if (session != null && shared) session.tabEpoch = tab?.epoch;
    return session != null;
  }

  SessionWindowLaunch? _snapshot(int viewer, bool viewOnly) {
    final session = _session(viewer);
    if (_closing || _confirming || session == null || session.inDeck) {
      return null;
    }
    session.poll(inspectHidden: true);
    if (!session.canHandOff) return null;
    return session.windowLaunch(
      paused: viewOnly ? true : null,
      theme: _preferences.themeMode,
      workspace: _preferences,
    );
  }

  Future<bool> _select(int viewer, bool? viewOnly) async {
    final session = _session(viewer);
    if (_closing || _confirming || session == null) {
      return false;
    }
    if (viewOnly == null) {
      _wall.back();
      if (!session.inDeck) _wall.select(session);
      return true;
    }
    session.poll(inspectHidden: true);
    if (viewOnly && session.info.canInput) session.setControlPaused(true);
    if (await _wall.popOut(session)) return true;
    if (!mounted || _closing || _confirming || _session(viewer) != session) {
      return false;
    }
    _wall.focus(session);
    return _wall.focused == session;
  }

  void _report() {
    final tiles = _wall.tiles;
    final ids = tiles.map((session) => session.viewer).toList();
    if (listEquals(_reported, ids)) return;
    _reported = ids;
    unawaited(WallWindow.reportState([for (final tile in tiles) tile.launch]));
  }

  void _ended(String? issue) {
    if (issue != null && mounted) NdToastOverlay.show(context, issue);
    unawaited(WallWindow.sessionEnded(issue));
  }

  Future<bool> _close(bool exiting) async {
    if (_confirming || _closing) return false;
    _adding?.cancel();
    if (_wall.wallCount > 0) {
      _confirming = true;
      final confirmed = await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: exiting ? '退出邻窗？' : '关闭屏幕墙？',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            NdButton(
              variant: NdButtonVariant.danger,
              onPressed: () => Navigator.pop(context, true),
              child: Text(exiting ? '断开并退出' : '断开并关闭'),
            ),
          ],
          child: Text(
            exiting
                ? '退出会断开所有监控和远控会话，并中止正在进行的文件传输。'
                : '将移除所有监看格子。独立远控窗仍在使用的连接会保留。',
          ),
        ),
      );
      _confirming = false;
      if (!mounted || confirmed != true) return false;
    }
    _closing = true;
    final sessions = _wall.tiles;
    _wall.disconnectAll();
    await Future.wait(sessions.map((session) => session.stopped));
    // During app termination the native owner waits for this acknowledgement
    // before tearing down all engines, including the one sending the reply.
    if (!mounted || exiting) return true;
    final closed = await WallWindow.close();
    if (!closed) _closing = false;
    return closed;
  }

  @override
  void dispose() {
    widget.appearance?.removeListener(_syncAppearance);
    WallWindow.onEvents();
    _wall.removeListener(_report);
    _wall.dispose();
    _deck.dispose();
    _history.dispose();
    _passwords.dispose();
    _transfers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TransferScope(
    center: _transfers,
    child: RemoteFileTransferScope(
      openSender: WallWindow.openSender,
      request: (viewer, paths) =>
          WallWindow.requestFiles(viewer, viewer, paths),
      child: Scaffold(
        backgroundColor: context.nd.bgShell,
        body: ListenableBuilder(
          listenable: _wall,
          builder: (context, page) => Column(
            children: [
              if (!_wall.fullscreen) _WallTitleBar(count: _wall.wallCount),
              Expanded(child: page!),
            ],
          ),
          child: WallPage(wall: _wall, onConnect: _addDevices),
        ),
      ),
    ),
  );
}

class _WallTitleBar extends StatelessWidget {
  const _WallTitleBar({required this.count});
  final int count;

  @override
  Widget build(BuildContext context) {
    const height = SessionWindow.deckTitleBarHeight;
    final platform = Theme.of(context).platform;
    return SizedBox(
      key: const ValueKey('wall-window-bar'),
      height: height,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (platform == TargetPlatform.macOS)
            const SizedBox(key: ValueKey('wall-traffic-lights'), width: 76),
          Expanded(
            child: WindowDragRegion(
              allowMaximize: true,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: NdSpace.lg),
                child: Row(
                  spacing: NdSpace.sm,
                  children: [
                    Text('屏幕墙', style: NdTextStyle.title),
                    NdBadge('监控 $count 台', tone: NdBadgeTone.blue, mono: true),
                  ],
                ),
              ),
            ),
          ),
          if (platform == TargetPlatform.windows)
            const WindowCaptionButtons(height: height, allowMaximize: true),
        ],
      ),
    );
  }
}
