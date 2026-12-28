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
    this.onFocusDeck,
    this.onDeckChanged,
    this.onConnectionLost,
  }) {
    WidgetsBinding.instance.addObserver(this);
  }

  static const maxSessions = 16;
  final NativeDesktop? native;
  final void Function(String? issue) onEnded;
  final ThemeMode Function()? appearance;
  final Future<bool> Function(SessionWindowLaunch)? onPopOut;
  final Future<bool> Function(int viewer)? onFocusDeck;
  final void Function({SessionTabReturn? returned})? onDeckChanged;
  final ValueChanged<int>? onConnectionLost;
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
  int _nextTabEpoch = 0;
  bool _showing = false, _appVisible = true, _disposed = false;
  bool _syncEnabled = false, _syncInitialized = false;

  Iterable<WallSession> get sessions => _sessions.values;

  List<WallSession> get tiles =>
      sessions.where((session) => session.localTile).toList(growable: false);
  Iterable<WallSession> get deckSessions =>
      sessions.where((session) => session.inDeck);
  WallSession? byViewer(int id) =>
      sessions.where((s) => s.viewer == id).firstOrNull;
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
    if (_disposed || byViewer(viewer)?.inDeck == true) return false;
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

  // The home engine also keeps routing records for views in other engines.
  // Only a local tile owns a wall reference and a texture in this engine.
  WallSession? add(
    SessionWindowLaunch launch, {
    bool activate = true,
    bool inWall = true,
    bool external = false,
    bool inDeck = false,
  }) {
    final desktop = native;
    if (desktop == null || _disposed || !launch.videoEnabled || isFull) {
      return null;
    }
    final target = sessionTarget(launch.origin, launch.address, launch.port);
    if (contains(target) || byViewer(launch.viewer) != null) return null;
    final session = WallSession(desktop, launch)
      ..inWall = inWall
      ..externalWall = external
      ..inDeck = inDeck;
    _sessions[target] = session;
    if (_preferences case final preferences?) {
      session.applyImeSettings(preferences);
    }
    if (activate && session.localTile) {
      _input?.release();
      _fullscreen = null;
      _focused = !session.inDeck && session.fullscreen ? session : null;
      _selected = session;
    }
    if (session.localTile) _startPoll();
    _updatePresentation();
    notifyListeners();
    return session;
  }

  void select(WallSession session) {
    if (_disposed ||
        _sessions[session.target] != session ||
        !session.localTile) {
      return;
    }
    if (session.inDeck) {
      unawaited(_focusDeck(session.viewer));
      return;
    }
    if (_selected == session) return;
    _input?.release();
    _selected = session;
    _updatePresentation();
    notifyListeners();
  }

  void focus(WallSession session) {
    if (_disposed ||
        _sessions[session.target] != session ||
        !session.localTile) {
      return;
    }
    if (session.inDeck) {
      unawaited(_focusDeck(session.viewer));
      return;
    }
    if (_focused == session) return;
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
    if (!session.localTile) return;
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

  Future<bool> _focusDeck(int viewer) =>
      (onFocusDeck ?? SessionWindow.focus)(viewer);

  void setDeck(
    WallSession session,
    bool active, {
    int? tabEpoch,
    SessionTabReturn? returned,
  }) {
    if (_disposed || _sessions[session.target] != session) {
      return;
    }
    if (session.inDeck == active) {
      // An external wall reserves the tile before the home engine opens it.
      if (active && tabEpoch != null) session.tabEpoch = tabEpoch;
      return;
    }
    if (active) {
      _input?.release();
      _syncTargets.remove(session.viewer);
      if (_focused == session) _focused = _fullscreen = null;
    }
    session.setDeck(active, tabEpoch: tabEpoch, returned: returned);
    if (!active && !session.inWall) {
      _remove(session);
      return;
    }
    _updatePresentation();
    notifyListeners();
  }

  void setWall(WallSession session, {required bool external}) {
    if (_disposed || _sessions[session.target] != session) return;
    session.inWall = true;
    session.externalWall = external;
    if (!external) {
      _selected = session;
      _startPoll();
    }
    _updatePresentation();
    notifyListeners();
  }

  // The remote wall has already released its own reference.
  void externalClosed(WallSession session) {
    if (_disposed || !session.externalWall) return;
    session.inWall = session.externalWall = false;
    if (!session.inDeck) {
      _remove(session);
    } else {
      notifyListeners();
    }
  }

  Future<bool> popOut(
    WallSession session, {
    int? tab,
    SessionWindowLaunch? launch,
  }) async {
    if (_disposed || _sessions[session.target] != session) return false;
    if (session.inDeck) return _focusDeck(session.viewer);
    if (session.localTile) {
      session.poll(inspectHidden: true);
      if (!session.canHandOff) return false;
    }
    final next =
        launch ??
        session.windowLaunch(
          theme: appearance?.call(),
          workspace: _preferences,
        );
    if (onPopOut case final open?) {
      // Stop sending input before the new tab can start. A subsequent deck
      // snapshot (including a fast close) always wins over a late open reply.
      setDeck(session, true);
      final opened = await open(next);
      if (!opened && session.tabEpoch == null) setDeck(session, false);
      return opened;
    }
    // A first tab consumes the connection's initial reference. A second view
    // must acquire its own reference before the destination engine can start.
    final shared = session.inWall;
    if (shared && !session.native.preview.retain(session.viewer)) return false;
    final epoch = ++_nextTabEpoch;
    setDeck(session, true, tabEpoch: epoch);
    // Publish before open, without waiting on another engine to respond.
    onDeckChanged?.call();
    final opened = await SessionWindow.open(
      next,
      '邻窗 Twinsill · ${next.label}',
      multiTab: next.preferences.multiTabWindow,
      inDeck: tab,
      tabEpoch: epoch,
    );
    if (!opened) {
      if (shared) session.native.preview.release(session.viewer);
      if (!_disposed &&
          _sessions[session.target] == session &&
          session.tabEpoch == epoch) {
        if (!shared && tab == null) setWall(session, external: false);
        setDeck(session, false);
        // No tab took ownership. The external tile can reuse its validated
        // launch state instead of treating this as an unexpected engine exit.
        onDeckChanged?.call(
          returned: SessionTabReturn(
            next.viewer,
            tabEpoch: epoch,
            connectionAttempt: next.connectionAttempt,
            controlPaused: next.controlPaused,
          ),
        );
      }
    }
    return opened;
  }

  bool replaceViewer(int previousViewer, int viewer) {
    final previous = byViewer(previousViewer);
    if (_disposed ||
        previous == null ||
        !previous.inDeck ||
        viewer <= 0 ||
        byViewer(viewer) != null) {
      return false;
    }
    // A routing record owns no preview reference. Recreate its controller
    // and discard the old connection state before notifying listeners.
    final next = previous.launch.reconnected(viewer, epoch: previous.tabEpoch);
    _remove(previous, notify: false);
    return add(next, activate: false, inWall: false, inDeck: true) != null;
  }

  bool windowClosed(SessionTabReturn returned) {
    final session = byViewer(returned.viewer);
    if (_disposed || session == null || !session.inDeck) return false;
    if (returned.tabEpoch != null && returned.tabEpoch != session.tabEpoch) {
      return false;
    }
    setDeck(session, false, returned: returned);
    onDeckChanged?.call(returned: returned);
    return true;
  }

  Future<void> disconnect(WallSession session) async {
    if (_disposed || _sessions[session.target] != session) return;
    if (session.inDeck && onPopOut == null && session.localTile) {
      // Embedded wall: keep the deck's routing record after removing its tile.
      _visibleTiles.remove(session);
      if (_selected == session) _selected = null;
      session.removeTile();
      if (tiles.isEmpty) _poller.stop();
      _selected ??= tiles.firstOrNull;
      _updatePresentation();
      notifyListeners();
    } else {
      _remove(session);
    }
    await session.stopped;
  }

  void forget(WallSession session) => _remove(session);

  void disconnectAll() {
    final closing = tiles;
    for (final session in closing) {
      if (session.inDeck && onPopOut == null) {
        _visibleTiles.remove(session);
        session.removeTile();
      } else {
        _remove(session, notify: false);
      }
    }
    if (closing.isEmpty) return;
    _poller.stop();
    _selected = null;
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
        final before = session.info;
        session.poll(inspectHidden: inspectHidden);
        if (session.info.hostName != before.hostName ||
            session.info.remoteOs != before.remoteOs) {
          identityChanged = true;
        }
        if (session.issue case final issue?) {
          if (session.inDeck && onConnectionLost != null) {
            onConnectionLost!(session.viewer);
            continue;
          }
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
    if (tiles.isEmpty) {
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
