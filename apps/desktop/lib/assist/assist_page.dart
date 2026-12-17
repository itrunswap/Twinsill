import 'dart:io' show InternetAddress;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/password_policy.dart';
import '../connection/target_validator.dart';
import '../devices/device_history.dart' show recentTarget;
import '../devices/device_identity.dart';
import '../devices/devices_page.dart' show DeviceConnectionMode;
import '../lan/host_controller.dart';
import '../lan/native_desktop.dart' show RecentDevice;
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../ui/workspace_widgets.dart';
import 'connection_mode_menu.dart';
import 'mac_permission_panel.dart';

part 'assist_components.dart';

enum AssistMode { deviceId, lan }

bool _compactHeight(BuildContext context) =>
    MediaQuery.sizeOf(context).height < 640;

typedef AssistTarget = ({
  bool lan,
  String address,
  String port,
  String code,
  bool? remember,
});

class AssistPage extends StatefulWidget {
  static int recentLimitFor(AssistLayout layout) =>
      layout == AssistLayout.split ? 6 : 3;

  const AssistPage({
    super.key,
    required this.validator,
    required this.host,
    required this.connecting,
    required this.active,
    required this.onConnect,
    this.layout = AssistLayout.stacked,
    this.recentDevices = const [],
    this.recentOnline,
    this.recentConnected,
    this.onConnectRecent,
    this.onViewAllDevices,
    this.canRequestFiles = false,
    required this.onReceiverChanged,
    required this.onSettings,
    this.onPermissions,
    this.rememberPasswords = true,
  });

  final AssistLayout layout;
  final TargetValidator? validator;
  final HostController? host;
  final bool connecting, active, rememberPasswords;
  final Future<void> Function(AssistTarget, DeviceConnectionMode) onConnect;
  final List<RecentDevice> recentDevices;
  final bool? Function(RecentDevice)? recentOnline;
  final bool Function(RecentDevice)? recentConnected;
  final void Function(RecentDevice, DeviceConnectionMode)? onConnectRecent;
  final VoidCallback? onViewAllDevices;
  final bool canRequestFiles;
  final Future<void> Function(DesktopSettings) onReceiverChanged;
  final VoidCallback onSettings;
  final VoidCallback? onPermissions;

  @override
  State<AssistPage> createState() => _AssistPageState();
}

class _AssistPageState extends State<AssistPage> {
  final _id = TextEditingController();
  final _address = TextEditingController();
  late final _port = TextEditingController(
    text: (widget.validator?.defaultLanPort ?? 53980).toString(),
  );
  final _password = TextEditingController();
  final _targetFocus = FocusNode(debugLabel: 'remote assist target');
  final _passwordFocus = FocusNode(debugLabel: 'remote assist password');
  AssistMode _mode = AssistMode.deviceId;
  bool _localAddressVisible = false;
  bool _localPasswordVisible = false;
  bool _remotePasswordVisible = false;
  bool _rotating = false;
  bool _rememberPassword = true;

  bool get _lan => _mode == AssistMode.lan;
  int get _defaultPort => widget.validator?.defaultLanPort ?? 53980;

  @override
  void initState() {
    super.initState();
    _targetFocus.addListener(_targetFocusChanged);
  }

  void _targetFocusChanged() {
    if (_lan && !_targetFocus.hasFocus) _commitLanEndpoint();
  }

  @override
  void didUpdateWidget(AssistPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) {
      _password.clear();
      _localAddressVisible = _localPasswordVisible = _remotePasswordVisible =
          false;
    }
  }

  @override
  void dispose() {
    _targetFocus.removeListener(_targetFocusChanged);
    _id.dispose();
    _address.dispose();
    _port.dispose();
    _password.dispose();
    _targetFocus.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  AssistTarget get _target {
    final lan = LanTarget.fromFields(_address.text, _port.text.trim());
    return (
      lan: _lan,
      address: _lan ? lan.address : _id.text.replaceAll(RegExp(r'\s'), ''),
      port: _lan ? lan.port : '',
      code: _password.text,
      remember: widget.rememberPasswords && _rememberPassword,
    );
  }

  bool get _canConnect {
    final validator = widget.validator;
    if (validator == null ||
        widget.connecting ||
        !isConnectionPassword(_password.text)) {
      return false;
    }
    final target = _target;
    if (target.address.isEmpty || (target.lan && target.port.isEmpty)) {
      return false;
    }
    return target.lan
        ? validator.checkLan(target.address, target.port) == null
        : validator.checkDeviceId(target.address) == null;
  }

  void _select(AssistMode mode) {
    if (mode == _mode || widget.connecting) return;
    setState(() {
      _mode = mode;
      _password.clear();
      _localAddressVisible = _localPasswordVisible = _remotePasswordVisible =
          false;
    });
  }

  void _commitLanEndpoint() {
    final parsed = LanTarget.fromFields(_address.text, '');
    final port = int.tryParse(parsed.port);
    if (port == null ||
        port < 1 ||
        port > 65535 ||
        !RegExp(r'^[0-9]{1,5}$').hasMatch(parsed.port) ||
        InternetAddress.tryParse(parsed.address) == null) {
      return;
    }
    setState(() {
      _address.value = TextEditingValue(
        text: parsed.address,
        selection: TextSelection.collapsed(offset: parsed.address.length),
      );
      _port.value = TextEditingValue(
        text: parsed.port,
        selection: TextSelection.collapsed(offset: parsed.port.length),
      );
    });
  }

  Future<void> _connect(DeviceConnectionMode mode) async {
    if (!_canConnect) return;
    final target = _target;
    setState(() {
      _password.clear();
      _remotePasswordVisible = false;
    });
    await widget.onConnect(target, mode);
  }

  Future<void> _copy(String text, String label) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) _notice('已复制$label。');
    } on PlatformException {
      if (mounted) _notice('无法复制到剪贴板。');
    }
  }

  void _notice(String message) => NdToastOverlay.show(context, message);

  Future<void> _pasteTarget(TextEditingController field) async {
    final mode = _mode;
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text
          ?.trim();
      if (!mounted || mode != _mode || text == null || text.isEmpty) return;
      if (_lan) {
        if (text.length > 100) return;
        field.text = text;
        _commitLanEndpoint();
      } else {
        final value = text.replaceAll(RegExp(r'\s+'), ' ');
        if (!RegExp(r'^[0-9 ]{1,11}$').hasMatch(value)) return;
        field.text = value;
      }
      setState(() {});
      field.selection = TextSelection.collapsed(offset: field.text.length);
      _targetFocus.requestFocus();
    } on PlatformException {
      if (mounted) _notice('无法读取剪贴板。');
    }
  }

  Widget _targetAction(TextEditingController field) => _credentialAction(
    field.text.isEmpty ? NdGlyph.paste : NdGlyph.close,
    field.text.isEmpty ? '粘贴' : '清空输入',
    widget.connecting
        ? null
        : () {
            if (field.text.isEmpty) {
              _pasteTarget(field);
            } else {
              setState(field.clear);
              _targetFocus.requestFocus();
            }
          },
  );

  Future<void> _rotate(HostController host) async {
    final byId = !_lan;
    setState(() => _rotating = true);
    try {
      final issue = await host.changePassword(directory: byId);
      if (mounted) _notice(issue ?? '临时密码已更新。');
    } finally {
      if (mounted) setState(() => _rotating = false);
    }
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.topStart,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 880 + NdSpace.xxl * 2),
      child: WorkspacePage(
        title: '远程协助',
        actions: NdSegmented<AssistMode>(
          value: _mode,
          options: const {
            AssistMode.deviceId: '设备 ID',
            AssistMode.lan: '局域网直连',
          },
          onChanged: widget.connecting ? null : _select,
        ),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final width = bounds.maxWidth;
            final gap = _compactHeight(context) ? NdSpace.md : NdSpace.lg;
            final sideBySide =
                widget.layout == AssistLayout.split && width >= 600;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: gap,
              children: [
                if (widget.host case final host? when host.needsPermissionSetup)
                  MacPermissionPanel(host: host),
                if (sideBySide)
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: gap,
                      children: [
                        Expanded(
                          flex: 42,
                          child: _local((width - gap) * .42, sideBySide: true),
                        ),
                        Expanded(
                          flex: 58,
                          child: _remote((width - gap) * .58, sideBySide: true),
                        ),
                      ],
                    ),
                  )
                else ...[
                  _local(width),
                  _remote(width),
                ],
                _recent(),
              ],
            );
          },
        ),
      ),
    ),
  );

  Widget _recent() {
    final recent = widget.recentDevices
        .take(AssistPage.recentLimitFor(widget.layout))
        .toList(growable: false);
    Widget card(RecentDevice device) => _RecentDeviceCard(
      key: ValueKey(recentTarget(device)),
      device: device,
      online: widget.recentOnline?.call(device),
      connected: widget.recentConnected?.call(device) == true,
      canRequestFiles: widget.canRequestFiles,
      connect: widget.connecting ? null : widget.onConnectRecent,
    );
    return Column(
      key: const ValueKey('assist-recent'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: _compactHeight(context) ? NdSpace.sm : NdSpace.md,
      children: [
        Row(
          spacing: NdSpace.sm,
          children: [
            NdIcon(NdGlyph.laptop, size: 18, color: context.nd.accentText),
            Expanded(child: _heading('最近连接')),
            NdButton(
              size: NdButtonSize.sm,
              variant: NdButtonVariant.ghost,
              trailing: const NdIcon(NdGlyph.chevronRight, size: 14),
              onPressed: widget.onViewAllDevices,
              child: const Text('查看全部'),
            ),
          ],
        ),
        NdDeviceCollection(
          listView: false,
          nested: true,
          itemCount: recent.length,
          itemBuilder: (_, index, _) => card(recent[index]),
          empty: Text(
            '连接过的设备会显示在这里。',
            style: NdTextStyle.caption.copyWith(color: context.nd.textMuted),
          ),
        ),
      ],
    );
  }

  Widget _local(double width, {bool sideBySide = false}) {
    final host = widget.host;
    final settings = host?.settings;
    final enabled =
        settings != null &&
        (_lan ? settings.lanAllowed : !settings.idReceiveDisabled);
    final endpoint = _lan ? host?.endpoint : host?.directoryDevice;
    final securityOnly =
        host?.passwordMode(!_lan) == ConnectionPasswordMode.security;
    final code = enabled && !securityOnly
        ? (_lan ? host?.code : host?.directoryCode)
        : null;
    final lan = endpoint == null
        ? null
        : LanTarget.fromInput(endpoint, _defaultPort);
    final label = _lan ? '局域网地址' : '识别码';
    final localAddress = endpoint == null
        ? '—'
        : _lan
        ? _displayAddress(lan!.address, _localAddressVisible)
        : formatDeviceId(endpoint, maskMiddle: !_localAddressVisible);
    final stackActions = width < (sideBySide ? 220 : 300);
    final valueStyle = NdTextStyle.identifier.copyWith(
      fontSize: _lan || sideBySide ? 20 : 24,
      fontWeight: FontWeight.w600,
    );
    final addressBox = _CredentialBox(
      stackActions: stackActions,
      label: Text(_lan ? '本机局域网 IP' : '本机识别码'),
      trailingLabel: _lan && endpoint != null ? '端口 ${lan!.port}' : null,
      value: localAddress,
      valueStyle: valueStyle,
      actions: [
        _credentialAction(
          NdGlyph.copy,
          '复制$label',
          endpoint == null ? null : () => _copy(endpoint, label),
        ),
        _credentialAction(
          _localAddressVisible ? NdGlyph.eyeOff : NdGlyph.eye,
          _localAddressVisible ? '隐藏$label' : '显示$label',
          endpoint == null
              ? null
              : () => setState(
                  () => _localAddressVisible = !_localAddressVisible,
                ),
        ),
      ],
    );
    final passwordBox = _CredentialBox(
      stackActions: stackActions,
      label: ConnectionModeMenu(host: host, directory: !_lan),
      valueStyle: securityOnly ? NdTextStyle.body : valueStyle,
      value: securityOnly
          ? '仅支持安全密码连接'
          : code == null
          ? '—'
          : (_localPasswordVisible ? code : '••••••'),
      actions: securityOnly
          ? const []
          : [
              _credentialAction(
                NdGlyph.copy,
                '复制临时密码',
                code == null ? null : () => _copy(code, '临时密码'),
              ),
              _credentialAction(
                NdGlyph.refresh,
                '换一个临时密码',
                host == null || code == null || _rotating
                    ? null
                    : () => _rotate(host),
              ),
              _credentialAction(
                _localPasswordVisible ? NdGlyph.eyeOff : NdGlyph.eye,
                _localPasswordVisible ? '隐藏临时密码' : '显示临时密码',
                code == null
                    ? null
                    : () => setState(
                        () => _localPasswordVisible = !_localPasswordVisible,
                      ),
              ),
            ],
    );
    final confirming = host?.confirmingSettings == true;
    final issue = confirming
        ? host?.issue
        : !enabled && host != null
        ? '本机接收已关闭'
        : _lan
        ? host?.lanIssue ?? host?.issue
        : host?.issue ??
              (host != null && host.directoryOrigin == null
                  ? '尚未配置 ID 服务'
                  : null);
    final ready =
        enabled &&
        endpoint != null &&
        issue == null &&
        (_lan || host?.directoryStatus == 'online');
    final checkPermissions = ready && host?.needsPermissionSetup == true;
    final compactNotice =
        _compactHeight(context) && width >= 568 && !sideBySide;
    final notice = code == null
        ? settings?.accessNotice
        : '${settings?.accessNotice}临时密码不会自动到期，可点击刷新更换。';
    return _LocalCard(
      lan: _lan,
      sideBySide: sideBySide,
      inlineCredentials: width >= 568,
      status: NdBadge(
        confirming
            ? '确认中'
            : checkPermissions
            ? '待授权'
            : ready
            ? '可连接'
            : host != null && !enabled
            ? '已关闭'
            : '未就绪',
        tone: checkPermissions
            ? NdBadgeTone.amber
            : ready
            ? NdBadgeTone.green
            : NdBadgeTone.neutral,
        dot: true,
      ),
      copy: NdButton(
        key: const ValueKey('assist-copy'),
        size: NdButtonSize.sm,
        variant: sideBySide ? NdButtonVariant.secondary : NdButtonVariant.ghost,
        glyph: NdGlyph.copy,
        onPressed: endpoint == null || !securityOnly && code == null
            ? null
            : () => securityOnly
                  ? _copy(endpoint, label)
                  : _copy('$endpoint\n$code', '$label和密码'),
        child: const Text('复制邀请信息'),
      ),
      settings: host != null && (_lan || host.directoryOrigin == null)
          ? NdButton(
              size: NdButtonSize.sm,
              variant: NdButtonVariant.ghost,
              onPressed: widget.onSettings,
              child: Text(_lan ? '监听网卡与端口' : '配置 ID 服务'),
            )
          : null,
      receiver: NdSwitch(
        label: _lan ? '接收局域网连接' : '接收 ID 连接',
        value: enabled,
        onChanged:
            host == null || settings == null || host.loading || host.applying
            ? null
            : (value) => widget.onReceiverChanged(
                settings.withLanListener(
                  lanAllowed: _lan ? value : null,
                  idReceiveDisabled: _lan ? null : !value,
                ),
              ),
      ),
      address: addressBox,
      password: passwordBox,
      access: enabled && notice != null
          ? compactNotice
                ? Tooltip(
                    message: notice,
                    child: InkWell(
                      onTap: widget.onPermissions ?? widget.onSettings,
                      child: Text(
                        '${settings.compactAccessNotice} · 修改权限',
                        style: NdTextStyle.caption.copyWith(
                          color: context.nd.accentText,
                        ),
                      ),
                    ),
                  )
                : Row(
                    spacing: NdSpace.xs,
                    children: [
                      Expanded(
                        child: Text(
                          notice,
                          style: NdTextStyle.caption.copyWith(
                            color: context.nd.textSecondary,
                          ),
                        ),
                      ),
                      NdButton(
                        size: NdButtonSize.sm,
                        variant: NdButtonVariant.ghost,
                        onPressed: widget.onPermissions ?? widget.onSettings,
                        child: const Text('修改权限'),
                      ),
                    ],
                  )
          : null,
      issue: issue,
    );
  }

  Widget _remote(double width, {bool sideBySide = false}) {
    final buttonSize = sideBySide ? NdButtonSize.sm : NdButtonSize.lg;
    final buttonHeight = sideBySide ? 34.0 : 40.0;
    final target = _targetField(width, height: buttonHeight);
    final connect = NdButton(
      key: const ValueKey('assist-connect'),
      variant: NdButtonVariant.accent,
      size: buttonSize,
      height: buttonHeight,
      glyph: NdGlyph.link,
      loading: widget.connecting,
      onPressed: _canConnect
          ? () => _connect(DeviceConnectionMode.control)
          : null,
      child: Text(widget.connecting ? '连接中…' : '发起远程控制'),
    );
    final files = NdButton(
      key: const ValueKey('assist-connect-files'),
      size: buttonSize,
      height: buttonHeight,
      glyph: sideBySide && width < 390 ? null : NdGlyph.transfer,
      onPressed: _canConnect && widget.canRequestFiles
          ? () => _connect(DeviceConnectionMode.files)
          : null,
      child: const Text('仅文件传输'),
    );
    final password = NdInput(
      fieldKey: const ValueKey('assist-password'),
      label: '连接密码',
      height: buttonHeight,
      hint: '请输入连接密码',
      controller: _password,
      focusNode: _passwordFocus,
      enabled: !widget.connecting,
      textInputAction: TextInputAction.go,
      obscureText: !_remotePasswordVisible,
      enableSuggestions: false,
      autocorrect: false,
      inputFormatters: [LengthLimitingTextInputFormatter(24)],
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => _connect(DeviceConnectionMode.control),
      suffix: _credentialAction(
        _remotePasswordVisible ? NdGlyph.eyeOff : NdGlyph.eye,
        _remotePasswordVisible ? '隐藏对方密码' : '显示对方密码',
        () => setState(() => _remotePasswordVisible = !_remotePasswordVisible),
      ),
    );
    final remember = SizedBox(
      height: buttonHeight,
      child: NdCheckbox(
        key: const ValueKey('assist-remember'),
        label: '记住密码',
        value: widget.rememberPasswords && _rememberPassword,
        onChanged: !widget.rememberPasswords || widget.connecting
            ? null
            : (value) => setState(() => _rememberPassword = value),
      ),
    );
    // Keep the field widths stable when larger system text needs more button space.
    final fontSize = NdTextStyle.button.fontSize!;
    final scale = MediaQuery.textScalerOf(context).scale(fontSize) / fontSize;
    final actionWidth = width / math.max(1.0, scale);
    return _RemoteCard(
      sideBySide: sideBySide,
      children: [
        if (!sideBySide && width >= 500)
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: NdSpace.md,
            children: [
              Expanded(flex: 13, child: target),
              Expanded(flex: 10, child: password),
            ],
          )
        else ...[
          target,
          password,
        ],
        if (!sideBySide && actionWidth >= 440)
          Row(
            spacing: NdSpace.sm,
            children: [remember, const Spacer(), files, connect],
          )
        else
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: NdSpace.sm,
            runSpacing: NdSpace.sm,
            children: [
              remember,
              Wrap(
                spacing: NdSpace.sm,
                runSpacing: NdSpace.sm,
                children: [files, connect],
              ),
            ],
          ),
      ],
    );
  }

  Widget _targetField(double width, {required double height}) => _lan
      ? _AssistField(
          label: '对方局域网 IP 与端口',
          child: Row(
            spacing: NdSpace.sm,
            children: [
              Expanded(
                child: NdInput(
                  fieldKey: const ValueKey('assist-ip'),
                  height: height,
                  controller: _address,
                  focusNode: _targetFocus,
                  inputFormatters: [LengthLimitingTextInputFormatter(100)],
                  enabled: !widget.connecting,
                  textInputAction: TextInputAction.next,
                  hint: '例如 192.168.1.108 或 [fd00::1]',
                  suffix: _targetAction(_address),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _passwordFocus.requestFocus(),
                ),
              ),
              SizedBox(
                width: width >= 380 ? 92 : 72,
                child: NdInput(
                  fieldKey: const ValueKey('assist-port'),
                  height: height,
                  controller: _port,
                  enabled: !widget.connecting,
                  textInputAction: TextInputAction.next,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(5),
                  ],
                  hint: '端口',
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _passwordFocus.requestFocus(),
                ),
              ),
            ],
          ),
        )
      : NdInput(
          fieldKey: const ValueKey('assist-id'),
          height: height,
          label: '对方的识别码',
          hint: '9 位数字（例如 731 048 295）',
          suffix: _targetAction(_id),
          controller: _id,
          focusNode: _targetFocus,
          enabled: !widget.connecting,
          textInputAction: TextInputAction.next,
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9 ]')),
            LengthLimitingTextInputFormatter(11),
          ],
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _passwordFocus.requestFocus(),
        );
}

String _displayAddress(String address, bool visible) {
  if (visible) return address;
  final ipv4 = address.split('.');
  if (ipv4.length == 4) return '${ipv4.first}.***.***.${ipv4.last}';
  final groups = address.split(':').where((part) => part.isNotEmpty).toList();
  return groups.length < 2 ? '[***]' : '[${groups.first}:***:${groups.last}]';
}

Widget _credentialAction(NdGlyph icon, String label, VoidCallback? activate) =>
    NdIconButton(
      glyph: icon,
      tooltip: label,
      size: NdButtonSize.sm,
      onPressed: activate,
    );
