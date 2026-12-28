import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../lan/media_diagnostics.dart';
import '../lan/native_collaboration.dart';
import '../lan/session_tools.dart';
import '../settings/planned_features.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'session_display_controller.dart';
import 'session_volume_menu.dart';

class SessionSecurityPopover extends StatefulWidget {
  const SessionSecurityPopover({
    super.key,
    required this.session,
    required this.paused,
    required this.onToggleControl,
    required this.onClose,
  });

  static const width = 324.0;
  final SessionDisplayController session;
  final bool paused;
  final VoidCallback onToggleControl, onClose;

  @override
  State<SessionSecurityPopover> createState() => _SessionSecurityPopoverState();
}

class _SessionSecurityPopoverState extends State<SessionSecurityPopover> {
  int _requestEpoch = 0;
  (SessionDisplayController, int?, bool)? _source;
  Map<String, Object?>? _devices;
  bool _readingDevices = false;
  bool _settingPrivacy = false;
  bool _settingVirtual = false;

  SessionDisplayController get _session => widget.session;

  @override
  void initState() {
    super.initState();
    _refreshBinding();
  }

  @override
  void didUpdateWidget(SessionSecurityPopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refreshBinding();
  }

  void _refreshBinding() {
    final viewer = _session.displayAvailable ? _session.viewer : null;
    final supported = _session.info.sessionSecuritySupported;
    final source = (_session, viewer, supported);
    if (_source == source) return;
    _source = source;
    _settingPrivacy = false;
    _settingVirtual = false;
    final epoch = ++_requestEpoch;
    final backend = _session.collaboration;
    _devices = null;
    _readingDevices = supported && viewer != null && backend != null;
    if (supported && backend != null && viewer != null) {
      unawaited(_readDevices(backend, viewer, epoch));
    }
  }

  Future<void> _readDevices(
    NativeCollaboration backend,
    int viewer,
    int epoch,
  ) async {
    Map<String, Object?>? devices;
    try {
      final response = await backend.remote(
        viewer,
        'diagnostics',
        fields: const {'include_devices': true},
      );
      if (response case {'ok': {'media': {'devices': final Map data}}}) {
        devices = data.cast<String, Object?>();
      }
    } on CollaborationIssue {
      // Missing telemetry leaves the device list unreported.
    } finally {
      if (mounted && epoch == _requestEpoch) {
        setState(() {
          _devices = devices;
          _readingDevices = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final p = context.nd;
    final tools = SessionToolActions(context, session);
    final available = session.displayAvailable && session.collaboration != null;
    final control = tools.controlButton(widget.paused, widget.onToggleControl);
    final encryption = session.ready
        ? sessionEncryption(session.info.transportEngine)
        : null;
    final lockHint = tools.lockOnDisconnectHint;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: NdSpace.xs,
      children: [
        Row(
          spacing: NdSpace.xs,
          children: [
            NdIcon(NdGlyph.shield, size: 16, color: p.greenText),
            Expanded(
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: NdSpace.sm,
                runSpacing: NdSpace.xs,
                children: [
                  const Text('隐私与安全', style: NdTextStyle.heading),
                  NdBadge(
                    encryption == null ? '等待加密状态' : '$encryption 已加密',
                    tone: encryption == null
                        ? NdBadgeTone.neutral
                        : NdBadgeTone.green,
                    dot: encryption != null,
                  ),
                ],
              ),
            ),
            NdIconButton(
              tooltip: '关闭隐私与安全',
              glyph: NdGlyph.close,
              size: NdButtonSize.sm,
              onPressed: widget.onClose,
            ),
          ],
        ),
        Divider(height: NdSpace.md, color: p.border),
        _section('隐私与安全控制', NdGlyph.adjustments),
        _row(
          '键鼠控制 · ${control.action.status}',
          control.action == SessionControlAction.view
              ? Text(control.hint ?? '无法申请控制', style: NdTextStyle.caption)
              : NdButton(
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.sm,
                  onPressed: control.onPressed,
                  child: Text(control.action.label),
                ),
        ),
        _row(
          '被控声音',
          session.allows(CollaborationCapability.audio) && available
              ? SessionVolumeMenu.inline(session: session)
              : const NdBadge('未授权'),
        ),
        for (final feature in PrivacyFeature.values) _privacy(tools, feature),
        _planned(PlannedFeature.displayOff),
        _virtualDisplay(tools),
        _row(
          sessionLockOnDisconnectLabel,
          Row(
            spacing: NdSpace.sm,
            children: [
              NdSwitch(
                key: const ValueKey('session-lock-on-disconnect'),
                label: sessionLockOnDisconnectLabel,
                value: session.lockOnDisconnect ?? false,
                onChanged: tools.canSetLockOnDisconnect
                    ? tools.setLockOnDisconnect
                    : null,
              ),
              if (lockHint != null) _hint(lockHint),
            ],
          ),
        ),
        Divider(height: NdSpace.md, color: p.border),
        _section('被控外接设备详情', NdGlyph.desktop),
        Text(
          '仅显示设备名称，无法在此开启外设。',
          style: NdTextStyle.caption.copyWith(color: p.textSecondary),
        ),
        _device('扬声器', 'speaker'),
        _device('麦克风', 'microphone'),
        _device('摄像头', 'camera'),
        Divider(height: NdSpace.md, color: p.border),
        _section('当前会话授权', NdGlyph.key),
        Tooltip(
          message: '可从「文件传输」单独申请权限，不影响当前远控。',
          child: _permission('文件传输', tools.hasFiles),
        ),
        _permission('剪贴板同步', session.allows(CollaborationCapability.clipboard)),
        Tooltip(
          message: '远程终端通过单独会话申请并由被控端批准。',
          child: _permission('远程终端', false),
        ),
        _permission('分辨率控制', session.allows(CollaborationCapability.display)),
      ],
    );
  }

  Widget _section(String label, NdGlyph glyph) => Row(
    spacing: NdSpace.sm,
    children: [
      NdIcon(glyph, size: 16, color: context.nd.accentText),
      Expanded(child: Text(label, style: NdTextStyle.label)),
    ],
  );

  Widget _virtualDisplay(SessionToolActions tools) {
    final info = _session.info;
    final status = info.virtualDisplayStatus;
    final active = info.virtualDisplayActive != null;
    final needsDriver =
        status == 'missing_driver' ||
        status == 'unsupported' && info.remoteOs == 'Windows';
    final message = switch (status) {
      'denied' => '被控端未允许或当前会话无控制权',
      _ when active && info.virtualDisplaySupported != true =>
        '虚拟屏幕已开启，驱动状态待确认',
      'missing_driver' => '未检测到虚拟显示驱动',
      'checking' => '正在检测显示驱动…',
      'unsupported' when info.remoteOs == 'Windows' => '驱动不兼容、签名未验证或没有空闲输出',
      'unsupported' => '被控系统暂不支持虚拟屏幕',
      _ when info.virtualDisplaySupported == null => '被控端未声明虚拟屏幕能力',
      _ when !tools.canSetVirtualDisplay => '等待被控端就绪并启用键鼠控制',
      'CGVirtualDisplay' => 'macOS 原生虚拟显示器',
      'VDD' || 'Parsec VDD' => status!,
      _ => '被控端支持虚拟屏幕',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _row(
          '虚拟屏幕',
          NdSwitch(
            key: const ValueKey('session-virtual-display'),
            label: '虚拟屏幕',
            value: active,
            onChanged: !tools.canSetVirtualDisplay || _settingVirtual
                ? null
                : (enabled) async {
                    final epoch = _requestEpoch;
                    setState(() => _settingVirtual = true);
                    try {
                      await tools.setVirtualDisplay(enabled);
                    } finally {
                      if (mounted && epoch == _requestEpoch) {
                        setState(() => _settingVirtual = false);
                      }
                    }
                  },
          ),
        ),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: NdSpace.xs,
          children: [
            Text(
              message,
              style: NdTextStyle.caption.copyWith(
                color: context.nd.textSecondary,
              ),
            ),
            if (!active && needsDriver)
              NdButton(
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.sm,
                onPressed: _driverGuide,
                child: const Text('安装指南'),
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _driverGuide() async {
    const url =
        'https://github.com/VirtualDrivers/Virtual-Display-Driver#readme';
    try {
      await Process.start(
        Platform.isWindows
            ? 'explorer.exe'
            : Platform.isMacOS
            ? '/usr/bin/open'
            : 'xdg-open',
        [url],
        mode: ProcessStartMode.detached,
      );
    } on ProcessException {
      if (mounted) NdToastOverlay.show(context, '请在浏览器打开 $url');
    }
  }

  Widget _privacy(SessionToolActions tools, PrivacyFeature feature) {
    final hint = tools.privacyHint(feature);
    return _row(
      feature.label,
      Row(
        spacing: NdSpace.sm,
        children: [
          NdSwitch(
            key: ValueKey('session-${feature.key}'),
            label: feature.label,
            // The host can revoke this locally, even while an RPC is pending.
            value: _session.info.privacyActive & feature.bit != 0,
            onChanged: hint != null || _settingPrivacy
                ? null
                : (enabled) async {
                    final epoch = _requestEpoch;
                    setState(() => _settingPrivacy = true);
                    try {
                      await tools.setPrivacyControl(feature, enabled);
                    } finally {
                      if (mounted && epoch == _requestEpoch) {
                        setState(() => _settingPrivacy = false);
                      }
                    }
                  },
          ),
          if (hint != null)
            Flexible(
              child: Text(
                hint,
                style: NdTextStyle.caption.copyWith(
                  color: context.nd.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _planned(PlannedFeature feature) => _row(
    feature.label,
    Wrap(
      spacing: NdSpace.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [NdBadge(feature.status), PlannedFeatureInfo(feature)],
    ),
  );

  Widget _hint(String hint) => Tooltip(
    message: hint,
    child: NdIcon(NdGlyph.info, size: 14, color: context.nd.textMuted),
  );

  Widget _device(String label, String key) {
    final name = _devices?[key];
    return _row(
      label,
      Text(
        name is String && name.trim().isNotEmpty
            ? name
            : _readingDevices
            ? '正在读取…'
            : _devices == null
            ? '未上报'
            : '未找到设备',
        style: NdTextStyle.caption,
      ),
    );
  }

  Widget _permission(String label, bool granted) => _row(
    label,
    NdBadge(
      granted ? '已授权' : '未授权',
      tone: granted ? NdBadgeTone.green : NdBadgeTone.neutral,
    ),
  );

  Widget _row(String label, Widget content) => LayoutBuilder(
    builder: (_, constraints) => Row(
      spacing: NdSpace.md,
      children: [
        SizedBox(
          width: math.min(86, constraints.maxWidth * .38),
          child: Text(
            label,
            textAlign: TextAlign.right,
            style: NdTextStyle.caption.copyWith(
              color: context.nd.textSecondary,
            ),
          ),
        ),
        Expanded(
          child: Align(alignment: Alignment.centerLeft, child: content),
        ),
      ],
    ),
  );
}
