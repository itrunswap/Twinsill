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
    final initial = widget.host?.settingsDraft.directory ?? '';
    final value = await NdModal.show<String>(
      context,
      builder: (_) => _SelfHostedDialog(origin: initial),
    );
    if (!mounted || value == null) return;
    await _save(
      (settings) => settings.withLanListener(
        directory: value,
        useSelfHosted: enable ? true : null,
      ),
    );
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
          issue ?? '邻窗 Twinsill 目录可达，协议版本兼容。',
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

class _AdvancedFileManagement extends StatefulWidget {
  const _AdvancedFileManagement({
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
  State<_AdvancedFileManagement> createState() =>
      _AdvancedFileManagementState();
}

class _AdvancedFileManagementState extends State<_AdvancedFileManagement> {
  static final _read = CollaborationCapability.fileRead.bit;
  static final _write = CollaborationCapability.fileWrite.bit;
  static final _manage = HostRequest.fileMask;
  bool _expanded = false;

  int _access(DesktopSettings config) =>
      config.permissions.incoming.capabilities & _manage;

  String _rights(int access) {
    if (access == _read) return '仅可浏览和下载文件';
    if (!widget.config.permissions.allowFileChanges) {
      return access == _write ? '可浏览和新建文件' : '可浏览、下载、上传新文件和新建文件夹';
    }
    if (access == _write) return '可浏览、上传、修改和删除文件，不能下载';
    return '可浏览、下载、上传、修改和删除文件';
  }

  String _summary(DesktopSettings config, int access) {
    if (access == 0) return '已关闭。保留原有共享设置，不影响单独接收文件。';
    final trustedOnly = config.approvalPolicy == ApprovalPolicy.trustedOnly;
    if (config.fileAccessScope == FileAccessScope.askEachTime) {
      return trustedOnly
          ? '每次询问需要本机确认。「仅可信设备」模式不接受新申请。'
          : '每次询问 · 可申请访问本机可用目录。批准后仅本次有效。'
                '${access == _manage ? '' : '获准的设备${_rights(access)}。'}';
    }
    if (config.fileAccessScope == FileAccessScope.fullSystem) {
      return '可访问本机账号可用的目录。获准的设备${_rights(access)}。';
    }
    if (config.shareRoot.trim().isEmpty) {
      return trustedOnly
          ? '尚未设置共享目录。「仅可信设备」模式不接受新申请。'
          : '尚未设置共享目录。收到申请时，可单独批准本次访问本机可用目录。';
    }
    return '共享目录为「${config.shareRoot}」。获准的设备${_rights(access)}。';
  }

  Future<void> _change({
    int? access,
    FileAccessScope? scope,
    String? path,
    bool retry = false,
  }) async {
    final previous = widget.config;
    final oldAccess = _access(previous);
    final target = scope ?? previous.fileAccessScope;
    if (scope != null && scope == previous.fileAccessScope) return;
    final root = path ?? previous.shareRoot;
    final folder = target == FileAccessScope.shareRoot;
    // Clearing the folder must never turn a restriction into an invitation
    // to request all directories. Keep untouched legacy settings intact.
    final emptyFolder = folder && root.trim().isEmpty;
    final level = emptyFolder ? 0 : access ?? oldAccess;
    if (!retry &&
        level == oldAccess &&
        target == previous.fileAccessScope &&
        root == previous.shareRoot) {
      return;
    }

    final ask = target == FileAccessScope.askEachTime;
    final expandsScope = previous.fileAccessScope != target && level != 0;
    final exposesFolder = path != null && path.isNotEmpty && level != 0;
    final addsRights = level & ~oldAccess != 0;
    if (retry || expandsScope || exposesFolder || addsRights) {
      final (title, action, detail) = switch (target) {
        FileAccessScope.askEachTime => (
          '启用每次询问？',
          '启用询问',
          '来访者可申请访问本机账号和邻窗可访问的目录。每次文件会话都需单独确认。',
        ),
        FileAccessScope.fullSystem => (
          '允许浏览本机全部目录？',
          '开启全盘访问',
          '范围包括本机账号和邻窗可访问的所有磁盘和目录。匹配的文件授权可按审批策略免确认。',
        ),
        FileAccessScope.shareRoot => (
          '确认开放文件访问？',
          '确认开放',
          '范围为「$root」及其全部子目录。',
        ),
      };
      final confirmed = await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: title,
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            NdButton(
              variant: ask ? NdButtonVariant.accent : NdButtonVariant.danger,
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
          child: Text('$detail获准的设备${_rights(level)}。更改范围会结束已有文件会话。'),
        ),
      );
      if (!mounted || confirmed != true || !widget.enabled) return;
    }

    // Keep unrelated edits made during confirmation. A different effective
    // scope or permission level needs a new confirmation.
    final latest = widget.host?.settingsDraft ?? widget.config;
    if (_access(latest) != oldAccess ||
        latest.fileAccessScope != previous.fileAccessScope ||
        (folder && latest.shareRoot != previous.shareRoot)) {
      NdToastOverlay.show(context, '文件访问设置已变化，请重新确认。');
      return;
    }
    final permissions = latest.permissions;
    final incoming = permissions.incoming;
    await widget.onChanged(
      latest.withLanListener(
        fileAccessScope: scope,
        shareRoot: path,
        permissions: DesktopPermissions(
          allowFileChanges: permissions.allowFileChanges && level & _write != 0,
          outgoing: permissions.outgoing,
          deviceAuthorization: permissions.deviceAuthorization,
          incoming: SessionPermissions(
            control: incoming.control,
            capabilities: (incoming.capabilities & ~_manage) | level,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final access = _access(config);
    final folder = config.fileAccessScope == FileAccessScope.shareRoot;
    final needsFolder = folder && config.shareRoot.trim().isEmpty;
    final host = widget.host;
    final issue =
        access != 0 &&
            folder &&
            !needsFolder &&
            host != null &&
            !host.hasDeferredSettings
        ? host.shareIssue
        : null;
    void setLevel(int level) {
      if (needsFolder && level != 0) {
        setState(() => _expanded = true);
        NdToastOverlay.show(context, '请先保存指定文件夹，或选择「每次询问」。');
        return;
      }
      _change(access: level);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingRow(
          title: '远程文件管理',
          description: issue ?? _summary(config, access),
          control: Wrap(
            spacing: NdSpace.sm,
            runSpacing: NdSpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (issue != null)
                NdButton(
                  onPressed: widget.enabled ? () => _change(retry: true) : null,
                  child: const Text('重试共享'),
                ),
              NdButton(
                key: const ValueKey('receiver-file-management'),
                onPressed: () => setState(() => _expanded = !_expanded),
                child: Text(_expanded ? '收起' : '高级设置'),
              ),
              NdSwitch(
                key: const ValueKey('receiver-file-management-switch'),
                label: '远程文件管理',
                value: access != 0,
                onChanged: widget.enabled
                    ? (on) => setLevel(on ? _read : 0)
                    : null,
              ),
            ],
          ),
        ),
        if (_expanded) ...[
          Divider(height: 1, color: context.nd.border),
          _SettingRow(
            title: '文件管理权限上限',
            description: '只读允许浏览和下载。读写可上传新文件和创建文件夹，修改已有文件由独立开关控制。',
            control: NdSegmented<int>(
              key: const ValueKey('receiver-file-management-level'),
              value: access,
              options: {
                0: '关闭',
                _read: '只读',
                if (access == _write) _write: '仅写入',
                _manage: '读写',
              },
              onChanged: widget.enabled ? setLevel : null,
            ),
          ),
          _SettingRow(
            title: '文件访问范围',
            description: access == 0
                ? '远程文件管理已关闭，保存范围不会开放访问。'
                : switch (config.fileAccessScope) {
                    FileAccessScope.askEachTime =>
                      '每次文件会话都要确认。已有密码或键鼠授权也需单独申请。',
                    FileAccessScope.shareRoot =>
                      needsFolder
                          ? '尚无共享文件夹。保存路径后，访问范围仅限该文件夹及其子目录。'
                          : '只开放指定文件夹及其子目录。更改范围会结束已有文件会话。',
                    FileAccessScope.fullSystem =>
                      '允许访问当前账号和邻窗可访问的目录。已授信的文件访问可按审批策略免确认。',
                  },
            control: NdSegmented<FileAccessScope>(
              key: const ValueKey('receiver-file-access-scope'),
              value: config.fileAccessScope,
              options: {
                for (final scope in FileAccessScope.values) scope: scope.label,
              },
              onChanged: widget.enabled
                  ? (value) => _change(scope: value)
                  : null,
            ),
          ),
          if (folder)
            _FolderSetting(
              key: ValueKey(('share', config.shareRoot)),
              initial: config.shareRoot,
              label: '被控端文件共享目录',
              description: access == 0
                  ? '请先保存目录，再开启远程文件管理。单独接收文件仍使用「基本设置」中的接收位置。'
                  : '清空并保存会关闭远程文件管理。单独接收文件仍使用「基本设置」中的接收位置。',
              enabled: widget.enabled,
              onSave: (path) => _change(path: path),
            ),
        ],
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
    required this.onSave,
  });

  final String initial, label, description;
  final bool enabled;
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
                onPressed: widget.enabled && value.text.trim() != widget.initial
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
    Navigator.pop(context, origin);
  }

  void _clearError(String _) {
    if (_error != null) setState(() => _error = null);
  }

  @override
  void dispose() {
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
