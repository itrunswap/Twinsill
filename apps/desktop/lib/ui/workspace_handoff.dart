part of 'app_shell.dart';

extension _WorkspaceHandoff on _AppShellState {
  void _publishDeck({SessionTabReturn? returned}) {
    if (!mounted) return;
    unawaited(
      WallWindow.updateDeck(
        _wall.deckSessions.map((s) => (s.launch, s.tabEpoch)),
        returned: returned,
      ),
    );
  }

  void _updateExternalWall(int count, List<SessionWindowLaunch> targets) {
    if (!mounted) return;
    final viewers = {for (final launch in targets) launch.viewer};
    final reportedTargets = {
      for (final launch in targets)
        sessionTarget(launch.origin, launch.address, launch.port),
    };
    for (final session in _wall.sessions.toList()) {
      if (session.externalWall &&
          !viewers.contains(session.viewer) &&
          !reportedTargets.contains(session.target) &&
          (!_joiningWall.contains(session.viewer) ||
              count >= WallController.maxSessions)) {
        _wall.externalClosed(session);
      }
    }
    for (final launch in targets) {
      final key = sessionTarget(launch.origin, launch.address, launch.port);
      final session = _wall.sessionFor(key);
      if (session == null) {
        // A queued snapshot must not recreate a viewer that was already ended.
        final status = widget.desktop?.preview.inspect(launch.viewer).status;
        if (status == null ||
            sessionError(status, byId: launch.origin != null) != null) {
          unawaited(WallWindow.removeSession(launch.viewer));
          continue;
        }
        _wall.add(launch, activate: false, external: true);
      } else if (session.viewer == launch.viewer && !session.inWall) {
        final status = widget.desktop?.preview.inspect(launch.viewer).status;
        if (status != null &&
            WallController.sessionIssue(status, session) == null) {
          _wall.setWall(session, external: true);
        } else {
          unawaited(WallWindow.removeSession(launch.viewer));
        }
      }
    }
    _publishDeck();
  }

  void _connectionLost(int viewer) {
    final session = _wall.byViewer(viewer);
    if (session == null) return;
    if (!session.inDeck) {
      _endViewer(viewer);
    } else if (session.externalWall) {
      // The remote wall releases its own reference. Keep the deck route
      // until the tab closes or registers a replacement.
      _wall.externalClosed(session);
      unawaited(WallWindow.removeSession(viewer));
    } else if (session.localTile) {
      unawaited(_wall.disconnect(session));
    }
  }

  void _replaceViewer(int previousViewer, int viewer) {
    final previous = _wall.byViewer(previousViewer);
    if (previous == null || !_wall.replaceViewer(previousViewer, viewer)) {
      return;
    }
    _joiningWall.remove(previousViewer);
    if (previous.externalWall) {
      unawaited(WallWindow.removeSession(previousViewer));
    }
    _publishDeck();
  }

  void _endViewer(int viewer) {
    final session = _wall.byViewer(viewer);
    if (session == null) return;
    _joiningWall.remove(viewer);
    widget.desktop?.preview.forceDisconnect(viewer);
    if (session.inDeck) unawaited(SessionWindow.removeTab(viewer));
    if (session.externalWall) unawaited(WallWindow.removeSession(viewer));
    _wall.forget(session);
    _publishDeck();
  }

  Future<bool> _pinToWall(int viewer) async {
    final session = _wall.byViewer(viewer);
    if (session == null || !session.inDeck) return false;
    return (await _openDeviceSession(
      session,
      DeviceConnectionMode.wall,
    )).succeeded;
  }

  Future<bool> _joinWall(
    SessionWindowLaunch launch, {
    WindowConnection? source,
    WallSession? existing,
  }) async {
    final preview = widget.desktop!.preview;
    if (_joiningWall.contains(launch.viewer)) return false;
    final session =
        existing ?? _wall.add(launch, activate: false, inWall: false);
    if (session == null) {
      preview.release(launch.viewer);
      return false;
    }
    if (existing != null && !preview.retain(launch.viewer)) return false;
    // Reserve the tile before starting the engine. The deck can close while
    // addSession is pending without dropping the wall's independent reference.
    _joiningWall.add(launch.viewer);
    final generation = _wallGeneration;
    _wall.setWall(session, external: true);
    final bool? added;
    try {
      added = await WallWindow.addSession(
        launch,
        inDeck: session.inDeck,
        tabEpoch: session.tabEpoch,
      );
    } finally {
      if (generation == _wallGeneration) _joiningWall.remove(launch.viewer);
    }
    // A later wall can already be watching the same viewer by the time an
    // old window replies. Only roll back the old request's unused reference.
    if (generation != _wallGeneration) {
      if (added != true) preview.release(launch.viewer);
      return false;
    }
    if (added == true) {
      if (mounted && _wall.byViewer(launch.viewer) == session) {
        _publishDeck();
        return true;
      }
      if (mounted) unawaited(WallWindow.removeSession(launch.viewer));
      return false;
    }
    if (mounted &&
        added == null &&
        source == null &&
        _wall.byViewer(launch.viewer) == session) {
      _wall.setWall(session, external: false);
      _wall.back();
      _selectPage(WorkspaceDestination.wall, keepFocus: true);
      return true;
    }
    preview.release(launch.viewer);
    if (mounted) {
      _wall.externalClosed(session);
      if (existing == null) {
        (source?.report ?? _notice)(
          _wall.isFull ? '已打开 16 路会话，请先断开一项。' : '屏幕墙未接收该会话。',
        );
      }
    }
    return false;
  }

  Future<bool> _popOutFromWall(SessionWindowLaunch launch) async {
    final session = _wall.byViewer(launch.viewer);
    if (session == null || !session.matchesSnapshot(launch)) return false;
    return _wall.popOut(session, launch: launch);
  }

  Future<_SessionReuse> _reuseDesktopSession(
    SessionTarget target,
    DeviceConnectionMode mode,
  ) async {
    final session = _wall.sessionFor(target);
    if (session == null) return _SessionReuse.absent;
    return _openDeviceSession(session, mode);
  }

  Future<_SessionReuse> _openDeviceSession(
    WallSession session,
    DeviceConnectionMode mode, {
    int? tab,
  }) async {
    if (mode == DeviceConnectionMode.files) return _SessionReuse.failed;
    if (mode == DeviceConnectionMode.wall) {
      if (_joiningWall.contains(session.viewer)) {
        return _SessionReuse.pending;
      }
      if (!session.inWall) {
        final joined = await _joinWall(
          session.windowLaunch(
            workspace: _preferences,
            theme: _appearance.value,
          ),
          existing: session,
        );
        return joined ? _SessionReuse.opened : _SessionReuse.failed;
      }
      if (session.externalWall) {
        return await WallWindow.selectSession(session.viewer)
            ? _SessionReuse.focused
            : _SessionReuse.failed;
      }
      _wall.back();
      if (!session.inDeck) _wall.select(session);
      _selectPage(WorkspaceDestination.wall, keepFocus: true);
      return _SessionReuse.focused;
    }
    if (session.inDeck) {
      return await SessionWindow.focus(session.viewer)
          ? _SessionReuse.focused
          : _SessionReuse.failed;
    }
    final viewOnly = mode == DeviceConnectionMode.view && session.inWall;
    final SessionWindowLaunch launch;
    if (session.externalWall) {
      final generation = _wallGeneration;
      final live = session.liveWallInfo;
      if (live == null) return _SessionReuse.failed;
      final attempt = live.connectionAttempt;
      // Older libraries omit the field. A present zero can still be a
      // connection in progress and must never authorize a snapshot.
      if (attempt == null) return _SessionReuse.unsupportedHandoff;
      if (attempt <= 0) return _SessionReuse.failed;
      final snapshot = await WallWindow.snapshot(
        session.viewer,
        viewOnly: viewOnly,
      );
      if (!mounted ||
          generation != _wallGeneration ||
          _wall.sessionFor(session.target) != session ||
          snapshot == null ||
          snapshot.connectionAttempt != attempt ||
          (viewOnly && !snapshot.controlPaused) ||
          !session.matchesSnapshot(snapshot)) {
        return _SessionReuse.failed;
      }
      launch = snapshot;
    } else {
      if (session.localTile) session.poll(inspectHidden: true);
      launch = session.windowLaunch(
        workspace: _preferences,
        theme: _appearance.value,
        paused: viewOnly ? true : null,
      );
    }
    if (await _wall.popOut(session, tab: tab, launch: launch)) {
      return _SessionReuse.opened;
    }
    if (!mounted || _wall.sessionFor(session.target) != session) {
      return _SessionReuse.failed;
    }
    if (session.externalWall) {
      return await WallWindow.selectSession(session.viewer)
          ? _SessionReuse.focused
          : _SessionReuse.failed;
    }
    if (!session.localTile) return _SessionReuse.failed;
    if (mode == DeviceConnectionMode.view) session.setControlPaused(true);
    _wall.focus(session);
    _selectPage(WorkspaceDestination.wall, keepFocus: true);
    return _SessionReuse.focused;
  }
}
