import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/widgets.dart';

import '../devices/device_history.dart';
import '../lan/media_diagnostics.dart';
import '../lan/native_desktop.dart';
import '../lan/remote_modifiers.dart';
import '../lan/session_status.dart';
import '../lan/session_window.dart';
import '../session/session_controller.dart';
import '../settings/workspace_preferences.dart';
import 'synchronized_input.dart';
import 'wall_session.dart';

final class WallController extends ChangeNotifier with WidgetsBindingObserver {
  WallController(
    this.native, {
    required this.onEnded,
    this.appearance,
    this.onPopOut,
  }) {
    WidgetsBinding.instance.addObserver(this);
  }

  static const maxSessions = 16;
  final NativeDesktop? native;
  final void Function(String? issue) onEnded;
  final ThemeMode Function()? appearance;
  final Future<bool> Function(SessionWindowLaunch)? onPopOut;
  final _sessions = <SessionTarget, WallSession>{};
  final _visibleTiles = <WallSession, Object>{};
  final _syncTargets = <int>{};
  late final _input = native == null
      ? null
      : SynchronizedInput(native!.send, keyMapper: _mapKey);
  final _poller = SessionPoller();
  WorkspacePreferences? _preferences;
  WallSession? _selected, _focused;
  WallSession? _fullscreen;
  SessionMediaReport? _lastEndedMedia;
  int _columns = 0;
  bool _showing = false, _appVisible = true, _disposed = false;
  bool _syncEnabled = false, _syncInitialized = false;

  Iterable<WallSession> get sessions => _sessions.values;

  List<WallSession> get tiles =>
      sessions.where((session) => !session.inWindow).toList(growable: false);
  List<WallSession> get windowSessions =>
      sessions.where((session) => session.inWindow).toList(growable: false);
  int get wallCount => tiles.length;
  WallSession? get selected => _selected;
  WallSession? get focused => _focused;
  bool get fullscreen => _focused != null && _fullscreen == _focused;

  void setFullscreen(bool value) {
    if (_disposed || _focused == null || fullscreen == value) return;
    _fullscreen = value ? _focused : null;
    notifyListeners();
  }

  int get columns => _columns;
  int get count => _sessions.length;
  bool get isFull => count >= maxSessions;
  bool contains(SessionTarget target) => _sessions.containsKey(target);
  WallSession? sessionFor(SessionTarget target) => _sessions[target];
  bool get syncEnabled => _syncEnabled;
  bool syncTarget(WallSession session) => _syncTargets.contains(session.viewer);

  void applyPreferences(WorkspacePreferences preferences) {
    final previous = _preferences;
    _preferences = preferences;
    if (previous == null || !previous.sameKeyboardSettings(preferences)) {
      _input?.release();
      for (final session in sessions) {
        session.applyImeSettings(preferences);
      }
    }
    if (previous?.scaleCursor != preferences.scaleCursor) {
      for (final session in sessions) {
        session.setScaleCursor(preferences.scaleCursor);
      }
    }
    if (previous?.tabShowDeviceCode != preferences.tabShowDeviceCode) {
      notifyListeners();
    }
  }

  bool showDeviceCode(WallSession session) =>
      (_preferences ?? session.preferences).tabShowDeviceCode;

  int _mapKey(int viewer, int usage) {
    final session = sessions.where((item) => item.viewer == viewer).firstOrNull;
    if (session == null) return usage;
    final settings = _preferences ?? session.preferences;
    return remoteKeyUsage(
      usage,
      session.info.remoteOs,
      settings.modifierMapping,
    );
  }

  Iterable<SessionMediaReport> mediaReports() sync* {
    if (_lastEndedMedia case final report?) yield report;
    for (final session in sessions) {
      if (_mediaReport(session, ended: false) case final report?) {
        yield report;
      }
    }
  }

  SessionMediaReport? _mediaReport(WallSession session, {required bool ended}) {
    try {
      return SessionMediaReport.fromNative(
        session.collaboration?.inspect(session.viewer),
        ended: ended,
        geometry: session.measurements.latest,
      );
    } on FormatException {
      return null;
    }
  }

  void setSyncEnabled(bool enabled) {
    if (_syncEnabled == enabled || _disposed) return;
    _input?.release();
    if (enabled && !_syncInitialized) {
      _syncTargets.addAll(
        tiles.where((s) => s.canControl).map((s) => s.viewer),
      );
      _syncInitialized = true;
    }
    _syncEnabled = enabled;
    _updatePresentation();
    notifyListeners();
  }

  void setSyncTarget(WallSession session, bool selected) {
    if (_disposed || _sessions[session.target] != session) return;
    if (selected && !session.canControl) return;
    _input?.release();
    if (selected) {
      _syncTargets.add(session.viewer);
    } else {
      _syncTargets.remove(session.viewer);
    }
    _syncInitialized = true;
    _updatePresentation();
    notifyListeners();
  }

  WallSession? get _inputSource => _focused ?? _selected;

  Map<int, int> get _inputEligibility {
    final source = _inputSource;
    if (!_showing || !_appVisible || source?.acceptsWallInput != true) {
      return const {};
    }
    return {
      source!.viewer: source.info.generation,
      if (_syncEnabled)
        for (final session in tiles)
          if (session != source &&
              syncTarget(session) &&
              session.acceptsWallInput)
            session.viewer: session.info.generation,
    };
  }

  /// Recheck the live target after a deferred paste or a wall selection change.
  bool switchMacInputSource(int viewer, int generation) {
    final source = _inputSource;
    if (_syncEnabled ||
        source == null ||
        source.viewer != viewer ||
        source.info.generation != generation ||
        source.info.remoteOs != 'macOS') {
      return false;
    }
    return sendRemoteKeys(viewer, macInputSourceKeys);
  }

  /// The toolbar supplies destination USB key codes. Do not reinterpret them
  /// as physical keys on this controller, even when synchronization is on.
  bool sendRemoteKeys(int viewer, List<int> keys) {
    final input = _input;
    if (_disposed ||
        input == null ||
        _inputSource?.viewer != viewer ||
        keys.isEmpty) {
      return false;
    }
    final eligible = _inputEligibility;
    final generation = eligible[viewer];
    if (generation == null) return false;
    input.release();
    bool send(int code, bool down) => input.dispatch(
      viewer,
      DesktopAction.key,
      eligible: eligible,
      generation: generation,
      x: 0,
      y: 0,
      code: code,
      down: down,
      remapKeys: false,
    );
    // dispatch releases the entire active set on any failed edge.
    return sendRemoteChord(keys, send);
  }

  bool sendInput(
    int viewer,
    DesktopAction action, {
    int generation = 0,
    int x = 0,
    int y = 0,
    int code = 0,
    bool down = false,
  }) {
    if (_disposed) return false;
    if (_inputSource?.viewer != viewer) {
      return action == DesktopAction.release &&
          (native?.send(viewer, action) ?? false);
    }
    return _input?.dispatch(
          viewer,
          action,
          eligible: _inputEligibility,
          generation: generation,
          x: x,
          y: y,
          code: code,
          down: down,
        ) ??
        false;
  }

  int columnsFor(double availableWidth, int count) {
    if (_columns != 0) return _columns;
    if (count < 2) return 1;
    final fitting = ((availableWidth + 16) / 274).floor().clamp(1, 6);
    // On wide screens, use a fifth or sixth column if it saves a row.
    final square = math.sqrt(count).ceil();
    if (fitting > 4 && count > 8) {
      final rows = (count / fitting).ceil();
      if (rows < (count / square).ceil()) return (count / rows).ceil();
    }
    return math.min(fitting, square);
  }

  void setColumns(int count) {
    if (_columns == count || count != 0 && (count < 2 || count > 8)) return;
    _columns = count;
    _updatePresentation();
    notifyListeners();
  }

  /// Ownership transfers only on success. A rejected viewer stays with
  /// its caller, which may need to return it to another window.
  WallSession? add(SessionWindowLaunch launch, {bool activate = true}) {
    final desktop = native;
    if (desktop == null || _disposed || !launch.videoEnabled || isFull) {
      return null;
    }
    final target = sessionTarget(launch.origin, launch.address, launch.port);
    if (contains(target)) return null;
    final session = WallSession(desktop, launch);
    _sessions[target] = session;
    if (_preferences case final preferences?) {
      session.applyImeSettings(preferences);
    }
    if (activate) {
      _input?.release();
      _fullscreen = null;
      _focused = session.fullscreen ? session : null;
      _selected = session;
    }
    _startPoll();
    _updatePresentation();
    notifyListeners();
    return session;
  }

  void select(WallSession session) {
    if (_selected == session ||
        _sessions[session.target] != session ||
        session.inWindow ||
        session.handoff) {
      return;
    }
    _input?.release();
    _selected = session;
    _updatePresentation();
    notifyListeners();
  }

  void focus(WallSession session) {
    if (_focused == session ||
        _sessions[session.target] != session ||
        session.inWindow ||
        session.handoff) {
      return;
    }
    _input?.release();
    _focused?.release();
    _fullscreen = null;
    _selected = _focused = session;
    _updatePresentation();
    notifyListeners();
  }

  void back() {
    if (_focused == null) return;
    _input?.release();
    _focused!.release();
    _fullscreen = null;
    _focused = null;
    _updatePresentation();
    notifyListeners();
  }

  void show(bool value) {
    if (_showing == value || _disposed) return;
    if (!value) _input?.release();
    _showing = value;
    _updatePresentation();
  }

  void tileVisibility(WallSession session, Object tile, bool visible) {
    if (_disposed || !_sessions.containsKey(session.target)) return;
    if (visible) {
      _visibleTiles[session] = tile;
    } else if (identical(_visibleTiles[session], tile)) {
      _visibleTiles.remove(session);
    }
    _updateSession(session);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appVisible = switch (state) {
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
      _ => true,
    };
    if (state != AppLifecycleState.resumed) _input?.release();
    _updatePresentation();
  }

  bool _isPreviewingMany = false;
  void _updatePresentation() {
    _isPreviewingMany = _columns != 0 || wallCount > 1;
    for (final session in sessions) {
      _updateSession(session);
    }
    _input?.reconcile(_inputEligibility);
  }

  void _updateSession(WallSession session) {
    session.present(switch ((
      session == _focused,
      _focused,
      _showing && _appVisible,
    )) {
      (true, _, true) => WallPresentation.full,
      (_, null, true) when _visibleTiles.containsKey(session) =>
        _isPreviewingMany ? WallPresentation.thumbnail : WallPresentation.full,
      (_, _, true) when _syncEnabled && syncTarget(session) =>
        WallPresentation.synchronized,
      _ => WallPresentation.hidden,
    });
  }

  Future<bool> popOut(WallSession session) async {
    if (_disposed || _sessions[session.target] != session) return false;
    _input?.release();
    final opened = await session.openWindow(
      appearance: appearance,
      workspace: () => _preferences,
      open: onPopOut,
    );
    if (_disposed || _sessions[session.target] != session) return opened;
    if (opened && onPopOut != null) {
      // The home engine now tracks the deck. Never stop its viewer here.
      _remove(session, notify: false);
    } else if (opened) {
      _syncTargets.remove(session.viewer);
      if (_focused == session) _focused = null;
      if (_selected == session) _selected = tiles.firstOrNull;
    }
    _updatePresentation();
    notifyListeners();
    return opened;
  }

  // A deck owned by another engine needs a routing record, never a texture.
  WallSession? trackWindow(SessionWindowLaunch launch) {
    final desktop = native;
    if (_disposed || desktop == null || isFull) return null;
    final target = sessionTarget(launch.origin, launch.address, launch.port);
    if (contains(target)) return null;
    final session = WallSession(desktop, launch)..inWindow = true;
    _sessions[target] = session;
    notifyListeners();
    return session;
  }

  void untrackWindow(WallSession session) {
    if (_disposed || !session.inWindow) return;
    _remove(session, notify: false);
    notifyListeners();
  }

  bool windowClosed(
    int viewer, {
    int? returnedViewer,
    bool? controlPaused,
    bool? syncClipboard,
    void Function(SessionWindowLaunch)? onDocked,
  }) {
    if (_disposed || native == null) return false;
    final session = sessions
        .where((session) => session.viewer == viewer)
        .firstOrNull;
    if (session == null || !session.inWindow && !session.handoff) {
      // A tab may outlive its row, or report an event after it was reclaimed.
      // Only an unclaimed replacement viewer needs to be stopped.
      if (returnedViewer != null &&
          !sessions.any((session) => session.viewer == returnedViewer)) {
        unawaited(native!.preview.stop(returnedViewer));
      }
      return false;
    }
    if (returnedViewer == null) {
      session.inWindow = false;
      _remove(session);
      return false;
    }
    final status = native!.preview.inspect(returnedViewer).status;
    if (sessionIssue(status, session) != null) {
      if (returnedViewer != viewer) {
        unawaited(native!.preview.stop(returnedViewer));
      }
      session.inWindow = false;
      _remove(session);
      return false;
    }
    if (syncClipboard != null) session.clipboard.setEnabled(syncClipboard);
    if (onDocked != null) {
      final launch = session.windowLaunch(
        returnedViewer: returnedViewer,
        paused: controlPaused,
        workspace: _preferences,
        theme: appearance?.call(),
      );
      session.inWindow = true;
      untrackWindow(session);
      onDocked(launch);
      return true;
    }
    return reclaimWindow(session, returnedViewer, controlPaused);
  }

  bool reclaimWindow(
    WallSession session,
    int returnedViewer,
    bool? controlPaused,
  ) {
    if (_disposed ||
        _sessions[session.target] != session ||
        (!session.inWindow && !session.handoff)) {
      return false;
    }
    _input?.release();
    _focused?.release();
    _focused = null;
    _selected = session;
    session.reclaimWindow(
      returnedViewer: returnedViewer,
      paused: controlPaused,
    );
    _startPoll();
    _updatePresentation();
    notifyListeners();
    return true;
  }

  Future<void> disconnect(WallSession session) async {
    if (session.handoff) return;
    if (session.inWindow && await SessionWindow.requestClose(session.viewer)) {
      return;
    }
    if (!_disposed && _sessions[session.target] == session) {
      session.inWindow = false;
      _remove(session);
    }
  }

  void disconnectAll() {
    final before = count;
    for (final session in tiles) {
      if (!session.handoff) _remove(session, notify: false);
    }
    if (count == before) return;
    _updatePresentation();
    notifyListeners();
    onEnded(null);
  }

  void _startPoll() {
    var tick = 0;
    _poller.ensureStarted(const Duration(milliseconds: 200), () {
      // Hidden tiles normally skip desktop details. Sample them occasionally
      // so an identity arriving after a switch back to Home is not missed.
      final inspectHidden = ++tick % 5 == 0;
      var identityChanged = false;
      for (final session in tiles) {
        if (session.handoff) continue;
        final before = session.info;
        session.poll(inspectHidden: inspectHidden);
        if (session.info.hostName != before.hostName ||
            session.info.remoteOs != before.remoteOs) {
          identityChanged = true;
        }
        if (session.issue case final issue?) {
          _remove(session, issue: '${session.label} · $issue');
        }
      }
      if (identityChanged) notifyListeners();
      _input?.reconcile(_inputEligibility);
    });
  }

  static String? sessionIssue(int status, WallSession session) =>
      sessionError(status, byId: session.launch.origin != null);

  void _remove(WallSession session, {String? issue, bool notify = true}) {
    if (_sessions[session.target] != session) return;
    _input?.release();
    _lastEndedMedia = _mediaReport(session, ended: true) ?? _lastEndedMedia;
    _syncTargets.remove(session.viewer);
    _sessions.remove(session.target);
    _visibleTiles.remove(session);
    if (_fullscreen == session) _fullscreen = null;
    if (_focused == session) _focused = null;
    if (_selected == session) {
      _selected = tiles.firstOrNull;
    }
    session.dispose();
    if (_sessions.isEmpty) {
      _poller.stop();
    }
    if (notify) {
      _updatePresentation();
      notifyListeners();
      onEnded(issue);
    }
  }

  @override
  void dispose() {
    _input?.release();
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _poller.stop();
    for (final session in sessions) {
      session.dispose();
    }
    _sessions.clear();
    super.dispose();
  }
}
