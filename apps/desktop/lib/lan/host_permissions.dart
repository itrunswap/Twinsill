part of 'host_controller.dart';

enum MacPermission {
  recording('录屏与系统录音', 'Privacy_ScreenCapture'),
  accessibility('辅助功能', 'Privacy_Accessibility');

  const MacPermission(this.label, this._pane);
  final String label, _pane;
}

typedef MacPermissionStatus = ({bool recording, bool accessibility});

MacPermissionStatus _parsePermissions(Object? response) => switch (response) {
  {'recording': final bool recording, 'accessibility': final bool input} => (
    recording: recording,
    accessibility: input,
  ),
  _ => throw const FormatException('Invalid permission status'),
};

Future<MacPermissionStatus> _permissionCommand(MacPermission? requested) async {
  final result = await Process.run(
    HostController._executable,
    ['permissions', requested?.name ?? 'status'],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  ).timeout(Duration(seconds: requested == null ? 6 : 60));
  if (result.exitCode != 0) throw StateError('Permission helper unavailable');
  return _parsePermissions(jsonDecode(result.stdout as String));
}

Future<bool> _openPrivacySettings(MacPermission permission) async {
  final result = await Process.run('/usr/bin/open', [
    'x-apple.systempreferences:com.apple.preference.security?${permission._pane}',
  ]).timeout(const Duration(seconds: 6));
  return result.exitCode == 0;
}

extension MacHostPermissions on HostController {
  bool get supportsMacPermissions =>
      _platform == 'macos' && _permissions != null;
  MacPermissionStatus? get permissionStatus => _permissionStatus;
  String? get permissionIssue => _permissionIssue;
  bool get checkingPermissions => _checkingPermissions;
  bool get permissionsDeferred => _permissionsDeferred;

  bool get needsPermissionSetup {
    if (!supportsMacPermissions ||
        loading ||
        _current == null ||
        !_receiving(settings)) {
      return false;
    }
    final status = permissionStatus;
    return _permissionIssue != null ||
        status != null &&
            (!status.recording ||
                settings.permissions.incoming.control && !status.accessibility);
  }

  void deferPermissionSetup(bool deferred) {
    _permissionsDeferred = deferred;
    _notify();
  }

  void _resetPermissionCheck() {
    ++_permissionRevision;
    _permissionStatus = null;
    _permissionIssue = null;
    _permissionsDeferred = false;
    _checkingPermissions = false;
    _recheckAfterPermissionRequest = false;
    _requestingPermission = null;
  }

  Future<MacPermissionStatus> _probeMacPermissions() async {
    final receiver = _current;
    if (receiver == null) {
      return _permissions!(null);
    }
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

  Future<void> _setupMacPermissions() async {
    final receiver = _current;
    await checkSystemPermissions();
    bool ready() =>
        !_disposed &&
        receiver != null &&
        identical(receiver, _current) &&
        _receiving(settings) &&
        !_permissionsDeferred &&
        _permissionStatus != null &&
        !_checkingPermissions;
    if (!ready()) return;
    try {
      if (await native.local({'operation': 'claim_mac_permission_setup'}) !=
          true) {
        return;
      }
    } on Object {
      // An older core still has the explicit, user-initiated setup panel.
      return;
    }
    for (final permission in MacPermission.values) {
      if (!ready()) return;
      if (_permissionStatus!.granted(permission) ||
          permission == MacPermission.accessibility &&
              !settings.permissions.incoming.control) {
        continue;
      }
      await checkSystemPermissions(request: permission, initial: true);
    }
  }

  // An active receiver, rather than the short-lived helper, determines which
  // permissions are effective. Never conflate a failed probe with a denial.
  Future<void> checkSystemPermissions({
    MacPermission? request,
    bool initial = false,
  }) async {
    if (_disposed || !supportsMacPermissions) return;
    if (_requestingPermission != null) {
      if (request == null) _recheckAfterPermissionRequest = true;
      return;
    }
    if (request != null &&
        (_checkingPermissions ||
            _permissionStatus?.granted(request) == true ||
            request == MacPermission.accessibility &&
                !settings.permissions.incoming.control)) {
      return;
    }
    final revision = ++_permissionRevision;
    bool current() => !_disposed && revision == _permissionRevision;
    _checkingPermissions = true;
    _requestingPermission = request;
    _notify();
    try {
      MacPermissionStatus? helper;
      if (request != null) {
        helper = await _permissions!(request);
        if (!current()) return;
      }
      final status = await _probeMacPermissions();
      if (!current()) return;
      final changed =
          _permissionStatus != null &&
          _permissionStatus?.recording != status.recording;
      _permissionStatus = status;
      _permissionIssue = null;
      if (status.recording &&
          (!settings.permissions.incoming.control || status.accessibility)) {
        _permissionsDeferred = false;
      }
      if (request != null && !status.granted(request)) {
        if (helper!.granted(request)) {
          _permissionIssue = '${request.label}权限尚未生效，请退出并重新打开邻窗。';
        } else if (!initial && !await _openPrivacy(request)) {
          if (!current()) return;
          _permissionIssue = '请打开「系统设置 → 隐私与安全性 → ${request.label}」，允许邻窗访问。';
        }
      }
      if (!current()) return;
      final retryDiscovery =
          status.recording &&
          (_recordingDenied ||
              _discoveryFailed ||
              _resolvedSource == null ||
              _resolvedSource == '' ||
              sources.every((s) => s.id == 'picker'));
      if (_receiving(settings) &&
          (changed || retryDiscovery || request == MacPermission.recording)) {
        await refreshDevices();
      }
    } on Object catch (error) {
      if (error is! Exception &&
          error is! StateError &&
          error is! UnsupportedError) {
        rethrow;
      }
      if (!current()) return;
      _permissionStatus = null;
      if (error is UnsupportedError) {
        _permissionIssue = '当前接收程序无法确认系统权限。更新后请完全退出邻窗再打开。';
        return;
      }
      _permissionIssue = request == null
          ? '无法确认系统权限，请重新检查。'
          : '无法完成授权。请在「系统设置 → 隐私与安全性」检查${request.label}。';
    } finally {
      if (current()) {
        _checkingPermissions = false;
        _requestingPermission = null;
        _notify();
        if (_recheckAfterPermissionRequest) {
          _recheckAfterPermissionRequest = false;
          await checkSystemPermissions();
        }
      }
    }
  }
}

extension MacPermissionCheck on MacPermissionStatus {
  bool granted(MacPermission permission) => switch (permission) {
    MacPermission.recording => recording,
    MacPermission.accessibility => accessibility,
  };
}
