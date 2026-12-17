part of 'host_controller.dart';

enum MacPermission {
  recording('录屏与系统录音'),
  accessibility('辅助功能');

  const MacPermission(this.label);
  final String label;
}

typedef MacPermissionStatus = ({bool recording, bool accessibility});

MacPermissionStatus _parsePermissions(Object? response) => switch (response) {
  {'recording': final bool recording, 'accessibility': final bool input} => (
    recording: recording,
    accessibility: input,
  ),
  _ => throw const FormatException('Invalid permission status'),
};

const _macPermissions = MethodChannel('dev.nexdesk/mac_permissions');
const _recordingNotApplied = '录屏权限仍未生效。请检查邻窗的系统授权，必要时退出并重新打开邻窗。';

// A newly started helper does not inherit the main process's cached TCC denial.
Future<MacPermissionStatus> _probeFreshPermissions() async {
  final result = await Process.run(
    HostController._executable,
    ['permissions', 'status'],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  ).timeout(const Duration(seconds: 6));
  if (result.exitCode != 0) throw StateError('Permission helper unavailable');
  return _parsePermissions(jsonDecode(result.stdout as String));
}

extension MacHostPermissions on HostController {
  bool get supportsMacPermissions =>
      _platform == 'macos' &&
      (_permissionChannel != null || _permissions != null);
  MacPermissionStatus? get permissionStatus => _permissionStatus;
  String? get permissionIssue => _permissionIssue;
  bool get checkingPermissions =>
      _requestingPermission || _restartingForPermissions;
  bool get permissionGuideVisible => _permissionGuideVisible;
  bool get shouldShowPermissionGuide =>
      needsPermissionSetup &&
      !_permissionGuideShown &&
      !_restartingForPermissions;
  bool get recordingGranted =>
      _permissionStatus?.recording == true ||
      _restartReceiverForPermissions ||
      _restartingForPermissions;

  bool get needsPermissionSetup {
    if (_disposed ||
        !supportsMacPermissions ||
        loading ||
        !_receiving(settings)) {
      return false;
    }
    if (_restartingForPermissions) return true;
    final status = _permissionStatus;
    return _current != null &&
        (_permissionIssue != null ||
            status != null &&
                (!status.recording ||
                    settings.permissions.incoming.control &&
                        !status.accessibility));
  }

  void setPermissionGuideVisible(bool visible) {
    if (_disposed) return;
    _permissionGuideVisible = visible;
    if (visible) _permissionGuideShown = true;
    _updatePermissionPolling();
  }

  void _observeMacPermissions() {
    void resume() {
      if (_disposed) return;
      if (!_checkingPermissions) unawaited(checkSystemPermissions());
    }

    _lifecycle = AppLifecycleListener(onResume: resume);
    _permissionChannel?.setMethodCallHandler((call) async {
      if (call.method == 'becameActive') resume();
    });
    _updatePermissionPolling();
  }

  void _updatePermissionPolling() {
    if (!needsPermissionSetup ||
        _current?.supportsPermissionStatus != true ||
        !(_permissionGuideVisible || _permissionGrace != null)) {
      _permissionPoll?.cancel();
      _permissionPoll = null;
      if (!needsPermissionSetup) {
        _permissionGrace?.cancel();
        _permissionGrace = null;
      }
      return;
    }
    _permissionPoll ??= Timer.periodic(const Duration(milliseconds: 1200), (_) {
      if (!_checkingPermissions) unawaited(checkSystemPermissions());
    });
  }

  void _resetPermissionCheck() {
    ++_permissionRevision;
    _permissionStatus = null;
    _permissionIssue = null;
    _checkingPermissions = false;
    _requestingPermission = false;
    _restartReceiverForPermissions = false;
    _permissionPoll?.cancel();
    _permissionPoll = null;
    _permissionGrace?.cancel();
    _permissionGrace = null;
  }

  Future<MacPermissionStatus> _probeMacPermissions() async {
    final receiver = _current!;
    if (!receiver.supportsPermissionStatus) {
      throw UnsupportedError('Missing runtime permission probe');
    }
    final request = ++_nextRequest;
    final event = await receiver.exchange(request, {
      'command': 'permission_status',
      'request': request,
    });
    return _parsePermissions(event);
  }

  Future<MacPermissionStatus> _systemPermissions(
    MacPermission? request, {
    bool initial = false,
  }) async {
    if (_permissions case final callback?) return callback(request);
    final result = await _permissionChannel!
        .invokeMethod<Object?>(
          request == null ? 'status' : 'request',
          request == null
              ? null
              : {'permission': request.name, 'openSettings': !initial},
        )
        .timeout(Duration(seconds: request == null ? 6 : 60));
    return _parsePermissions(result);
  }

  Future<bool> _systemRecordingGranted(MacPermissionStatus? result) async {
    try {
      result ??= await _systemPermissions(null);
      if (result.recording) return true;
    } on Exception {
      if (_freshPermissions == null) rethrow;
    }
    if (_freshPermissions == null) return false;
    try {
      return (await _freshPermissions()).recording;
    } on Object catch (error) {
      // An optional helper failure must not prevent a native request when
      // both the application and the live receiver report a denial.
      if (result == null || error is! Exception && error is! StateError) {
        rethrow;
      }
      return false;
    }
  }

  // Include requests between approval and the first "starting" event.
  bool get _permissionRestartBusy =>
      _incoming.isNotEmpty ||
      _requests.isNotEmpty ||
      request != null ||
      _approvals.isNotEmpty;

  void _resumePermissionRestart() {
    if (_restartReceiverForPermissions &&
        !_checkingPermissions &&
        !_permissionRestartBusy &&
        !applying &&
        !_rechecking &&
        !_syncingSource) {
      unawaited(checkSystemPermissions());
    }
  }

  Future<void> _restartForRecording() async {
    if (_permissionRestartAttempted) {
      _permissionIssue = _recordingNotApplied;
      return;
    }
    if (_permissionRestartBusy ||
        applying ||
        _rechecking ||
        _syncingSource ||
        loading) {
      _restartReceiverForPermissions = true;
      _permissionIssue = _permissionRestartBusy
          ? '录屏已开启，当前会话结束后自动生效'
          : '录屏已开启，正在等待接收程序就绪。';
      return;
    }

    _restartReceiverForPermissions = false;
    _permissionRestartAttempted = true;
    _restartingForPermissions = true;
    _rechecking = true;
    final previous = _current!;
    // Detach before stopping. An intentional exit must not consume crash retries.
    _current = null;
    _stableTimer?.cancel();
    _stableTimer = null;
    _directoryGeneration = null;
    _resolvedSource = _resolvedAddress = null;
    _permissionIssue = '录屏已开启，正在更新接收程序。';
    _notify();
    try {
      try {
        await previous.stop();
        if (_disposed) return;
        // _apply launches the replacement and restores the effective config only.
        await _apply(settings, save: false);
      } on StateError catch (error) {
        issue = error.message;
        return;
      } on TimeoutException {
        issue = _unconfirmed == null
            ? '更新本机接收超时。'
            : HostController._confirmingSettings;
        return;
      }
      if (_disposed || _current == null) return;
      // A transient probe timeout is retried by permission polling. It must
      // not leave the configured receiver in a failed connection state.
      final status = await _probeMacPermissions();
      if (_disposed) return;
      _permissionStatus = status;
      _permissionIssue = status.recording ? null : _recordingNotApplied;
      await refreshDevices();
    } finally {
      if (_current == null) {
        endpoint = code = identity = directoryDevice = directoryCode =
            directoryIdentity = directoryStatus = null;
      }
      _rechecking = false;
      _restartingForPermissions = false;
      if (!_disposed) {
        _notify();
        _applyDeferredWhenIdle();
      }
    }
  }

  // The live receiver is authoritative. A system grant may justify restarting
  // it, but never implies the running receiver can already capture the screen.
  Future<void> checkSystemPermissions({
    MacPermission? request,
    bool initial = false,
  }) async {
    if (_disposed ||
        !supportsMacPermissions ||
        _current == null ||
        !_receiving(settings) ||
        checkingPermissions) {
      return;
    }
    if (request != null &&
        (_permissionStatus?.granted(request) == true ||
            request == MacPermission.recording && recordingGranted ||
            request == MacPermission.accessibility &&
                !settings.permissions.incoming.control)) {
      return;
    }

    final revision = ++_permissionRevision;
    bool current() => !_disposed && revision == _permissionRevision;
    final before = (_permissionStatus, _permissionIssue, recordingGranted);
    _checkingPermissions = true;
    _requestingPermission = request != null;
    if (request != null) {
      _permissionPrompted = true;
      if (!initial) {
        _permissionGrace?.cancel();
        _permissionGrace = Timer(const Duration(seconds: 90), () {
          _permissionGrace = null;
          _updatePermissionPolling();
        });
      }
      _notify();
    }
    MacPermission? prompt;
    try {
      final system = request == null
          ? null
          : await _systemPermissions(request, initial: initial);
      if (!current()) return;
      final status = await _probeMacPermissions();
      if (!current()) return;
      // Publish the result only after both probes finish. Other receiver
      // events can notify the UI while the fresh helper is running.
      final cachedDenial =
          !status.recording && await _systemRecordingGranted(system);
      if (!current()) return;
      final previous = _permissionStatus;
      _permissionStatus = status;
      _permissionIssue = null;
      if (cachedDenial) {
        await _restartForRecording();
        return;
      }
      if (!status.recording) _permissionRestartAttempted = false;
      _restartReceiverForPermissions = false;
      if (request != null &&
          !initial &&
          !status.granted(request) &&
          !system!.granted(request) &&
          _openPrivacy != null &&
          !await _openPrivacy(request)) {
        if (!current()) return;
        _permissionIssue = '请打开「系统设置 → 隐私与安全性 → ${request.label}」，允许邻窗访问。';
      }
      if (!current()) return;
      if (!_permissionPrompted && !_permissionGuideShown) {
        if (!status.recording) {
          prompt = MacPermission.recording;
        } else if (settings.permissions.incoming.control &&
            !status.accessibility) {
          prompt = MacPermission.accessibility;
        }
      }
      if (previous != null && previous.recording != status.recording ||
          status.recording &&
              (_recordingDenied ||
                  _discoveryFailed ||
                  _resolvedSource == null ||
                  _resolvedSource == '' ||
                  sources.every((s) => s.id == 'picker'))) {
        await refreshDevices();
      }
    } on Object catch (error) {
      if (error is! Exception &&
          error is! StateError &&
          error is! UnsupportedError) {
        rethrow;
      }
      if (!current()) return;
      if (error is UnsupportedError) {
        _permissionIssue = '当前接收程序无法确认系统权限。请更新邻窗。';
      } else {
        _permissionIssue = request == null
            ? '无法确认系统权限，正在自动重试。'
            : '无法完成授权。请在「系统设置 → 隐私与安全性」检查${request.label}。';
      }
    } finally {
      if (current()) {
        _checkingPermissions = false;
        _requestingPermission = false;
        _updatePermissionPolling();
        if (request != null ||
            before != (_permissionStatus, _permissionIssue, recordingGranted)) {
          _notify();
        }
      }
    }
    if (current() && prompt != null) {
      await checkSystemPermissions(request: prompt, initial: true);
    }
  }
}

extension MacPermissionCheck on MacPermissionStatus {
  bool granted(MacPermission permission) => switch (permission) {
    MacPermission.recording => recording,
    MacPermission.accessibility => accessibility,
  };
}
