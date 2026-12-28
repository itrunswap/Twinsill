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
  int? _infoRevision, _connectionAttempt;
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
  int _connection = 0;
  VirtualStartup _virtual = VirtualStartup.waiting;
  VirtualStartup get virtualStartup => _virtual;
  bool _virtualChanged = false;
  bool get deferPhysicalPreset =>
      _virtual == VirtualStartup.creating ||
      _virtual == VirtualStartup.created ||
      _virtual == VirtualStartup.waiting &&
          (info.virtualDisplayStatus == 'checking' ||
              info.virtualDisplaySupported == true);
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

  void attach(
    int viewer, {
    DateTime? connectedAt,
    VirtualStartup? virtualStartup,
    int? connectionAttempt,
  }) {
    clear();
    _viewer = viewer;
    _connectionAttempt = connectionAttempt;
    _connectedAt = connectedAt;
    // Attaching a second view to an existing connection is not a new login.
    _virtual =
        virtualStartup ??
        (connectedAt == null ? VirtualStartup.waiting : VirtualStartup.skipped);
    frames = const PreviewState(status: 1);
  }

  void clear() {
    _connection++;
    _virtualChanged = false;
    _viewer = null;
    _infoRevision = _connectionAttempt = null;
    quality.changeOwner();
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
    // A hidden tile needs the new connection's display state before applying
    // startup defaults, even between its periodic detail polls.
    final inspectDetails = details || ready && previousFrame.status != 2;
    if (inspectDetails || frames.status == 34 || frames.status == 35) {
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
    // A hidden window may miss the reconnecting frame, or the connection
    // may change between snapshot validation and the first poll of a new tab.
    final attempt = info.connectionAttempt;
    var changedAttempt = false;
    if (frames.status == 11) {
      _connectionAttempt = null;
    } else if (ready && inspectDetails && attempt != null && attempt > 0) {
      changedAttempt =
          _connectionAttempt != null && attempt != _connectionAttempt;
      _connectionAttempt = attempt;
    }
    final displayChanged =
        changedAttempt || info.generation != previousInfo.generation;
    final reconnecting =
        changedAttempt || frames.status == 11 && previousFrame.status != 11;
    final lostReady = previousFrame.status == 2 && (!ready || changedAttempt);
    if (lostReady) {
      quality.changeOwner();
      _resetLockDefault();
    }
    if (enableDefaultLock) _applyLockDefault(viewer);
    if (reconnecting) {
      _connectedAt = null;
      _connection++;
      _virtual = VirtualStartup.waiting;
    }
    if (ready) _connectedAt ??= DateTime.now();
    final virtualChanged = _virtualChanged;
    _virtualChanged = false;
    if (ready && info.virtualDisplayActive != null) {
      _virtual = VirtualStartup.active;
    } else if (ready &&
        !autoVirtualDisplay &&
        _virtual == VirtualStartup.waiting) {
      // Gaining control later, including after a tab handoff, isn't a login.
      _virtual = VirtualStartup.skipped;
    }
    if (autoVirtualDisplay &&
        _virtual == VirtualStartup.waiting &&
        ready &&
        info.canInput &&
        !info.mediaInterrupted &&
        info.virtualDisplaySupported == true &&
        (toolbar.grant ?? 0) & CollaborationCapability.display.bit != 0 &&
        native.collaboration != null) {
      final view = PlatformDispatcher.instance.views.firstOrNull;
      if (view != null) {
        _virtual = VirtualStartup.creating;
        unawaited(
          _requestVirtual(
            native.collaboration!,
            viewer,
            virtualDisplaySpec(view),
            _connection,
          ),
        );
      }
    }
    final endedSelection = (displayChanged || !ready) && switchingDisplay;
    if (endedSelection) _clearSelection();
    return (
      changed:
          virtualChanged ||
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
      gainedGrant:
          (changedAttempt || previousToolbar.grant == null) &&
          toolbar.grant != null,
    );
  }

  // A manual change can wait in the queue or for a host reply while another
  // view takes over. A reconnect may also precede the next scheduled poll.
  bool ownsQuality(int owner) {
    final viewer = _viewer;
    if (viewer == null || !ready || owner != quality.owner) return false;
    final attempt = info.connectionAttempt;
    return attempt == null ||
        attempt > 0 &&
            native.preview.inspect(viewer).status == 2 &&
            native.inspect(viewer).connectionAttempt == attempt;
  }

  Future<void> _requestVirtual(
    NativeCollaboration backend,
    int viewer,
    Map<String, Object?> spec,
    int connection,
  ) async {
    var result = VirtualStartup.created;
    try {
      await backend.setVirtualDisplay(viewer, spec);
    } on CollaborationIssue {
      result = VirtualStartup.failed;
    }
    // A late response must not rearm defaults in a different connection.
    if (_connection == connection && _virtual == VirtualStartup.creating) {
      _virtual = result;
      _virtualChanged = true;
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
  int owner = 0;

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

  // Moving between thumbnail and full size invalidates the applied result
  // but keeps the user's pending preference. A new owner invalidates both.
  void changeOwner() {
    owner++;
    invalidate();
  }

  void invalidate() {
    revision++;
    resetRetry();
  }
}
