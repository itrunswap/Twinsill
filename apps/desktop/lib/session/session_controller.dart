import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/session_status.dart';
import '../preview/native_preview.dart';
import 'virtual_display.dart';

typedef SessionUpdate = ({
  bool changed,
  bool displayChanged,
  bool reconnecting,
  bool lostReady,
  bool releaseInput,
  bool sourceChanged,
  bool gainedGrant,
});

/// Samples the same native session for either a wall tile or an owned window.
final class SessionController {
  SessionController(this.native, {required this.byId});

  final NativeDesktop native;
  final bool byId;
  final quality = SessionQualityQueue();
  int? _viewer;
  int? _infoRevision;
  PreviewState frames = const PreviewState();
  DesktopInfo info = const DesktopInfo();
  ToolbarState toolbar = (grant: null, volume: 0);
  DateTime? _connectedAt;
  int _lastAudibleVolume = 60;
  Timer? _selectTimeout;
  int _lockEpoch = 0;
  bool _lockDefaultPending = false, _lockDefaultSet = false;
  DateTime? _lockRetryAfter;
  bool? _acknowledgedLock;
  bool _virtualRequested = false;
  bool _settingLock = false;

  bool get ready => frames.status == 2;
  DateTime? get connectedAt => _connectedAt;
  int get lastAudibleVolume => _lastAudibleVolume;
  String? get issue => sessionError(
    frames.status,
    byId: byId,
    nativeCode: info.nativeDiagnosticCode,
  );
  bool get switchingDisplay => _selectTimeout != null;
  bool? get lockOnDisconnect => _acknowledgedLock ?? info.lockOnDisconnect;
  bool get settingLockOnDisconnect => _settingLock;

  void attach(int viewer, {DateTime? connectedAt}) {
    clear();
    _viewer = viewer;
    _connectedAt = connectedAt;
    // Attaching a second view to an existing connection is not a new login.
    _virtualRequested = connectedAt != null;
    frames = const PreviewState(status: 1);
  }

  void clear() {
    _viewer = null;
    _infoRevision = null;
    quality.invalidate();
    _clearSelection();
    frames = const PreviewState();
    info = const DesktopInfo();
    toolbar = (grant: null, volume: 0);
    _connectedAt = null;
    _lastAudibleVolume = 60;
    _resetLockDefault();
  }

  SessionUpdate refresh({
    bool details = true,
    bool enableDefaultLock = false,
    bool autoVirtualDisplay = false,
  }) {
    final viewer = _viewer!;
    final previousFrame = frames;
    final previousInfo = info;
    final previousToolbar = toolbar;
    frames = native.preview.inspect(viewer);
    if (ready) _connectedAt ??= DateTime.now();
    if (details || frames.status == 34 || frames.status == 35) {
      final revision = native.infoRevision(viewer);
      if (revision == null ||
          revision != _infoRevision ||
          previousFrame.status != frames.status) {
        info = native.inspect(viewer);
        _infoRevision = revision;
      }
    }
    if (_acknowledgedLock == info.lockOnDisconnect) _acknowledgedLock = null;
    if (!ready) {
      toolbar = (grant: null, volume: toolbar.volume);
    } else if (native.collaboration case final backend?) {
      toolbar = backend.toolbarState(viewer);
      if (toolbar.volume > 0) _lastAudibleVolume = toolbar.volume;
    }
    final displayChanged = info.generation != previousInfo.generation;
    final reconnecting = frames.status == 11 && previousFrame.status != 11;
    final lostReady = previousFrame.status == 2 && !ready;
    if (lostReady) _resetLockDefault();
    if (enableDefaultLock) _applyLockDefault(viewer);
    if (reconnecting) _virtualRequested = false;
    // A read-only wall tile or paused tab may gain control later. That is
    // not a fresh login, even if the other view closed its screen meanwhile.
    if (ready && (!autoVirtualDisplay || info.virtualDisplayActive != null)) {
      _virtualRequested = true;
    }
    if (autoVirtualDisplay &&
        !_virtualRequested &&
        ready &&
        info.canInput &&
        !info.mediaInterrupted &&
        info.virtualDisplaySupported == true &&
        (toolbar.grant ?? 0) & CollaborationCapability.display.bit != 0 &&
        native.collaboration != null) {
      final view = PlatformDispatcher.instance.views.firstOrNull;
      if (view != null) {
        _virtualRequested = true;
        unawaited(
          _requestVirtual(
            native.collaboration!,
            viewer,
            virtualDisplaySpec(view),
          ),
        );
      }
    }
    final endedSelection = (displayChanged || !ready) && switchingDisplay;
    if (endedSelection) _clearSelection();
    return (
      changed:
          endedSelection ||
          frames.status != previousFrame.status ||
          frames.width != previousFrame.width ||
          frames.height != previousFrame.height ||
          !info.matches(previousInfo) ||
          toolbar != previousToolbar,
      displayChanged: displayChanged,
      reconnecting: reconnecting,
      lostReady: lostReady,
      releaseInput:
          displayChanged ||
          reconnecting ||
          lostReady ||
          !previousInfo.mediaInterrupted && info.mediaInterrupted ||
          previousInfo.canInput && !info.canInput,
      sourceChanged:
          info.sourceWidth > 0 &&
          (previousInfo.selected != info.selected ||
              previousInfo.sourceWidth != info.sourceWidth ||
              previousInfo.sourceHeight != info.sourceHeight),
      gainedGrant: previousToolbar.grant == null && toolbar.grant != null,
    );
  }

  Future<void> _requestVirtual(
    NativeCollaboration backend,
    int viewer,
    Map<String, Object?> spec,
  ) async {
    try {
      await backend.setVirtualDisplay(viewer, spec);
    } on CollaborationIssue {
      // An optional automatic request must not interrupt the physical session.
      // A manual retry remains available in the security menu.
    }
  }

  void _resetLockDefault() {
    _lockEpoch++;
    _lockDefaultPending = _lockDefaultSet = false;
    _lockRetryAfter = null;
    _acknowledgedLock = null;
    _settingLock = false;
  }

  void _applyLockDefault(int viewer) {
    final backend = native.collaboration;
    if (backend == null ||
        !ready ||
        !info.canInput ||
        info.mediaInterrupted ||
        !info.sessionSecuritySupported ||
        lockOnDisconnect != null ||
        _settingLock ||
        _lockDefaultPending ||
        _lockDefaultSet ||
        (_lockRetryAfter?.isAfter(DateTime.now()) ?? false)) {
      return;
    }
    _lockDefaultPending = true;
    unawaited(_setLockDefault(backend, viewer, _lockEpoch));
  }

  Future<void> _setLockDefault(
    NativeCollaboration backend,
    int viewer,
    int epoch,
  ) async {
    try {
      await backend.setLockOnDisconnect(viewer, true, onlyIfUnset: true);
      if (epoch == _lockEpoch) _lockDefaultSet = true;
    } on CollaborationIssue catch (error) {
      if (epoch != _lockEpoch) return;
      if (error.transient || error.code == 'denied') {
        _lockRetryAfter = DateTime.now().add(const Duration(seconds: 2));
      } else {
        _lockDefaultSet = true;
      }
    } finally {
      if (epoch == _lockEpoch) _lockDefaultPending = false;
    }
  }

  Future<void> setLockOnDisconnect(
    bool enabled,
    void Function() changed,
  ) async {
    final viewer = _viewer;
    final backend = native.collaboration;
    if (viewer == null || backend == null || !ready || _settingLock) return;
    final epoch = _lockEpoch;
    _settingLock = true;
    changed();
    try {
      final applied = await backend.setLockOnDisconnect(viewer, enabled);
      if (epoch == _lockEpoch) {
        _acknowledgedLock = applied == info.lockOnDisconnect ? null : applied;
      }
    } finally {
      if (epoch == _lockEpoch) {
        _settingLock = false;
        changed();
      }
    }
  }

  void setVolume(int level) {
    if (level > 0) _lastAudibleVolume = level;
    toolbar = (grant: toolbar.grant, volume: level);
  }

  void release() {
    if (_viewer case final viewer?) native.send(viewer, DesktopAction.release);
  }

  void selectDisplay(String id, void Function() changed) {
    final viewer = _viewer;
    if (viewer == null || !ready || switchingDisplay || id == info.selected) {
      return;
    }
    release();
    if (!native.send(
      viewer,
      DesktopAction.select,
      generation: info.generation,
      display: id,
    )) {
      return;
    }
    _selectTimeout = Timer(const Duration(seconds: 3), () {
      _selectTimeout = null;
      changed();
    });
    changed();
  }

  void _clearSelection() {
    _selectTimeout?.cancel();
    _selectTimeout = null;
  }
}

/// One cadence per independent window or wall batch.
final class SessionPoller {
  Timer? _timer;

  void start(Duration interval, void Function() sample) {
    stop();
    ensureStarted(interval, sample);
  }

  void ensureStarted(Duration interval, void Function() sample) =>
      _timer ??= Timer.periodic(interval, (_) => sample());

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}

/// Serializes quality writes and cancels retries when a session is replaced.
final class SessionQualityQueue {
  Future<void> _tail = Future.value();
  Timer? _retry;
  int _attempt = 0;
  int revision = 0;

  Future<void> get settled => _tail;
  bool get waiting => _retry != null;

  Future<T> run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  bool retry(void Function() resume, {int? limit}) {
    if (_retry != null || (limit != null && _attempt >= limit)) return false;
    final delay = Duration(seconds: (1 << _attempt).clamp(1, 30));
    _attempt = (_attempt + 1).clamp(0, 5);
    _retry = Timer(delay, () {
      _retry = null;
      resume();
    });
    return true;
  }

  void resetRetry() {
    _retry?.cancel();
    _retry = null;
    _attempt = 0;
  }

  void invalidate() {
    revision++;
    resetRetry();
  }
}
