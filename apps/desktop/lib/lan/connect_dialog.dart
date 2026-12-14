import 'dart:async';

import 'package:flutter/material.dart';

import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/session_permissions.dart';
import '../connection/transport_engine.dart';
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
  final bool videoEnabled;
  final bool joinWall;
  final ValueChanged<String>? onAllocationFailed;

  @override
  State<ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<ConnectDialog> {
  Timer? _timer;
  int _viewer = 0;
  int _status = 1;
  String? _fingerprint, _error;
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
    final id = widget.native.connectTarget(
      widget.address,
      widget.port,
      widget.origin,
      password,
      forceRelay: widget.settings.forceRelay,
      transportEngine: widget.preferences.configuredTransportEngine,
      videoEnabled: widget.videoEnabled,
    );
    if (id == 0) {
      final issue = widget.native.viewerPoolFull
          ? NativeDesktop.viewerLimitMessage
          : widget.videoEnabled
          ? '无法发起连接，请核对连接信息。'
          : '无法发起纯文件连接，请确认当前版本支持该模式。';
      _fail(issue);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onAllocationFailed?.call(issue);
      });
      return;
    }
    setState(() {
      _viewer = id;
      _status = 1;
      _fingerprint = null;
      _error = null;
      _retryPassword = false;
    });
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) => _check());
  }

  void _check() {
    final frame = widget.native.preview.inspect(_viewer);
    final status = frame.status;
    final issue = sessionError(status, byId: widget.origin != null);
    if (issue != null) {
      _fail(issue, retryPassword: status == 4 || status == 14 || status == 21);
      return;
    }
    if (_status != status) {
      setState(() {
        _status = status;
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
    final info = widget.native.inspect(id);
    final identity = info.identity;
    final transportEngine = switch (info.transportEngine) {
      'native-udp-v1' => TransportEnginePreference.nativeUdp,
      'webrtc' => TransportEnginePreference.webRtc,
      _ => widget.preferences.transportEngine,
    };
    var preset = const SavedSessionPreset();
    if (widget.videoEnabled && widget.preferences.rememberPresets) {
      try {
        preset = await SavedSessionPreset.load(
          widget.native,
          widget.origin,
          identity,
        );
      } on StateError {
        // A saved layout is optional, so a storage failure leaves the connection usable.
      }
      if (!mounted) return;
    }
    final launch = SessionWindowLaunch(
      viewer: id,
      displayName: widget.label,
      address: widget.address,
      port: widget.port,
      origin: widget.origin,
      saved: remembered,
      settings: widget.settings,
      preferences: widget.preferences.withTransportEngine(transportEngine),
      permissions: widget.permissions,
      identity: identity,
      preset: preset,
      videoEnabled: widget.videoEnabled,
    );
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
                      _ => sessionProgress(_status),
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
