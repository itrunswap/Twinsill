import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

Future<(bool, String)?> askTemporaryPassword(BuildContext context) =>
    NdModal.show<(bool, String)>(
      context,
      builder: (_) => const _TemporaryPasswordDialog(),
    );

class _TemporaryPasswordDialog extends StatefulWidget {
  const _TemporaryPasswordDialog();

  @override
  State<_TemporaryPasswordDialog> createState() =>
      _TemporaryPasswordDialogState();
}

class _TemporaryPasswordDialogState extends State<_TemporaryPasswordDialog> {
  static final _format = RegExp(r'^[A-Za-z0-9]{6}$');
  final _password = TextEditingController();
  bool _directory = true;
  bool _obscure = true;

  bool get _valid => _format.hasMatch(_password.text);

  void _submit() {
    if (_valid && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, (_directory, _password.text));
    }
  }

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '设置临时密码',
    width: NdModal.sm,
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: _valid ? _submit : null,
        child: const Text('保存'),
      ),
    ],
    child: SizedBox(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          NdSelect<bool>(
            label: '连接类型',
            value: _directory,
            options: const {true: '设备 ID', false: '局域网直连'},
            onChanged: (value) => setState(() => _directory = value ?? true),
          ),
          NdInput(
            controller: _password,
            autofocus: true,
            label: '临时密码',
            obscureText: _obscure,
            inputFormatters: [LengthLimitingTextInputFormatter(6)],
            mono: true,
            autocorrect: false,
            enableSuggestions: false,
            hint: '输入 6 位英文字母或数字',
            textInputAction: TextInputAction.done,
            suffix: NdIconButton(
              size: NdButtonSize.sm,
              tooltip: _obscure ? '显示输入的密码' : '隐藏输入的密码',
              glyph: _obscure ? NdGlyph.eye : NdGlyph.eyeOff,
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
    ),
  );
}
