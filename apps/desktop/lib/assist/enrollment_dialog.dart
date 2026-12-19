import 'package:flutter/material.dart';

import '../lan/host_controller.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

class EnrollmentKeyField extends StatefulWidget {
  const EnrollmentKeyField({
    super.key,
    required this.controller,
    this.optional = false,
    this.enabled = true,
    this.onSubmit,
  });
  final TextEditingController controller;
  final bool optional, enabled;
  final VoidCallback? onSubmit;

  @override
  State<EnrollmentKeyField> createState() => _EnrollmentKeyFieldState();
}

class _EnrollmentKeyFieldState extends State<EnrollmentKeyField> {
  bool _hidden = true;

  @override
  Widget build(BuildContext context) => NdInput(
    fieldKey: const ValueKey('directory-enrollment-key'),
    label: widget.optional ? '注册密钥（可选）' : '注册密钥',
    hint: '由 ID 服务管理员提供',
    enabled: widget.enabled,
    controller: widget.controller,
    autofocus: !widget.optional,
    obscureText: _hidden,
    autocorrect: false,
    enableSuggestions: false,
    textInputAction: TextInputAction.done,
    onSubmitted: (_) => widget.onSubmit?.call(),
    suffix: NdIconButton(
      size: NdButtonSize.sm,
      tooltip: _hidden ? '显示注册密钥' : '隐藏注册密钥',
      glyph: _hidden ? NdGlyph.eye : NdGlyph.eyeOff,
      onPressed: () => setState(() => _hidden = !_hidden),
    ),
  );
}

Future<void> showEnrollmentDialog(
  BuildContext context,
  HostController host,
) async {
  final origin = host.directoryOrigin;
  final generation = host.enrollmentGeneration;
  if (origin == null ||
      !host.needsEnrollment ||
      host.enrollmentDialogVisible ||
      host.enrolling) {
    return;
  }
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = NdModal.route<void>(
    context,
    builder: (_) => _EnrollmentDialog(host: host, origin: origin),
  );
  void dismiss() {
    if (route.isActive &&
        (host.directoryOrigin != origin ||
            host.enrollmentGeneration != generation ||
            host.directoryStatus == null ||
            host.directoryStatus == 'online' ||
            host.directoryStatus == 'incompatible' ||
            host.directoryStatus == 'revoked')) {
      navigator.removeRoute(route);
    }
  }

  host.setEnrollmentDialog(true);
  host.addListener(dismiss);
  try {
    await navigator.push(route);
  } finally {
    host.removeListener(dismiss);
    host.setEnrollmentDialog(false);
  }
}

class _EnrollmentDialog extends StatefulWidget {
  const _EnrollmentDialog({required this.host, required this.origin});
  final HostController host;
  final String origin;
  @override
  State<_EnrollmentDialog> createState() => _EnrollmentDialogState();
}

class _EnrollmentDialogState extends State<_EnrollmentDialog> {
  final _key = TextEditingController();
  String? _error;

  Future<void> _submit() async {
    final host = widget.host;
    if (!host.needsEnrollment || host.enrolling) return;
    final value = _key.text;
    _key.clear();
    setState(() => _error = null);
    final error = await host.enrollDirectory(widget.origin, value);
    if (mounted) setState(() => _error = error);
  }

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.host,
    builder: (context, _) {
      final host = widget.host;
      final enabled = host.needsEnrollment && !host.enrolling;
      final message =
          _error ??
          host.registrationIssue ??
          (host.directoryStatus == 'offline' ? '连接中断，正在重新连接 ID 服务…' : null);
      return NdModal(
        title: '注册这台设备',
        width: NdModal.md,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('稍后设置'),
          ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: enabled ? _submit : null,
            child: Text(enabled ? '注册设备' : '正在连接…'),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.md,
          children: [
            Text(widget.origin, style: NdTextStyle.body),
            const Text(
              '首次获取设备 ID 需要注册密钥。请确认上方服务器地址，密钥仅用于本次注册。',
              style: NdTextStyle.caption,
            ),
            EnrollmentKeyField(
              controller: _key,
              enabled: enabled,
              onSubmit: _submit,
            ),
            if (message != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  message,
                  style: NdTextStyle.caption.copyWith(
                    color: context.nd.dangerText,
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );
}
