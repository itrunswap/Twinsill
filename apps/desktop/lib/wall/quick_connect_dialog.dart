import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../assist/assist_page.dart';
import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/password_policy.dart';
import '../connection/target_validator.dart';
import '../devices/device_history.dart';
import '../lan/connection_password.dart';
import '../lan/native_desktop.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

typedef QuickConnectTarget = ({AssistTarget? input, RecentDevice? recent});

typedef WallConnectDevice = ({
  RecentDevice device,
  bool? online,
  bool joined,
  bool inWindow,
});

class QuickConnectDialog extends StatefulWidget {
  const QuickConnectDialog({
    super.key,
    required this.devices,
    required this.validator,
    required this.port,
    this.submitLabel = '连接设备',
    this.requestPassword = true,
    this.title = '快速连接设备',
    this.wallDevices,
  });

  final List<RecentDevice> devices;
  final TargetValidator? validator;
  final int port;
  final String submitLabel;
  final bool requestPassword;
  final String title;
  final List<WallConnectDevice>? wallDevices;

  @override
  State<QuickConnectDialog> createState() => _QuickConnectDialogState();
}

class _QuickConnectDialogState extends State<QuickConnectDialog> {
  final _id = TextEditingController();
  final _ip = TextEditingController();
  final _password = TextEditingController();
  late final _port = TextEditingController(text: widget.port.toString());
  final _selected = <SessionTarget>{};
  late bool _useAddress = widget.wallDevices?.isEmpty ?? true;
  bool _lan = false;
  bool _security = false;
  bool _obscure = true;

  bool get _batch => widget.wallDevices != null && !_useAddress;

  List<QuickConnectTarget> get _selection {
    if (!_batch) {
      return [if (_target case final target?) (input: target, recent: null)];
    }
    final available = {
      for (final choice in widget.wallDevices!)
        if (!choice.joined && !choice.inWindow)
          recentTarget(choice.device): choice.device,
    };
    return [
      for (final target in _selected)
        if (available[target] case final device?) (input: null, recent: device),
    ];
  }

  AssistTarget? get _target {
    final validator = widget.validator;
    if (validator == null ||
        widget.requestPassword && !isSecurityPassword(_password.text)) {
      return null;
    }
    if (!_lan) {
      final id = _id.text.replaceAll(' ', '');
      if (id.length != 9 || validator.checkDeviceId(id) != null) return null;
      return (
        lan: false,
        address: id,
        port: '0',
        code: _password.text,
        security: _security,
        remember: null,
      );
    }
    final endpoint = LanTarget.fromInput(
      _ip.text.trim(),
      int.tryParse(_port.text) ?? widget.port,
    );
    if (validator.checkLan(endpoint.address, endpoint.port) != null) {
      return null;
    }
    return (
      lan: true,
      address: endpoint.address,
      port: endpoint.port,
      code: _password.text,
      security: _security,
      remember: null,
    );
  }

  void _submit(List<QuickConnectTarget> targets) {
    if (targets.isNotEmpty) {
      Navigator.pop<List<QuickConnectTarget>>(context, targets);
    }
  }

  @override
  void dispose() {
    _id.dispose();
    _ip.dispose();
    _port.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selection = _selection;
    return NdModal(
      title: widget.title,
      actions: [
        NdButton(
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        NdButton(
          variant: NdButtonVariant.accent,
          onPressed: selection.isEmpty ? null : () => _submit(selection),
          child: Text(
            _batch ? '连接并加入屏幕墙 (${selection.length})' : widget.submitLabel,
          ),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          if (widget.wallDevices != null)
            NdSegmented<bool>(
              value: _useAddress,
              options: const {false: '批量选择已存设备', true: '输入设备代码 / LAN 地址'},
              onChanged: (useAddress) {
                if (_useAddress == useAddress) return;
                setState(() {
                  _useAddress = useAddress;
                  _password.clear();
                  _security = false;
                  _obscure = true;
                });
              },
            ),
          if (_batch)
            _savedDevices(widget.wallDevices!)
          else
            ..._addressFields(),
        ],
      ),
    );
  }

  Widget _savedDevices(List<WallConnectDevice> choices) {
    if (choices.isEmpty) {
      return const NdEmptyState(
        glyph: NdGlyph.desktop,
        title: '暂无已存设备',
        description: '可输入设备代码或局域网地址，将设备加入屏幕墙。',
      );
    }
    return Column(
      spacing: NdSpace.sm,
      children: [for (final choice in choices) _savedDevice(choice)],
    );
  }

  Widget _savedDevice(WallConnectDevice choice) {
    final device = choice.device;
    final target = recentTarget(device);
    return Row(
      spacing: NdSpace.sm,
      children: [
        Expanded(
          child: NdCheckbox(
            key: ValueKey(('wall-add-device', target)),
            label: formatDeviceId(device.label),
            subtitle: device.origin == null
                ? device.endpoint
                : formatDeviceId(device.address),
            value:
                !choice.joined &&
                !choice.inWindow &&
                _selected.contains(target),
            onChanged: choice.joined || choice.inWindow
                ? null
                : (checked) => setState(() {
                    if (checked) {
                      _selected.add(target);
                    } else {
                      _selected.remove(target);
                    }
                  }),
          ),
        ),
        NdBadge(
          switch (choice.online) {
            true => '在线',
            false => '离线',
            null => '状态未知',
          },
          dot: true,
          tone: choice.online == true ? NdBadgeTone.green : NdBadgeTone.neutral,
        ),
        if (choice.joined) const NdBadge('已加入', tone: NdBadgeTone.blue),
        if (choice.inWindow) const NdBadge('独立窗运行中', tone: NdBadgeTone.blue),
      ],
    );
  }

  List<Widget> _addressFields() => [
    if (widget.wallDevices == null && widget.devices.isNotEmpty)
      NdSelect<RecentDevice?>(
        label: '选择近期设备',
        value: null,
        options: {
          null: '选择设备',
          for (final device in widget.devices)
            device: formatDeviceId(device.label),
        },
        onChanged: (device) {
          if (device != null) {
            _submit([(input: null, recent: device)]);
          }
        },
      ),
    Align(
      alignment: Alignment.centerLeft,
      child: NdSegmented<bool>(
        value: _lan,
        options: const {false: '设备 ID', true: '局域网直连'},
        onChanged: (lan) {
          if (lan == _lan) return;
          setState(() {
            _password.clear();
            _lan = lan;
            _security = false;
            _obscure = true;
          });
        },
      ),
    ),
    if (_lan)
      Row(
        spacing: NdSpace.sm,
        children: [
          Expanded(child: _field(_ip, '局域网 IP', max: 100)),
          SizedBox(width: 92, child: _field(_port, '端口', max: 5, digits: true)),
        ],
      )
    else
      _field(_id, '设备识别码', max: 11),
    if (widget.requestPassword)
      NdInput(
        controller: _password,
        inputFormatters: [LengthLimitingTextInputFormatter(24)],
        mono: true,
        obscureText: _obscure,
        enableSuggestions: false,
        autocorrect: false,
        label: '临时密码或安全密码',
        suffix: NdIconButton(
          size: NdButtonSize.sm,
          tooltip: _obscure ? '显示输入的密码' : '隐藏输入的密码',
          glyph: _obscure ? NdGlyph.eye : NdGlyph.eyeOff,
          onPressed: () => setState(() => _obscure = !_obscure),
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _submit(_selection),
      ),
    if (widget.requestPassword && isTemporaryPassword(_password.text))
      SecurityPasswordChoice(
        value: _security,
        onChanged: (value) => setState(() => _security = value),
      ),
  ];

  Widget _field(
    TextEditingController controller,
    String label, {
    required int max,
    bool digits = false,
  }) => NdInput(
    controller: controller,
    textInputAction: TextInputAction.next,
    label: label,
    inputFormatters: [
      if (digits) FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(max),
    ],
    onChanged: (_) => setState(() {}),
  );
}
