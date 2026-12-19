part of 'settings_page.dart';

class _LanPortSetting extends StatefulWidget {
  const _LanPortSetting({
    required this.port,
    required this.enabled,
    required this.onApply,
  });

  final int port;
  final bool enabled;
  final Future<void> Function(int) onApply;

  @override
  State<_LanPortSetting> createState() => _LanPortSettingState();
}

class _LanPortSettingState extends State<_LanPortSetting> {
  late final _port = TextEditingController(text: widget.port.toString());
  bool _applying = false;
  String? _issue;

  @override
  void didUpdateWidget(_LanPortSetting oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.port != widget.port) {
      _port.text = widget.port.toString();
      _issue = null;
    }
  }

  Future<void> _apply() async {
    if (!widget.enabled || _applying) return;
    final value = int.tryParse(_port.text.trim());
    if (value == null || value < 1 || value > 65535) {
      setState(() => _issue = '本机监听端口须为 1–65535。');
      return;
    }
    if (value == widget.port) return;
    setState(() {
      _issue = null;
      _applying = true;
    });
    try {
      await widget.onApply(value);
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  @override
  void dispose() {
    _port.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled && !_applying;
    return _SettingRow(
      title: '本机监听端口',
      description: '填写 1–65535 之间的端口后应用。',
      control: SizedBox(
        width: 248,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: NdSpace.xs,
          children: [
            Wrap(
              spacing: NdSpace.sm,
              runSpacing: NdSpace.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 128,
                  child: Semantics(
                    label: '本机监听端口',
                    child: _PortField(
                      fieldKey: const ValueKey('settings-lan-port'),
                      controller: _port,
                      enabled: enabled,
                      onChanged: (_) {
                        if (_issue != null) setState(() => _issue = null);
                      },
                    ),
                  ),
                ),
                NdButton(
                  variant: NdButtonVariant.accent,
                  onPressed: enabled ? _apply : null,
                  child: const Text('应用端口'),
                ),
              ],
            ),
            if (_issue case final issue?)
              Semantics(
                liveRegion: true,
                child: Text(
                  issue,
                  style: NdTextStyle.caption.copyWith(
                    color: context.nd.dangerText,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SelfHostedSettings extends StatefulWidget {
  const _SelfHostedSettings({
    required this.host,
    required this.enabled,
    required this.suggestedDirectory,
    required this.onSave,
  });

  final HostController? host;
  final bool enabled;
  final String? suggestedDirectory;
  final Future<void> Function(DesktopSettings) onSave;

  @override
  State<_SelfHostedSettings> createState() => _SelfHostedSettingsState();
}

class _SelfHostedSettingsState extends State<_SelfHostedSettings> {
  bool _saving = false, _testing = false;
  (String origin, String message, bool ok)? _testResult;

  bool get _enabled => widget.enabled && !_saving;
  String? get _origin {
    final host = widget.host;
    return host?.settings.activeDirectory(host.defaultDirectory);
  }

  Future<void> _save(DesktopSettings Function(DesktopSettings) update) async {
    final host = widget.host;
    if (!_enabled || host == null) return;
    setState(() {
      _saving = true;
      _testResult = null;
    });
    try {
      await widget.onSave(update(host.settingsDraft));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _toggle(bool custom) async {
    final directory = widget.host?.settingsDraft.directory ?? '';
    if (custom && normalizeDirectoryOrigin(directory) == null) {
      await _editDirectory(enable: true);
    } else {
      await _save(
        (settings) => settings.withLanListener(useSelfHosted: custom),
      );
    }
  }

  Future<void> _editDirectory({bool enable = false}) async {
    final host = widget.host!;
    final initial = host.settingsDraft.directory;
    final value = await NdModal.show<({String origin, String key})>(
      context,
      builder: (_) => _SelfHostedDialog(origin: initial),
    );
    if (!mounted || value == null) return;
    await _save(
      (settings) => settings.withLanListener(
        directory: value.origin,
        useSelfHosted: enable ? true : null,
      ),
    );
    if (!mounted || value.key.isEmpty) return;
    if (host.directoryOrigin != value.origin || host.hasDeferredSettings) {
      NdToastOverlay.show(context, '此地址尚未生效。启用后可在「注册密钥」中填写。');
      return;
    }
    final issue = await host.enrollDirectory(value.origin, value.key);
    if (mounted && issue != null) {
      NdToastOverlay.show(context, issue, tone: NdBadgeTone.danger);
    }
  }

  Future<void> _applySuggested(String origin) => _save((settings) {
    final custom =
        origin != normalizeDirectoryOrigin(widget.host!.defaultDirectory);
    return settings.withLanListener(
      useSelfHosted: custom,
      directory: custom ? origin : null,
    );
  });

  Future<void> _test() async {
    final host = widget.host;
    final origin = _origin;
    if (host == null || origin == null || !_enabled || _testing) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final issue = await host.checkDirectory(origin);
      if (mounted && origin == _origin) {
        _testResult = (
          origin,
          issue ?? '邻窗 Twinsill 目录已就绪，协议版本兼容。',
          issue == null,
        );
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final origin = _origin;
    final suggested = normalizeDirectoryOrigin(widget.suggestedDirectory ?? '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingRow(
          title: '使用自托管服务',
          description: '开启后，设备 ID 连接使用你配置的目录服务。',
          control: NdSwitch(
            label: '使用自托管服务',
            value: widget.host?.settingsDraft.useSelfHosted == true,
            onChanged: _enabled ? _toggle : null,
          ),
        ),
        Divider(height: 1, color: context.nd.border),
        _SettingRow(
          title: '当前生效的目录服务',
          description: origin ?? '尚未配置 ID 服务。',
          control: Wrap(
            spacing: NdSpace.sm,
            runSpacing: NdSpace.sm,
            children: [
              NdButton(
                onPressed: _enabled ? _editDirectory : null,
                child: const Text('编辑地址'),
              ),
              NdButton(
                onPressed: _enabled && !_testing && origin != null
                    ? _test
                    : null,
                child: Text(_testing ? '正在测试…' : '测试连接'),
              ),
            ],
          ),
        ),
        if (widget.host case final host? when origin != null) ...[
          Divider(height: 1, color: context.nd.border),
          _SettingRow(
            title: '注册密钥',
            description:
                host.registrationIssue ??
                switch (host.directoryStatus) {
                  'online' => '本机已注册，无需再次填写。',
                  'enrollment_required' => '首次注册需要密钥，仅用于本次注册。',
                  _ => '首次注册时按 ID 服务要求填写。',
                },
            control: NdButton(
              onPressed: _enabled && host.needsEnrollment && !host.enrolling
                  ? () => showEnrollmentDialog(context, host)
                  : null,
              child: const Text('填写密钥'),
            ),
          ),
        ],
        if (_testResult case (final tested, final status, final ok)
            when tested == origin)
          Semantics(
            liveRegion: true,
            child: Text(
              status,
              style: NdTextStyle.caption.copyWith(
                color: ok ? context.nd.greenText : context.nd.dangerText,
              ),
            ),
          ),
        if (suggested != null) ...[
          Divider(height: 1, color: context.nd.border),
          _SettingRow(
            title: '本次连接请求的目录服务',
            description: suggested,
            control: NdButton(
              variant: NdButtonVariant.accent,
              onPressed: _enabled ? () => _applySuggested(suggested) : null,
              child: const Text('切换并继续连接'),
            ),
          ),
        ],
      ],
    );
  }
}

class _FileAccessSetting extends StatefulWidget {
  const _FileAccessSetting({
    required this.host,
    required this.config,
    required this.enabled,
    required this.onChanged,
  });

  final HostController? host;
  final DesktopSettings config;
  final bool enabled;
  final Future<void> Function(DesktopSettings) onChanged;

  @override
  State<_FileAccessSetting> createState() => _FileAccessSettingState();
}

class _FileAccessSettingState extends State<_FileAccessSetting> {
  bool _choosingFolder = false;

  @override
  void didUpdateWidget(_FileAccessSetting oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.config.fileAccessScope != oldWidget.config.fileAccessScope ||
        widget.config.shareRoot != oldWidget.config.shareRoot) {
      _choosingFolder = false;
    }
  }

  Future<void> _select(FileAccessScope scope) async {
    final previous = widget.config;
    if (scope == FileAccessScope.shareRoot) {
      // Keep the current scope in effect until a non-empty path is saved.
      setState(() => _choosingFolder = true);
      return;
    }
    if (previous.fileAccessScope == scope) {
      setState(() => _choosingFolder = false);
      return;
    }
    final confirmed = await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '允许浏览本机全部目录？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('开启全盘访问'),
          ),
        ],
        child: Text(
          previous.permissions.allowFileChanges
              ? '获准的设备可访问本机账号可用的所有目录，也可覆盖、改名和删除文件。'
              : '获准的设备可访问本机账号可用的所有目录。保留原有读写限制。',
        ),
      ),
    );
    if (!mounted || confirmed != true || !widget.enabled) return;
    // Merge unrelated changes made while the modal was open, but never
    // approve a different set of file rights with an outdated confirmation.
    final latest = widget.host?.settingsDraft ?? widget.config;
    if (latest.fileAccessScope != previous.fileAccessScope ||
        latest.approvalPolicy != previous.approvalPolicy ||
        latest.permissions.allowFileChanges !=
            previous.permissions.allowFileChanges ||
        (latest.permissions.incoming.capabilities ^
                    previous.permissions.incoming.capabilities) &
                HostRequest.transferMask !=
            0) {
      NdToastOverlay.show(context, '文件访问设置已变化，请重新确认。');
      return;
    }
    await widget.onChanged(latest.withLanListener(fileAccessScope: scope));
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final folder = config.fileAccessScope == FileAccessScope.shareRoot;
    final host = widget.host;
    final issue = folder && host != null && !host.hasDeferredSettings
        ? host.shareIssue
        : null;
    final pending = _choosingFolder && !folder;
    final description = switch (config.fileAccessScope) {
      FileAccessScope.askEachTime => '沿用旧设置，每次访问仍需本机同意。选择范围后生效。',
      FileAccessScope.shareRoot when config.shareRoot.trim().isEmpty =>
        '尚未设置共享目录，仍需逐次确认。',
      FileAccessScope.shareRoot => '仅共享所选文件夹及其子目录。',
      FileAccessScope.fullSystem => '可访问本机账号可用的目录。',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingRow(
          title: '文件访问范围',
          description: issue ?? description,
          control: NdSegmented<FileAccessScope>(
            key: const ValueKey('receiver-file-access-scope'),
            value: pending ? FileAccessScope.shareRoot : config.fileAccessScope,
            options: const {
              FileAccessScope.fullSystem: '全部目录',
              FileAccessScope.shareRoot: '指定文件夹',
            },
            onChanged: widget.enabled ? _select : null,
          ),
        ),
        if (issue != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: NdButton(
              onPressed: widget.enabled ? () => widget.onChanged(config) : null,
              child: const Text('重试共享'),
            ),
          ),
        if (folder || pending)
          _FolderSetting(
            key: ValueKey(config.shareRoot),
            initial: config.shareRoot,
            label: '被控端文件共享目录',
            description: pending
                ? '保存目录后才会限制访问范围，保存前仍使用原设置。'
                : '仅限制文件传输，不限制对方通过远程键鼠操作本机。',
            enabled: widget.enabled,
            pending: pending,
            onSave: (path) => widget.onChanged(
              config.withLanListener(
                fileAccessScope: FileAccessScope.shareRoot,
                shareRoot: path,
              ),
            ),
          ),
      ],
    );
  }
}

class _FolderSetting extends StatefulWidget {
  const _FolderSetting({
    super.key,
    required this.initial,
    required this.label,
    required this.description,
    required this.enabled,
    required this.pending,
    required this.onSave,
  });

  final String initial, label, description;
  final bool enabled, pending;
  final Future<void> Function(String) onSave;

  @override
  State<_FolderSetting> createState() => _FolderSettingState();
}

class _FolderSettingState extends State<_FolderSetting> {
  late final _path = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  Future<void> _browse() async {
    try {
      final value = await NativePreview.selectDirectory();
      if (mounted && value != null) _path.text = value;
    } on PlatformException {
      _directoryIssue();
    } on MissingPluginException {
      _directoryIssue();
    }
  }

  void _directoryIssue() {
    if (mounted) {
      NdToastOverlay.show(
        context,
        '无法选择目录，请手动填写完整路径。',
        tone: NdBadgeTone.danger,
      );
    }
  }

  @override
  Widget build(BuildContext context) => FocusTraversalGroup(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: NdSpace.sm,
      children: [
        NdInput(
          controller: _path,
          enabled: widget.enabled,
          label: widget.label,
        ),
        Text(
          widget.description,
          style: NdTextStyle.caption.copyWith(color: context.nd.textSecondary),
        ),
        Wrap(
          spacing: NdSpace.sm,
          runSpacing: NdSpace.sm,
          children: [
            NdButton(
              variant: NdButtonVariant.secondary,
              onPressed: widget.enabled ? _browse : null,
              child: const Text('选择目录'),
            ),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _path,
              builder: (_, value, _) => NdButton(
                variant: NdButtonVariant.accent,
                onPressed:
                    widget.enabled &&
                        value.text.trim().isNotEmpty &&
                        (widget.pending || value.text.trim() != widget.initial)
                    ? () => widget.onSave(value.text.trim())
                    : null,
                child: const Text('保存目录'),
              ),
            ),
          ],
        ),
      ],
    ),
  );
}

Future<bool> applyReceiverSettings(
  BuildContext context,
  HostController host,
  DesktopSettings settings,
) async {
  var afterSession = false;
  final previous = host.settings;
  final fileSettingsChanged =
      (settings.approvalPolicy == ApprovalPolicy.passwordAccess) !=
          (previous.approvalPolicy == ApprovalPolicy.passwordAccess) ||
      settings.fileAccessScope != previous.fileAccessScope ||
      settings.shareRoot != previous.shareRoot ||
      settings.downloadRoot != previous.downloadRoot ||
      settings.permissions.allowFileChanges !=
          previous.permissions.allowFileChanges ||
      (settings.permissions.incoming.capabilities ^
                  previous.permissions.incoming.capabilities) &
              HostRequest.transferMask !=
          0;
  // A file boundary change takes effect immediately. If an older draft also
  // contains a disruptive listener change, still ask before applying both.
  if (host.affectsCurrentSession(settings, ignoreFileAccess: true)) {
    final choice = await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '应用接收设置',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          if (!fileSettingsChanged)
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('会话结束后应用'),
            ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('立即应用'),
          ),
        ],
        child: Text(
          fileSettingsChanged
              ? '文件管理和其他待生效设置将一起应用，会断开受影响的来访会话。'
              : '立即应用将断开受影响的来访会话。也可以等待会话结束。',
        ),
      ),
    );
    if (!context.mounted || choice == null) return false;
    afterSession = choice;
  }
  final issue = await host.saveSettings(settings, afterSession: afterSession);
  if (context.mounted && (issue != null || afterSession)) {
    NdToastOverlay.show(
      context,
      issue ?? '会话结束后应用设置。',
      tone: issue == null ? NdBadgeTone.neutral : NdBadgeTone.danger,
    );
  }
  return issue == null;
}

class _SelfHostedDialog extends StatefulWidget {
  const _SelfHostedDialog({required this.origin});

  final String origin;

  @override
  State<_SelfHostedDialog> createState() => _SelfHostedDialogState();
}

class _SelfHostedDialogState extends State<_SelfHostedDialog> {
  final _key = TextEditingController();
  late final _uri = Uri.tryParse(widget.origin);
  late final _server = TextEditingController(text: _editableAddress(_uri));
  late final _port = TextEditingController(
    text: _uri?.hasPort == true ? _uri!.port.toString() : '',
  );
  String? _error;

  static String _editableAddress(Uri? uri) {
    if (uri == null || uri.host.isEmpty) return '';
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return uri.scheme == 'http' ? 'http://$host' : host;
  }

  void _confirm() {
    final origin = directoryOriginFromFields(_server.text, _port.text);
    if (origin == null) {
      setState(() => _error = '请输入有效的服务器地址和端口。');
      return;
    }
    // Whitespace alone skips this optional field. Otherwise the directory
    // verifies the original bytes, including leading and trailing spaces.
    final key = _key.text;
    _key.clear();
    Navigator.pop(context, (
      origin: origin,
      key: key.trim().isEmpty ? '' : key,
    ));
  }

  void _clearError(String _) {
    if (_error != null) setState(() => _error = null);
  }

  @override
  void dispose() {
    _key.dispose();
    _server.dispose();
    _port.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '自托管 ID 服务',
    width: NdModal.sm,
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: _confirm,
        child: const Text('确认'),
      ),
    ],
    child: SizedBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          NdInput(
            fieldKey: const ValueKey('directory-server'),
            controller: _server,
            autofocus: true,
            autocorrect: false,
            textInputAction: TextInputAction.next,
            keyboardType: TextInputType.url,
            label: '服务器地址',
            hint: 'desk.example.test',
            mono: true,
            onChanged: _clearError,
          ),
          const SizedBox(height: NdSpace.md),
          _PortField(
            controller: _port,
            label: '信令 HTTPS 端口',
            hint: '443',
            onChanged: _clearError,
            onSubmitted: (_) => _confirm(),
          ),
          const SizedBox(height: NdSpace.md),
          EnrollmentKeyField(
            controller: _key,
            optional: true,
            onSubmit: _confirm,
          ),
          const SizedBox(height: NdSpace.xs),
          const Text('仅在此地址生效且首次注册时使用，不会保存。', style: NdTextStyle.caption),
          if (_error case final error?) ...[
            const SizedBox(height: NdSpace.sm),
            Semantics(
              liveRegion: true,
              child: Text(
                error,
                style: TextStyle(color: context.nd.dangerText),
              ),
            ),
          ],
        ],
      ),
    ),
  );
}

class _PortField extends StatelessWidget {
  const _PortField({
    required this.controller,
    this.label,
    this.fieldKey,
    this.hint,
    this.enabled = true,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String? label, hint;
  final Key? fieldKey;
  final bool enabled;
  final ValueChanged<String>? onChanged, onSubmitted;

  @override
  Widget build(BuildContext context) => NdInput(
    fieldKey: fieldKey,
    controller: controller,
    enabled: enabled,
    keyboardType: TextInputType.number,
    inputFormatters: [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(5),
    ],
    onChanged: onChanged,
    onSubmitted: onSubmitted,
    label: label,
    hint: hint,
    mono: true,
  );
}
