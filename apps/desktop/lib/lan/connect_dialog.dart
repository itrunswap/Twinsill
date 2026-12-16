import 'dart:async';

import 'package:flutter/material.dart';

import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/session_permissions.dart';
import '../connection/transport_engine.dart';
import '../connection/window_connection.dart';
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'connection_password.dart';
import 'native_desktop.dart';
import 'session_status.dart';
import 'session_window.dart';

class ConnectDialog extends StatefulWidget {
  const ConnectDialog({
    super.key,
    required this.native,
    required this.address,
    required this.port,
    required this.origin,
    required this.label,
    required this.password,
    required this.settings,
    this.preferences = const WorkspacePreferences(),
    this.permissions,
    this.delivery = const [],
    this.videoEnabled = true,
    this.joinWall = false,
    this.onAllocationFailed,
  });

  final NativeDesktop native;
  final String address, label;
  final int port;
  final String? origin;
  final ConnectionPassword password;
  final DesktopSettings settings;
  final WorkspacePreferences preferences;
  final DesktopPermissions? permissions;
  final List<(String, int?)> delivery;
  final bool videoEnabled;
  final bool joinWall;
  final ValueChanged<String>? onAllocationFailed;

  int _startViewer(ConnectionPassword password) => native.connectTarget(
    address,
    port,
    origin,
    password,
    forceRelay: settings.forceRelay,
    transportEngine: preferences.configuredTransportEngine,
    videoEnabled: videoEnabled,
    delivery: delivery,
  );

  String get _allocationIssue => native.viewerPoolFull
      ? NativeDesktop.viewerLimitMessage
      : videoEnabled
      ? '无法发起连接，请核对连接信息。'
      : '无法发起纯文件连接，请确认当前版本支持该模式。';

  String? _issue(int viewer, int status) => sessionError(
    status,
    byId: origin != null,
    nativeCode: status == 34 || status == 35
        ? native.inspect(viewer).nativeDiagnosticCode
        : null,
  );

  Future<SessionWindowLaunch> _launch(int id, bool remembered) async {
    final info = native.inspect(id);
    final identity = info.identity;
    final transportEngine = switch (info.transportEngine) {
      'native-udp-v1' => TransportEnginePreference.nativeUdp,
      'webrtc' => TransportEnginePreference.webRtc,
      _ => preferences.transportEngine,
    };
    var preset = const SavedSessionPreset();
    if (videoEnabled && preferences.rememberPresets) {
      try {
        preset = await SavedSessionPreset.load(native, origin, identity);
      } on StateError {
        // A saved layout is optional, so a storage failure leaves the connection usable.
      }
    }
    return SessionWindowLaunch(
      viewer: id,
      displayName: label,
      address: address,
      port: port,
      origin: origin,
      saved: remembered,
      settings: settings,
      preferences: preferences.withTransportEngine(transportEngine),
      permissions: permissions,
      identity: identity,
      preset: preset,
      videoEnabled: videoEnabled,
    );
  }

  /// Child windows must not push a route in the home navigator. Only the
  /// source window may answer an identity challenge for this attempt.
  Future<SessionWindowLaunch?> connectSilently(WindowConnection source) async {
    var rejectedStored = false;
    final launch = await _attempt(
      source,
      password,
      rejectedStored: () => rejectedStored = true,
    );
    if (!rejectedStored || !source.active()) return launch;
    // The first viewer has already been stopped. One manual retry is allowed
    // in the originating window, never for an identity mismatch.
    final entered = await source.password(
      target: label,
      permissions: permissions ?? settings.permissions,
      allowRemember: source.savePasswords?.call() ?? preferences.savePasswords,
      collaboration: native.collaboration != null,
    );
    if (entered == null || !source.active()) return null;
    return _attempt(source, entered);
  }

  Future<SessionWindowLaunch?> _attempt(
    WindowConnection source,
    ConnectionPassword credential, {
    VoidCallback? rejectedStored,
  }) async {
    if (!source.active()) return null;
    final id = _startViewer(credential);
    if (id == 0) {
      source.report(_allocationIssue);
      return null;
    }
    var transferred = false;
    var trusted = false;
    var polls = 0;
    try {
      while (source.active()) {
        // A silent attempt has no home dialog with a cancel button. Bound
        // stalled native polling, excluding time spent reading a prompt.
        if (++polls > 1200) {
          source.report('连接超时，请重试。');
          return null;
        }
        final frame = native.preview.inspect(id);
        final issue = _issue(id, frame.status);
        if (issue != null) {
          if (credential.stored &&
              rejectedStored != null &&
              _passwordIssue(frame.status)) {
            rejectedStored();
            return null;
          }
          source.report(issue);
          return null;
        }
        if (frame.status == 12 && !trusted) {
          final fingerprint = native.inspect(id).identity;
          if (fingerprint != null && fingerprint.isNotEmpty) {
            if (!await source.confirmIdentity(
                  label,
                  fingerprint,
                  issue: () {
                    final status = native.preview.inspect(id).status;
                    if (status == 12 &&
                        native.inspect(id).identity == fingerprint) {
                      return null;
                    }
                    return _issue(id, status) ?? '设备身份已变化，请重新连接。';
                  },
                ) ||
                !source.active()) {
              return null;
            }
            if (native.preview.inspect(id).status != 12 ||
                native.inspect(id).identity != fingerprint ||
                !native.trust(id)) {
              source.report('设备身份确认失败，请重新连接。');
              return null;
            }
            trusted = true;
          }
        }
        if (frame.status == 2 &&
            (!videoEnabled || frame.width > 0 && frame.height > 0)) {
          final launch = await _launch(
            id,
            native.inspect(id).savedCredentials ?? credential.stored,
          );
          if (source.active() && native.preview.inspect(id).status == 2) {
            transferred = true;
            return launch;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return null;
    } finally {
      if (!transferred) await native.preview.stop(id);
    }
  }

  @override
  State<ConnectDialog> createState() => _ConnectDialogState();
}

bool _passwordIssue(int status) => status == 4 || status == 14 || status == 21;

class _ConnectDialogState extends State<ConnectDialog> {
  Timer? _timer;
  int _viewer = 0;
  int _status = 1;
  String? _fingerprint, _error, _nativeStage;
  bool _opening = false;
  bool _retryPassword = false;

  String get _destinationProgress =>
      switch ((widget.videoEnabled, widget.joinWall)) {
        (false, _) => '正在建立文件连接…',
        (true, true) => '正在加入屏幕墙…',
        (true, false) => '正在打开远控窗口…',
      };

  @override
  void initState() {
    super.initState();
    _start(widget.password);
  }

  void _start(ConnectionPassword password) {
    final id = widget._startViewer(password);
    if (id == 0) {
      final issue = widget._allocationIssue;
      _fail(issue);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onAllocationFailed?.call(issue);
      });
      return;
    }
    setState(() {
      _viewer = id;
      _status = 1;
      _nativeStage = null;
      _fingerprint = null;
      _error = null;
      _retryPassword = false;
    });
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) => _check());
  }

  void _check() {
    final frame = widget.native.preview.inspect(_viewer);
    final status = frame.status;
    final issue = widget._issue(_viewer, status);
    if (issue != null) {
      _fail(issue, retryPassword: _passwordIssue(status));
      return;
    }
    // Status 9 covers both consent and Native UDP startup in the existing ABI.
    final stage = status == 9
        ? widget.native.inspect(_viewer).nativeStartupStage
        : null;
    if (_status != status || _nativeStage != stage) {
      setState(() {
        _status = status;
        _nativeStage = stage;
        _fingerprint = status == 12
            ? widget.native.inspect(_viewer).identity
            : null;
      });
    }
    if (status == 2 &&
        (!widget.videoEnabled || frame.width > 0 && frame.height > 0)) {
      final remembered = widget.native.inspect(_viewer).savedCredentials;
      unawaited(_finish(remembered ?? widget.password.stored));
    }
  }

  Future<void> _finish(bool remembered) async {
    _timer?.cancel();
    final id = _viewer;
    setState(() => _opening = true);
    final launch = await widget._launch(id, remembered);
    if (!mounted || _viewer != id) return;
    if (widget.native.preview.inspect(id).status != 2) {
      _opening = false;
      _check();
      if (_viewer == id) {
        setState(() {});
        _timer = Timer.periodic(
          const Duration(milliseconds: 100),
          (_) => _check(),
        );
      }
      return;
    }
    // Transfer the live viewer to the caller before this route is disposed.
    _viewer = 0;
    final route = ModalRoute.of<SessionWindowLaunch>(context)!;
    if (route.isCurrent) {
      Navigator.of(context).pop(launch);
    } else {
      Navigator.of(context).removeRoute(route, launch);
    }
  }

  void _fail(String issue, {bool retryPassword = false}) {
    _stop();
    setState(() {
      _error = issue;
      _opening = false;
      _retryPassword = retryPassword;
    });
  }

  void _stop() {
    _timer?.cancel();
    if (_viewer != 0) {
      unawaited(widget.native.preview.stop(_viewer));
      _viewer = 0;
    }
  }

  Future<void> _enterPassword() async {
    final password = await askConnectionPassword(
      context,
      target: widget.label,
      saved: false,
      offersCollaboration: widget.native.collaboration != null,
      videoEnabled: widget.videoEnabled,
      permissions: widget.permissions ?? widget.settings.permissions,
      allowRemember: widget.preferences.savePasswords,
    );
    if (mounted && password != null) _start(password);
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_opening,
    child: NdModal(
      title: _error == null ? '正在连接' : '连接失败',
      width: NdModal.sm,
      closable: false,
      actions: [
        NdButton(
          variant: NdButtonVariant.ghost,
          onPressed: _opening ? null : () => Navigator.of(context).pop(),
          child: Text(_error == null ? '取消' : '关闭'),
        ),
        if (_retryPassword)
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: _enterPassword,
            child: const Text('重新输入密码'),
          ),
        if (_error == null && _fingerprint != null)
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () => widget.native.trust(_viewer),
            child: const Text('指纹一致，继续连接'),
          ),
      ],
      child: SizedBox(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              formatDeviceId(widget.label),
              style: NdTextStyle.label.merge(NdTextStyle.tnum),
            ),
            const SizedBox(height: NdSpace.sm),
            Semantics(
              liveRegion: true,
              child: Text(
                _error ??
                    switch (_status) {
                      2 when !_opening => '正在等待首帧画面…',
                      1 || 2 => _destinationProgress,
                      _ => sessionProgress(
                        _status,
                        nativeStage: _nativeStage,
                        videoEnabled: widget.videoEnabled,
                      ),
                    },
              ),
            ),
            if (_error == null && _status != 12) ...[
              const SizedBox(height: NdSpace.md),
              const NdProgress(),
            ],
            if (_fingerprint case final fingerprint? when _error == null) ...[
              const SizedBox(height: NdSpace.md),
              const Text('请与被控电脑核对以下指纹。'),
              const SizedBox(height: NdSpace.sm),
              SelectableText(fingerprint, style: NdTextStyle.mono),
            ],
          ],
        ),
      ),
    ),
  );
}
