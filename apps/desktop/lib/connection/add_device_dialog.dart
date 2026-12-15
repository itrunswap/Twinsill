part of 'add_device_dialogs.dart';

class AddDeviceDialog extends StatefulWidget {
  const AddDeviceDialog({
    super.key,
    this.title = '添加设备',
    this.submitLabel = '添加并连接',
    this.initialLan = false,
    this.initialAddress = '',
    required this.validator,
    this.defaultPort = 53980,
    this.requestPassword = true,
    this.allowRememberPassword = true,
    this.showGroup = true,
    this.onSwitchToRecent,
  });

  final String title, submitLabel, initialAddress;
  final bool initialLan, requestPassword, allowRememberPassword, showGroup;
  final TargetValidator? validator;
  final int defaultPort;
  final VoidCallback? onSwitchToRecent;

  @override
  State<AddDeviceDialog> createState() => _AddDeviceDialogState();
}

class _AddDeviceDialogState extends State<AddDeviceDialog> {
  late bool _lan = widget.initialLan;
  late final _id = TextEditingController(
    text: widget.initialLan ? '' : _formatId(widget.initialAddress),
  );
  late final _ip = TextEditingController(
    text: widget.initialLan ? widget.initialAddress : '',
  );
  late final _port = TextEditingController(text: widget.defaultPort.toString());
  final _password = TextEditingController();
  final _group = TextEditingController();
  bool _security = false, _obscure = true;
  late bool _remember = widget.allowRememberPassword;

  @override
  void didUpdateWidget(AddDeviceDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.allowRememberPassword) _remember = false;
  }

  static String _formatId(String raw) {
    final digits = raw.replaceAll(RegExp(r'\s'), '');
    return digits.replaceAllMapped(
      RegExp(r'\d{3}(?=\d)'),
      (match) => '${match[0]} ',
    );
  }

  static String _pastedId(String text) {
    final firstLine = text.trim().split(RegExp(r'[\r\n]')).first;
    final digits = firstLine.replaceAll(RegExp(r'\D'), '');
    return digits.length > 9 ? digits.substring(0, 9) : digits;
  }

  static TextEditingValue _editId(TextEditingValue old, TextEditingValue next) {
    // EditableText can strip line breaks before running formatters. Never
    // include digits from the password following a complete nine-digit ID.
    final selection = old.selection;
    final removed = selection.isValid ? selection.end - selection.start : 0;
    final inserted = next.text.length - old.text.length + removed;
    if (inserted > 1 &&
        selection.isValid &&
        next.text.startsWith(old.text.substring(0, selection.start)) &&
        next.text.endsWith(old.text.substring(selection.end)) &&
        selection.start + inserted <= next.text.length) {
      final pasted = next.text.substring(
        selection.start,
        selection.start + inserted,
      );
      final id = _pastedId(pasted);
      if (id.isEmpty) return old;
      if (id.length == 9) {
        final text = _formatId(id);
        return TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
      next = old
          .replaced(selection, id)
          .copyWith(
            selection: TextSelection.collapsed(
              offset: selection.start + id.length,
            ),
          );
    }
    final digits = next.text.replaceAll(RegExp(r'\s'), '');
    if (!RegExp(r'^\d{0,9}$').hasMatch(digits)) return old;
    final text = _formatId(digits);
    final offset = next.selection.extentOffset;
    final before = offset < 0
        ? text
        : _formatId(next.text.substring(0, offset));
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: before.length),
    );
  }

  late String _lastIp = widget.initialLan ? widget.initialAddress : '';
  int _pasteRevision = 0;

  void _addressChanged(String value) {
    _pasteRevision++;
    if (_lan) {
      // Keep the caret in the IP field during ordinary IPv6 typing. A
      // paste can also replace an existing endpoint of the same length.
      if (value.length > _lastIp.length + 1 || !value.startsWith(_lastIp)) {
        _splitEndpoint(value);
      }
      _lastIp = _ip.text;
    }
    setState(() {});
  }

  void _splitEndpoint(String value) {
    final target = LanTarget.fromFields(value, '');
    if (target.address != value && RegExp(r'^\d{1,5}$').hasMatch(target.port)) {
      _ip.text = target.address;
      _port.text = target.port;
    }
  }

  Future<void> _paste() async {
    final revision = ++_pasteRevision;
    final lan = _lan;
    final ClipboardData? data;
    try {
      data = await Clipboard.getData(Clipboard.kTextPlain);
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    final text = data?.text?.trim();
    if (!mounted ||
        revision != _pasteRevision ||
        text == null ||
        text.isEmpty) {
      return;
    }
    if (lan) {
      _ip.text = text.characters.take(100).toString();
      _splitEndpoint(_ip.text);
      _lastIp = _ip.text;
    } else {
      final id = _pastedId(text);
      if (id.isEmpty) return;
      final formatted = _formatId(id);
      _id.value = TextEditingValue(
        text: formatted,
        selection: TextSelection.collapsed(offset: formatted.length),
      );
    }
    setState(() {});
  }

  AssistTarget? get _target {
    final validator = widget.validator;
    if (validator == null ||
        widget.requestPassword && !isSecurityPassword(_password.text)) {
      return null;
    }
    final target = LanTarget.fromFields(_ip.text, _port.text);
    final address = _lan ? target.address : _id.text.replaceAll(' ', '');
    final port = int.tryParse(target.port);
    if (_lan
        ? address.isEmpty ||
              port == null ||
              port < 1 ||
              port > 65535 ||
              validator.checkLan(address, target.port) != null
        : address.length != 9 || validator.checkDeviceId(address) != null) {
      return null;
    }
    return (
      lan: _lan,
      address: address,
      port: _lan ? target.port : '0',
      code: _password.text,
      security: _security,
      remember:
          widget.requestPassword && widget.allowRememberPassword && _remember,
    );
  }

  void _submit() {
    if (_target case final target?) {
      Navigator.pop(
        context,
        AddDeviceSelection.input(target, group: _groupName(_group)),
      );
    }
  }

  @override
  void dispose() {
    _id.dispose();
    _ip.dispose();
    _port.dispose();
    _password.dispose();
    _group.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final address = Actions(
      actions: {
        PasteTextIntent: CallbackAction<PasteTextIntent>(
          onInvoke: (_) {
            unawaited(_paste());
            return null;
          },
        ),
      },
      child: NdInput(
        key: ValueKey(_lan ? 'ip' : 'id'),
        controller: _lan ? _ip : _id,
        label: _lan ? '远端 IP 与端口' : '设备 ID',
        height: 36,
        hint: _lan ? '192.168.1.108' : '9 位设备 ID（例如 731 048 295）',
        autofocus: true,
        inputFormatters: [
          if (_lan)
            LengthLimitingTextInputFormatter(100)
          else
            TextInputFormatter.withFunction(_editId),
        ],
        suffix: NdIconButton(
          size: NdButtonSize.sm,
          tooltip: '粘贴',
          glyph: NdGlyph.paste,
          onPressed: _paste,
        ),
        onChanged: _addressChanged,
        onSubmitted: (_) => _submit(),
      ),
    );
    return NdModal(
      width: 448,
      title: widget.title,
      actions: [
        _Actions(
          widget.submitLabel,
          _target == null ? null : _submit,
          '← 从近期连接选择',
          widget.onSwitchToRecent,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          NdSegmented<bool>(
            expanded: true,
            value: _lan,
            options: const {false: '设备 ID', true: '局域网 IP'},
            onChanged: (lan) {
              if (lan == _lan) return;
              setState(() {
                _pasteRevision++;
                _lan = lan;
                _password.clear();
                _security = false;
                _obscure = true;
              });
            },
          ),
          if (!_lan)
            address
          else
            Row(
              spacing: NdSpace.sm,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(child: address),
                SizedBox(
                  width: 92,
                  child: NdInput(
                    controller: _port,
                    height: 36,
                    hint: '端口',
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(5),
                    ],
                    onChanged: (_) => setState(() => _pasteRevision++),
                    onSubmitted: (_) => _submit(),
                  ),
                ),
              ],
            ),
          if (widget.requestPassword)
            NdInput(
              controller: _password,
              height: 36,
              inputFormatters: [LengthLimitingTextInputFormatter(24)],
              obscureText: _obscure,
              enableSuggestions: false,
              autocorrect: false,
              label: '密码',
              hint: '设备连接密码',
              suffix: NdIconButton(
                size: NdButtonSize.sm,
                tooltip: _obscure ? '显示密码' : '隐藏密码',
                glyph: _obscure ? NdGlyph.eye : NdGlyph.eyeOff,
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
              onChanged: (_) => setState(() => _security = false),
              onSubmitted: (_) => _submit(),
            ),
          if (widget.showGroup) _GroupInput(_group, _submit),
          if (widget.requestPassword)
            Row(
              children: [
                Expanded(
                  child: NdCheckbox(
                    label: '记住密码',
                    value: widget.allowRememberPassword && _remember,
                    onChanged: widget.allowRememberPassword
                        ? (value) => setState(() => _remember = value)
                        : null,
                  ),
                ),
                if (isTemporaryPassword(_password.text))
                  SecurityPasswordChoice(
                    value: _security,
                    onChanged: (value) => setState(() => _security = value),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
