part of 'settings_page.dart';

class _BackgroundSettings extends StatefulWidget {
  const _BackgroundSettings({required this.preventSleep, required this.host});

  final HostController? host;
  final Widget preventSleep;

  @override
  State<_BackgroundSettings> createState() => _BackgroundSettingsState();
}

class _BackgroundSettingsState extends State<_BackgroundSettings> {
  static const _native = MethodChannel('dev.nexdesk/background');
  Map<String, Object?> _status = const {};
  bool _working = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final status = await _native.invokeMapMethod<String, Object?>('status');
      if (mounted) setState(() => _status = status ?? const {});
    } on MissingPluginException {
      if (mounted) setState(() => _status = const {});
    } on PlatformException {
      if (mounted) setState(() => _error = '无法读取后台运行设置。');
    }
  }

  Future<void> _change(String method, bool enabled) async {
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await _native.invokeMethod<void>(method, enabled);
      await _refresh();
      if (mounted &&
          method == 'setTray' &&
          enabled &&
          _status['trayVisible'] == false) {
        setState(() => _error = '托盘图标暂不可见，关闭窗口时仍会退出。');
      }
    } on PlatformException {
      if (mounted) setState(() => _error = '系统未能应用此设置。');
    } on MissingPluginException {
      if (mounted) setState(() => _error = '当前构建不支持此后台运行设置。');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsSection(
    title: '系统运行',
    children: [
      _SettingRow(
        title: '开机自动启动',
        description: '登录系统后自动启动邻窗。电脑休眠时无法接收远控。',
        control: NdSwitch(
          label: '开机自动启动',
          value: _status['startupEnabled'] == true,
          onChanged: _status['startupSupported'] == true && !_working
              ? (value) => _change('setStartup', value)
              : null,
        ),
      ),
      Divider(height: 1, color: context.nd.border),
      widget.preventSleep,
      Divider(height: 1, color: context.nd.border),
      _SettingRow(
        title: '系统托盘常驻',
        description: '关闭主窗口时最小化到系统托盘继续保持可被控',
        control: NdSwitch(
          label: '系统托盘常驻',
          value: _status['trayEnabled'] == true,
          onChanged: _status['traySupported'] == true && !_working
              ? (value) => _change('setTray', value)
              : null,
        ),
      ),
      if (defaultTargetPlatform == TargetPlatform.windows &&
          widget.host != null) ...[
        Divider(height: 1, color: context.nd.border),
        _ServiceStatus(host: widget.host!),
      ],
      if (_error case final message?)
        Semantics(liveRegion: true, child: Text(message)),
    ],
  );
}

class _ServiceStatus extends StatefulWidget {
  const _ServiceStatus({required this.host});
  final HostController host;

  @override
  State<_ServiceStatus> createState() => _ServiceStatusState();
}

class _ServiceStatusState extends State<_ServiceStatus> {
  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: widget.host.serviceStatus(),
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      final status = loading
          ? '查询中'
          : switch (snapshot.data) {
              'running' => '运行中',
              'not_installed' => '未安装',
              'stopped' => '已停止',
              'paused' => '已暂停',
              'pending' => '状态切换中',
              'access_denied' => '无查询权限',
              'unsupported' => '当前系统不支持',
              _ => '无法查询',
            };
      return _SettingRow(
        title: '系统服务',
        tag: status,
        description: snapshot.data == 'running' && !loading
            ? '检测到同名服务 TwinsillService。当前客户端仍使用登录用户权限，不支持登录页和 UAC 安全桌面。'
            : '邻窗在当前用户登录后运行。锁屏、登录页和 UAC 安全桌面不支持远控。',
        control: NdIconButton(
          glyph: NdGlyph.refresh,
          tooltip: '刷新系统服务状态',
          onPressed: loading
              ? null
              : () => setState(() {
                  widget.host.serviceStatus(refresh: true);
                }),
        ),
      );
    },
  );
}

class _DownloadFolderSettings extends StatefulWidget {
  const _DownloadFolderSettings({
    required this.directory,
    required this.openDirectory,
    required this.onChangeDirectory,
    required this.autoOpen,
    required this.onAutoOpen,
  });

  final String directory;
  final DirectoryOpener openDirectory;
  final Future<void> Function(String)? onChangeDirectory;
  final bool autoOpen;
  final ValueChanged<bool>? onAutoOpen;

  @override
  State<_DownloadFolderSettings> createState() =>
      _DownloadFolderSettingsState();
}

class _DownloadFolderSettingsState extends State<_DownloadFolderSettings> {
  late final _defaultFolder = defaultDownloadDirectory();
  bool _picking = false;

  Future<void> _change() async {
    setState(() => _picking = true);
    try {
      final path = await NativePreview.selectDirectory();
      if (mounted && path != null && path != widget.directory) {
        await widget.onChangeDirectory?.call(path);
      }
    } on PlatformException {
      _pickerError();
    } on MissingPluginException {
      _pickerError();
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _pickerError() {
    if (mounted) NdToastOverlay.show(context, '无法打开目录选择器。');
  }

  @override
  Widget build(BuildContext context) => SettingsSection(
    title: '文件接收位置',
    children: [
      FutureBuilder<String?>(
        future: widget.directory.isEmpty ? _defaultFolder : null,
        builder: (_, snapshot) => _SettingRow(
          title: widget.directory.isEmpty ? '默认接收文件夹' : '自定义接收文件夹',
          description: widget.directory.isNotEmpty
              ? widget.directory
              : snapshot.data ??
                    (snapshot.connectionState == ConnectionState.done
                        ? '无法定位系统下载目录，请选择接收文件夹。'
                        : '系统下载目录下的 Twinsill 文件夹'),
          control: Wrap(
            spacing: NdSpace.sm,
            runSpacing: NdSpace.sm,
            children: [
              NdButton(
                onPressed: _picking || widget.onChangeDirectory == null
                    ? null
                    : _change,
                child: const Text('更改目录'),
              ),
              NdButton(
                onPressed:
                    _picking ||
                        widget.directory.isEmpty ||
                        widget.onChangeDirectory == null
                    ? null
                    : () => widget.onChangeDirectory!(''),
                child: const Text('恢复默认'),
              ),
              NdButton(
                glyph: NdGlyph.folder,
                onPressed: () => openDownloadDirectory(
                  context,
                  widget.directory,
                  open: widget.openDirectory,
                ),
                child: const Text('打开'),
              ),
            ],
          ),
        ),
      ),
      Text(
        '接收和下载的文件默认保存在这里。更改位置不会移动已有文件，也不会更改远程文件管理的共享目录。',
        style: NdTextStyle.caption.copyWith(color: context.nd.textSecondary),
      ),
      const SizedBox(height: NdSpace.md),
      Divider(height: 1, color: context.nd.border),
      NdCheckbox(
        key: const ValueKey('settings-auto-open-download-dir'),
        label: '传输完成后自动打开该目录',
        value: widget.autoOpen,
        onChanged: widget.onAutoOpen,
      ),
    ],
  );
}
