import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/connection_attempt.dart';
import '../connection/device_id.dart';
import '../connection/password_policy.dart';
import '../connection/session_permissions.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'native_collaboration.dart' show isFileDelivery;

final class ConnectionPassword {
  const ConnectionPassword({
    required this.code,
    required this.control,
    required this.remember,
    required this.stored,
    required this.capabilities,
    this.cloudTicket,
    this.deviceAuthorization = false,
  });

  factory ConnectionPassword.request({
    required DesktopPermissions permissions,
    required bool offersCollaboration,
    String code = '',
    bool remember = false,
    bool stored = false,
    int? cloudTicket,
  }) => ConnectionPassword(
    cloudTicket: cloudTicket,
    code: stored ? '' : code,
    control: permissions.outgoing.control,
    remember: remember || stored,
    stored: stored,
    // Reconnects may come from an older session window's saved profile.
    // Standalone file requests never request keyboard/mouse control.
    capabilities: !offersCollaboration
        ? 0
        : permissions.outgoing.control
        ? permissions.outgoing.desktopCapabilities
        : permissions.outgoing.effectiveCapabilities,
    deviceAuthorization: offersCollaboration && permissions.deviceAuthorization,
  );

  final String code;
  final int? cloudTicket;
  final bool control, remember, stored;
  final bool deviceAuthorization;
  final int capabilities;

  // A stored request has no manual password to fall back to.
  ConnectionPassword? withSavePolicy(bool enabled) {
    if (enabled) return this;
    if (stored) return null;
    if (!remember) return this;
    return ConnectionPassword(
      code: code,
      control: control,
      remember: false,
      stored: false,
      capabilities: capabilities,
      deviceAuthorization: deviceAuthorization,
    );
  }
}

Future<ConnectionPassword?> askConnectionPassword(
  BuildContext context, {
  ConnectionAttempt? attempt,
  required String target,
  required bool saved,
  required bool offersCollaboration,
  bool videoEnabled = true,
  bool allowRemember = true,
  ValueListenable<bool>? passwordPolicy,
  DesktopPermissions permissions = const DesktopPermissions(),
}) {
  Widget dialog(bool enabled) => _PasswordDialog(
    target: target,
    saved: saved && allowRemember && enabled,
    allowRemember: allowRemember && enabled,
    offersCollaboration: offersCollaboration,
    videoEnabled: videoEnabled,
    permissions: permissions,
  );
  return (attempt ?? ConnectionAttempt()).show<ConnectionPassword>(
    context,
    builder: (_) => passwordPolicy == null
        ? dialog(true)
        : ValueListenableBuilder<bool>(
            valueListenable: passwordPolicy,
            builder: (_, enabled, _) => dialog(enabled),
          ),
  );
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({
    required this.target,
    required this.saved,
    required this.offersCollaboration,
    required this.videoEnabled,
    required this.allowRemember,
    required this.permissions,
  });

  final String target;
  final bool saved, offersCollaboration, allowRemember, videoEnabled;
  final DesktopPermissions permissions;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _code = TextEditingController();
  final _focus = FocusNode();
  late bool _stored = widget.saved;
  late bool _remember = widget.saved;
  bool _obscure = true;
  bool get _valid => _stored || isConnectionPassword(_code.text);

  @override
  void didUpdateWidget(_PasswordDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.saved) _stored = false;
    if (!widget.allowRemember) _remember = false;
  }

  void _submit() {
    if (!_valid) return;
    Navigator.pop(
      context,
      ConnectionPassword.request(
        permissions: widget.permissions,
        offersCollaboration: widget.offersCollaboration,
        code: _code.text,
        remember: widget.allowRemember && _remember,
        stored: _stored,
      ),
    );
  }

  @override
  void dispose() {
    _code.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '输入连接密码',
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: _valid ? _submit : null,
        child: const Text('确认连接'),
      ),
    ],
    child: SizedBox(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          Text(
            formatDeviceId(widget.target),
            style: NdTextStyle.caption.merge(NdTextStyle.tnum),
          ),
          if (_stored)
            Wrap(
              spacing: NdSpace.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('使用已保存的密码'),
                NdButton(
                  variant: NdButtonVariant.ghost,
                  onPressed: () {
                    setState(() => _stored = false);
                    _focus.requestFocus();
                  },
                  child: const Text('重新输入'),
                ),
              ],
            ),
          if (!_stored) ...[
            NdInput(
              fieldKey: const ValueKey('connection-password'),
              controller: _code,
              focusNode: _focus,
              autofocus: true,
              obscureText: _obscure,
              textInputAction: TextInputAction.go,
              autocorrect: false,
              enableSuggestions: false,
              inputFormatters: [LengthLimitingTextInputFormatter(24)],
              label: '连接密码',
              mono: true,
              suffix: NdIconButton(
                size: NdButtonSize.sm,
                tooltip: _obscure ? '显示输入的密码' : '隐藏输入的密码',
                onPressed: () {
                  setState(() => _obscure = !_obscure);
                  _focus.requestFocus();
                },
                glyph: _obscure ? NdGlyph.eye : NdGlyph.eyeOff,
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
            if (widget.allowRemember)
              NdCheckbox(
                label: '记住密码',
                value: _remember,
                onChanged: (value) => setState(() => _remember = value),
              ),
            if (widget.saved)
              Align(
                alignment: Alignment.centerLeft,
                child: NdButton(
                  variant: NdButtonVariant.ghost,
                  onPressed: () => setState(() => _stored = true),
                  child: const Text('改用已保存的密码'),
                ),
              ),
          ],
          Text(switch (widget.videoEnabled) {
            false
                when isFileDelivery(widget.permissions.outgoing.capabilities) =>
              '仅请求对方接收所选文件或文件夹',
            false => '将请求文件传输权限',
            true when widget.permissions.outgoing.control => '将请求远程控制',
            true => '将请求观看桌面',
          }, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    ),
  );
}
