import 'dart:async';
import 'dart:io' show OSError, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../assist/assist_page.dart';
import '../assist/temporary_password_dialog.dart';
import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/desktop_version.dart';
import '../connection/directory_origin.dart';
import '../connection/session_permissions.dart';
import '../connection/target_validator.dart';
import '../devices/device_history.dart';
import '../devices/devices_page.dart';
import '../devices/lan_discovery.dart';
import '../lan/connect_dialog.dart';
import '../lan/connection_approval_dialog.dart';
import '../lan/connection_password.dart';
import '../lan/host_controller.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/session_window.dart';
import '../lan/session_tools.dart';
import '../session/session_file_overlay.dart';
import '../session/session_display_controller.dart';
import '../settings/feedback_page.dart';
import '../settings/settings_page.dart';
import '../settings/workspace_preferences.dart';
import '../transfer/transfer_center.dart';
import '../transfer/file_session_manager.dart';
import '../transfer/file_transfer_window.dart';
import '../transfer/host_transfer_notice.dart';
import '../transfer/host_transfer_notice_window.dart';
import '../transfer/transfer_page.dart';
import '../wall/quick_connect_dialog.dart';
import '../wall/wall_controller.dart';
import '../wall/wall_page.dart';
import '../wall/wall_session.dart';
import 'components/nd_components.dart';
import 'theme/nd_theme_controller.dart';
import 'window_title_bar.dart';
import 'workspace_sidebar.dart';

part 'workspace_commands.dart';

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.validator,
    this.desktop,
    this.appearance,
    this.defaultDirectory = defaultDirectoryOrigin,
  });

  final TargetValidator? validator;
  final NativeDesktop? desktop;
  final NdThemeController? appearance;
  final String defaultDirectory;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  late final _version = loadDesktopVersion();
  final _location = ValueNotifier(WorkspaceDestination.assist);
  WorkspaceDestination get _page => _location.value;
  late final _appearance = widget.appearance ?? NdThemeController();
  final _settingsCategory = ValueNotifier(SettingsCategory.general);
  final _settingsChanges = ValueNotifier(0);
  final _connecting = ValueNotifier(false);
  WorkspacePreferences _preferences = const WorkspacePreferences();
  HostController? _host;
  late final _hostNotices = HostTransferNoticeController(
    enabled: false,
    abort: (session) => _host?.abortFileTransfer(session),
    onDirectoryError: () => _notice('无法打开接收文件夹。'),
  );
  RawDialogRoute<void>? _consentDialog;
  int? _consentId;
  late final _history = DeviceHistory(widget.desktop);
  late final _discovery = LanDiscovery(
    widget.desktop == null
        ? null
        : () => widget.desktop!.local({'operation': 'discover_lan'}),
  );
  late final _wall = WallController(
    widget.desktop,
    onEnded: _sessionEnded,
    appearance: () => _appearance.value,
  );
  late final _transfers = TransferCenter(widget.desktop, workspace: true);
  late final _files = FileSessionManager(
    widget.desktop,
    _transfers,
    onEnded: _sessionEnded,
    localIdentity: () {
      final device = _host?.directoryDevice;
      String name;
      try {
        name = Platform.localHostname;
      } on OSError {
        name = '这台电脑';
      }
      return (name: name, code: device == null ? null : formatDeviceId(device));
    },
  );
  Timer? _devicePresenceTimer;
  bool _saving = false;
  bool _loadingPreferences = true;
  bool _paletteOpen = false;
  bool _quickConnectOpen = false;
  bool _fileCenterVisited = false;
  late final OnKeyEventCallback _globalCommandHandler = _commandKey;
  ({bool id, bool lan})? _receiverModes;
  ({String origin, Completer<bool> result})? _directoryRequest;
  late final _devicesUpdates = Listenable.merge([
    _host,
    _history,
    _discovery,
    _wall,
    _files,
    _connecting,
  ]);
  late final _sidebarUpdates = Listenable.merge([
    _devicesUpdates,
    _location,
    _transfers.activeCountChanges,
  ]);
  late final _sidebarWidthUpdates = Listenable.merge([_location, _wall]);
  late final _commandUpdates = Listenable.merge([
    _devicesUpdates,
    _settingsChanges,
    _connecting,
  ]);
  late final _assistUpdates = Listenable.merge([
    _host,
    _connecting,
    _settingsChanges,
  ]);
  late final _settingsUpdates = Listenable.merge([
    _host,
    _settingsCategory,
    _settingsChanges,
  ]);
  late final _feedbackUpdates = Listenable.merge([_host, _wall]);

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_globalCommandHandler);
    if (widget.desktop case final desktop?) {
      FileTransferWindow.onHomeEvents(
        closed: _files.windowClosed,
        quickConnect: _quickConnectFromFileDeck,
        fromRemote: _requestFiles,
      );
      SessionWindow.onClosed(
        _wall.windowClosed,
        onDocked: (window, viewer, controlPaused) {
          if (_wall.windowClosed(
            window,
            returnedViewer: viewer,
            controlPaused: controlPaused,
          )) {
            _selectPage(WorkspaceDestination.wall, keepFocus: true);
          }
        },
        displayPreferences: _sessionDisplayPreferences,
        onQuickConnect: _quickConnectFromDeck,
      );
      final host = HostController(
        desktop,
        defaultDirectory: widget.defaultDirectory,
        onFileTransfer: _hostNotices.receive,
        onFileSessionEnded: _hostNotices.sessionEnded,
      );
      _host = host;
      host.addListener(_hostChanged);
      unawaited(host.initialize());
      unawaited(_history.load());
      unawaited(_loadPreferences(desktop));
    } else {
      _loadingPreferences = false;
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_globalCommandHandler);
    _directoryRequest?.result.complete(false);
    _history.dispose();
    _discovery.dispose();
    _devicePresenceTimer?.cancel();
    _files.dispose();
    _transfers.dispose();
    _wall.dispose();
    if (widget.desktop != null) {
      SessionWindow.onClosed(null);
      FileTransferWindow.onHomeEvents();
    }
    _host?.removeListener(_hostChanged);
    _host?.dispose();
    _hostNotices.dispose();
    _settingsCategory.dispose();
    _settingsChanges.dispose();
    _connecting.dispose();
    _location.dispose();
    if (widget.appearance == null) _appearance.dispose();
    super.dispose();
  }

  void _sessionEnded(String? issue) {
    if (!mounted) return;
    if (issue != null) _notice(issue);
    unawaited(_history.load());
  }

  void _hostChanged() {
    if (!mounted) return;
    _updateDiscovery();
    final host = _host;
    if (host case final receiver?) {
      final path = receiver.settings.downloadRoot;
      if (_transfers.downloadRoot.value != path) {
        _transfers.setDownloadRoot(path);
      }
    }
    final request = host?.request;
    final current = _consentDialog;
    final navigator = Navigator.of(context, rootNavigator: true);
    if (_consentId != request?.id && current != null) {
      _consentDialog = null;
      _consentId = null;
      if (current.isActive) navigator.removeRoute(current);
    }
    if (request == null || host == null || _consentDialog != null) return;
    var decided = false;
    final dialog = NdModal.route<void>(
      context,
      barrierDismissible: false,
      builder: (_) => ConnectionApprovalDialog(
        request: request,
        onDecision: (decision, capabilities, remember) {
          decided = true;
          host.decide(
            request.id,
            decision,
            capabilities: capabilities,
            rememberController: remember,
          );
          final route = _consentDialog;
          if (route?.isCurrent == true) {
            navigator.pop();
          } else if (route != null && route.isActive) {
            navigator.removeRoute(route);
          }
        },
      ),
    );
    _consentDialog = dialog;
    _consentId = request.id;
    unawaited(
      navigator.push(dialog).then((_) {
        if (identical(_consentDialog, dialog)) {
          _consentDialog = null;
          _consentId = null;
        }
        if (!decided && host.request?.id == request.id) {
          host.decide(request.id, 'deny');
        }
      }),
    );
  }

  Future<bool> _chooseDirectory(String directory) async {
    final host = _host;
    if (host == null || host.loading) return false;
    if (host.sources.isEmpty) {
      await host.refreshDevices();
      if (!mounted) return false;
    }
    final result = Completer<bool>();
    _directoryRequest = (origin: directory, result: result);
    _settings(SettingsCategory.network);
    _settingsChanges.value++;
    return result.future;
  }

  void _finishDirectoryRequest(bool applied) {
    final request = _directoryRequest;
    if (request == null) return;
    _directoryRequest = null;
    request.result.complete(applied);
    _settingsChanges.value++;
  }

  Future<FileSession?> _connect({
    required DeviceConnectionMode mode,
    RecentDevice? recent,
    AssistTarget? input,
    bool openFileWindow = true,
  }) async {
    if (_connecting.value || (recent == null && input == null)) return null;
    _connecting.value = true;
    try {
      return await _connectTarget(recent, input, mode, openFileWindow);
    } finally {
      if (mounted) _connecting.value = false;
    }
  }

  Future<FileSession?> _connectTarget(
    RecentDevice? recent,
    AssistTarget? input,
    DeviceConnectionMode mode,
    bool openFileWindow,
  ) async {
    final fileOnly = mode == DeviceConnectionMode.files;
    final byIp = input?.lan ?? (recent?.origin == null);
    final host = _host;
    final validator = widget.validator;
    final desktop = widget.desktop;
    if (validator == null || desktop == null) {
      _notice('当前构建未加载远控核心。');
      return null;
    }
    final recentKey = recent == null ? null : recentTarget(recent);
    if (recentKey != null) {
      if (fileOnly) {
        final file = await _reuseFileSession(recentKey);
        if (file != null) return _useFileSession(file, openFileWindow);
      } else if (await _reuseDesktopSession(recentKey, mode)) {
        return null;
      }
    }
    if (!mounted) return null;
    final oldDirectory = recent?.origin;
    if (oldDirectory != null && oldDirectory != host?.directoryOrigin) {
      final change = await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: '切换连接服务？',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('打开设置'),
            ),
          ],
          child: Text('此设备登记在 $oldDirectory。可在设置中切换至该服务。'),
        ),
      );
      if (!mounted || change != true || !await _chooseDirectory(oldDirectory)) {
        return null;
      }
      if (!mounted || oldDirectory != host?.directoryOrigin) return null;
    }
    final address = input?.address ?? recent!.address;
    final portText = input?.port ?? recent!.port.toString();
    final issue = byIp
        ? validator.checkLan(address, portText)
        : validator.checkDeviceId(address);
    if (issue != null) {
      _notice('请核对对方识别码、IP 或端口。');
      return null;
    }
    final origin = byIp ? null : host?.directoryOrigin;
    if (!byIp && origin == null) {
      _notice('请先在设置中配置 ID 服务。');
      return null;
    }
    final port = byIp ? int.parse(portText) : 0;
    final target = sessionTarget(origin, address, port);
    if (fileOnly) {
      final file = await _reuseFileSession(
        target,
        tryCompanion: target != recentKey,
      );
      if (file != null) return _useFileSession(file, openFileWindow);
    } else if (await _reuseDesktopSession(target, mode)) {
      return null;
    }
    if (!mounted) return null;
    if (fileOnly ? _files.isFull : _wall.isFull) {
      _notice(fileOnly ? '文件连接数已达上限，请先断开一项。' : '已打开 16 路会话，请先断开一项。');
      return null;
    }
    if (desktop.viewerPoolFull) {
      _notice(NativeDesktop.viewerLimitMessage);
      return null;
    }
    final label =
        recent?.label ??
        (byIp ? LanTarget(address, portText).endpoint : address);
    final settings = host?.settings ?? const DesktopSettings();
    final permissions = _outgoingPermissions(settings.permissions, mode: mode);
    final collaboration = desktop.collaboration != null;
    if (fileOnly && !collaboration) {
      _notice('当前构建缺少文件传输功能。');
      return null;
    }
    final saved =
        _preferences.savePasswords &&
        (recent?.remembered ?? _history.remembered(target));
    final ConnectionPassword? password;
    final supplied = input?.code.isNotEmpty ?? false;
    if (supplied || saved) {
      password = ConnectionPassword.request(
        permissions: permissions,
        offersCollaboration: collaboration,
        code: input?.code ?? '',
        security: input?.security ?? false,
        remember: _preferences.savePasswords && (input?.remember ?? true),
        stored: !supplied && saved,
      );
    } else {
      password = await askConnectionPassword(
        context,
        target: label,
        saved: false,
        offersCollaboration: collaboration,
        permissions: permissions,
        allowRemember: _preferences.savePasswords,
        videoEnabled: !fileOnly,
      );
    }
    final credential = password;
    if (!mounted || credential == null) return null;
    if (!byIp && origin != host?.directoryOrigin) {
      _notice('ID 服务已切换，请重新选择设备。');
      return null;
    }
    final launch = await NdModal.show<SessionWindowLaunch>(
      context,
      barrierDismissible: false,
      builder: (_) => ConnectDialog(
        native: desktop,
        address: address,
        port: port,
        origin: origin,
        label: label,
        password: credential,
        settings: settings,
        preferences: _preferences,
        permissions: permissions,
        videoEnabled: !fileOnly,
        joinWall: mode == DeviceConnectionMode.wall,
        onAllocationFailed: _notice,
      ),
    );
    if (launch == null) return null;
    if (!mounted) {
      await desktop.preview.stop(launch.viewer);
      return null;
    }
    if (fileOnly) {
      final file = await _files.add(launch);
      if (!mounted) return null;
      if (file == null) {
        _notice(_files.isFull ? '文件连接数已达上限，请先断开一项。' : '被控端尚未授权文件传输。');
        return null;
      }
      unawaited(_history.load());
      return _useFileSession(file, openFileWindow);
    }
    if (_wall.add(launch, activate: mode == DeviceConnectionMode.wall)
        case final session?) {
      await _openDeviceSession(session, mode, joined: true);
    } else if (_wall.isFull) {
      _notice('已打开 16 路会话，请先断开一项。');
    }
    await _history.load();
    return null;
  }

  Future<FileSession?> _reuseFileSession(
    SessionTarget target, {
    bool tryCompanion = true,
  }) async {
    var session = _files.sessionFor(target);
    // Reuse a pending companion even at capacity. Otherwise report the
    // limit once in _connectTarget, before prompting for a password.
    if (session == null &&
        tryCompanion &&
        (_files.isConnecting(target) ||
            !_files.isFull && widget.desktop?.viewerPoolFull != true)) {
      final remote = _wall.sessionFor(target);
      if (remote != null &&
          widget.desktop?.preview.inspect(remote.viewer).status == 2) {
        session = await _files.companion(
          remote.launch,
          remote.viewer,
          notify: false,
        );
      }
    }
    return mounted ? session : null;
  }

  Future<FileSession?> _useFileSession(
    FileSession session,
    bool openWindow,
  ) async {
    if (openWindow) await _showFileSession(session);
    return mounted ? session : null;
  }

  Future<bool> _reuseDesktopSession(
    SessionTarget target,
    DeviceConnectionMode mode,
  ) async {
    final session = _wall.sessionFor(target);
    if (session == null) return false;
    await _openDeviceSession(session, mode);
    return true;
  }

  static final _fileCapabilities =
      CollaborationCapability.fileRead.bit |
      CollaborationCapability.fileWrite.bit;

  bool get _canRequestFiles => widget.desktop?.collaboration != null;

  DesktopPermissions _outgoingPermissions(
    DesktopPermissions settings, {
    required DeviceConnectionMode mode,
  }) {
    final clipboard = _preferences.get<bool>('clipboard');
    final bit = CollaborationCapability.clipboard.bit;
    final capabilities = settings.outgoing.capabilities;
    final configured = switch (clipboard) {
      true => capabilities | bit,
      false => capabilities & ~bit,
      null => capabilities,
    };
    final outgoing = switch (mode) {
      DeviceConnectionMode.control => SessionPermissions(
        control: true,
        capabilities: configured,
      ),
      DeviceConnectionMode.view => SessionPermissions(
        control: false,
        capabilities: configured & SessionPermissions.viewing.capabilities,
      ),
      DeviceConnectionMode.files => SessionPermissions(
        control: false,
        capabilities: _fileCapabilities,
      ),
      DeviceConnectionMode.wall => SessionPermissions(
        control: settings.outgoing.control,
        capabilities: configured,
      ),
    };
    return DesktopPermissions(
      deviceAuthorization: settings.deviceAuthorization,
      incoming: settings.incoming,
      outgoing: outgoing,
    );
  }

  Future<void> _openDeviceSession(
    WallSession session,
    DeviceConnectionMode mode, {
    bool joined = false,
  }) async {
    if (session.handoff || mode == DeviceConnectionMode.files) return;
    if (session.inWindow) {
      if (mode == DeviceConnectionMode.wall) {
        _notice('可在独立远控窗中选择「移入屏幕墙监看」。');
      }
      if (!await _focusSession(session.target) && mounted) {
        _notice('无法聚焦独立远控窗口。');
      }
      return;
    }
    if (mode == DeviceConnectionMode.wall) {
      _wall.back();
      _wall.select(session);
      _selectPage(WorkspaceDestination.wall, keepFocus: true);
      return;
    }
    session.poll(inspectHidden: true);
    session.setControlPaused(mode == DeviceConnectionMode.view);
    if (mode == DeviceConnectionMode.control &&
        !joined &&
        !session.info.canInput) {
      await SessionToolActions(context, session).requestControl();
    }
    if (!mounted) return;
    final opened = await _wall.popOut(session);
    if (!opened && mounted) await _focusSession(session.target);
  }

  Future<bool> _focusSession(SessionTarget target) async {
    final session = _wall.sessionFor(target);
    if (session == null || session.handoff) return false;
    if (session.inWindow) return SessionWindow.focus(session.viewer);
    _wall.focus(session);
    _selectPage(WorkspaceDestination.wall, keepFocus: true);
    return true;
  }

  Future<void> _quickConnectFromDeck(int tab) => _quickConnect(forDeck: tab);

  Future<void> _quickConnectFromFileDeck(
    int tab,
    String address,
    int port,
    String? origin,
  ) async {
    if (!mounted) return;
    final route = origin ?? (port == 0 ? _host?.directoryOrigin : null);
    final target = sessionTarget(route, address, port);
    final recent =
        _history.devices
            .where((device) => recentTarget(device) == target)
            .firstOrNull ??
        (origin == null
            ? null
            : RecentDevice(
                endpoint: '$address · $origin',
                address: address,
                port: 0,
                label: address,
                remembered: _history.remembered(target),
                origin: origin,
              ));
    await _connect(
      recent: recent,
      input: recent == null
          ? (
              lan: port != 0,
              address: address,
              port: port.toString(),
              code: '',
              security: false,
              remember: null,
            )
          : null,
      mode: DeviceConnectionMode.files,
    );
    if (mounted && _files.sessionFor(target) == null) {
      await FileTransferWindow.focus(tab);
    }
  }

  List<FileCenterDevice> _fileCenterDevices() {
    final nearby = {
      for (final device in _discovery.devices) device.target: device,
    };
    final devices = <SessionTarget, RecentDevice>{};
    for (final device in _history.devices) {
      devices.putIfAbsent(recentTarget(device), () => device);
    }
    for (final device in nearby.values) {
      devices.putIfAbsent(device.target, device.asTarget);
    }
    for (final launch in [
      ..._files.sessions.map((session) => session.launch),
      ..._wall.sessions.map((session) => session.launch),
    ]) {
      final key = sessionTarget(launch.origin, launch.address, launch.port);
      devices.putIfAbsent(
        key,
        () => RecentDevice(
          endpoint: launch.deviceCode,
          address: launch.address,
          port: launch.port,
          label: launch.label,
          origin: launch.origin,
          identity: launch.identity,
          remembered: _history.remembered(key),
        ),
      );
    }
    return [
      for (final MapEntry(key: target, value: device) in devices.entries)
        if (_host?.isLocalDevice(device) != true)
          _fileCenterDevice(
            device,
            target,
            discovered: nearby.containsKey(target),
          ),
    ];
  }

  FileCenterDevice _fileCenterDevice(
    RecentDevice device,
    SessionTarget target, {
    required bool discovered,
  }) {
    final file = _files.sessionFor(target);
    final remote = _wall.sessionFor(target);
    final online = file != null || remote?.ready == true || discovered
        ? true
        : switch (_devicePresence(device)) {
            '上次查询在线' => true,
            '上次查询离线' => false,
            _ => null,
          };
    return FileCenterDevice(
      device,
      online: online,
      connected: file != null,
      writable: file == null
          ? (remote?.allows(CollaborationCapability.fileWrite) == true
                ? true
                : null)
          : canWriteFiles(file.capabilities),
    );
  }

  Future<FileSession?> _connectFileAddress(String text) async {
    final validator = widget.validator;
    if (validator == null) {
      _notice('当前构建未加载远控核心。');
      return null;
    }
    final value = text.trim();
    final id = value.replaceAll(RegExp(r'\s+'), '');
    final isId = RegExp(r'^\d{9}$').hasMatch(id);
    final endpoint = LanTarget.fromInput(value, validator.defaultLanPort);
    final isLan =
        !isId && validator.checkLan(endpoint.address, endpoint.port) == null;
    final origin = isId ? _host?.directoryOrigin : null;
    final port = isLan ? int.parse(endpoint.port) : 0;
    final address = isId ? id : endpoint.address;
    final devices = _fileCenterDevices().map((item) => item.device);
    final target = sessionTarget(origin, address, port);
    final matching = isId || isLan
        ? devices.where((device) => recentTarget(device) == target)
        : devices.where(
            (device) =>
                device.label.trim().toLowerCase() == value.toLowerCase(),
          );
    if (matching.length > 1) {
      _notice('有多台设备使用这个别名，请输入设备代码或局域网地址。');
      return null;
    }
    final device = matching.firstOrNull;
    if (device != null) {
      return _connect(
        recent: device,
        mode: DeviceConnectionMode.files,
        openFileWindow: false,
      );
    }
    if (!isId && !isLan) {
      _notice('请输入 9 位设备代码、已知设备别名或局域网地址。');
      return null;
    }
    if ((isId && origin != null && id == _host?.directoryDevice) ||
        (isLan && endpoint.endpoint == _host?.endpoint)) {
      _notice('请选择要接收文件的其他设备。');
      return null;
    }
    return _connect(
      input: (
        lan: isLan,
        address: address,
        port: '$port',
        code: '',
        security: false,
        remember: null,
      ),
      mode: DeviceConnectionMode.files,
      openFileWindow: false,
    );
  }

  List<WallConnectDevice> _wallConnectDevices() {
    final saved = <SessionTarget, RecentDevice>{};
    for (final device in _history.devices) {
      if (_host?.isLocalDevice(device) != true) {
        saved.putIfAbsent(recentTarget(device), () => device);
      }
    }
    final nearby = _discovery.devices.map((device) => device.target).toSet();
    return [
      for (final MapEntry(key: target, value: device) in saved.entries)
        _wallConnectDevice(device, target, discovered: nearby.contains(target)),
    ];
  }

  WallConnectDevice _wallConnectDevice(
    RecentDevice device,
    SessionTarget target, {
    required bool discovered,
  }) {
    final session = _wall.sessionFor(target);
    return (
      device: device,
      online:
          session?.ready == true ||
              _files.sessionFor(target) != null ||
              discovered
          ? true
          : switch (_devicePresence(device)) {
              '上次查询在线' => true,
              '上次查询离线' => false,
              _ => null,
            },
      joined: session != null && !session.inWindow,
      inWindow: session?.inWindow == true,
    );
  }

  Future<void> _quickConnect({
    DeviceConnectionMode mode = DeviceConnectionMode.control,
    int? forDeck,
  }) async {
    if (_connecting.value || _quickConnectOpen) return;
    _quickConnectOpen = true;
    try {
      final forWall = mode == DeviceConnectionMode.wall;
      if (forWall) unawaited(_history.refresh());
      final targets = await NdModal.show<List<QuickConnectTarget>>(
        context,
        builder: (_) => ListenableBuilder(
          listenable: _devicesUpdates,
          builder: (_, _) => QuickConnectDialog(
            title: forWall ? '添加设备到屏幕墙' : '快速连接设备',
            devices: _history.devices,
            wallDevices: forWall ? _wallConnectDevices() : null,
            validator: widget.validator,
            port: widget.validator?.defaultLanPort ?? 53980,
            submitLabel: forWall ? '连接并加入屏幕墙' : '连接并加入远控窗口',
          ),
        ),
      );
      if (!mounted) return;
      if (targets == null) {
        if (forDeck != null) await SessionWindow.focus(forDeck);
        return;
      }
      for (final target in targets) {
        if (!mounted) return;
        await _connect(input: target.input, recent: target.recent, mode: mode);
      }
    } finally {
      _quickConnectOpen = false;
    }
  }

  Future<void> _editRecent(RecentDevice device, RecentAction action) async {
    switch (action) {
      case RecentAction.presence:
        await _history.checkPresence(device);
        return;
      case RecentAction.disconnect:
        final target = recentTarget(device);
        for (final session in _wall.sessions) {
          if (session.target == target) {
            await _wall.disconnect(session);
            break;
          }
        }
        return;
      case RecentAction.rename:
      case RecentAction.group:
      case RecentAction.forget:
      case RecentAction.remove:
        break;
    }
    final value = switch (action) {
      RecentAction.rename => await _editLabel('编辑别名', device.label, 64),
      RecentAction.group => await _editLabel(
        '修改分组',
        device.group,
        40,
        hint: '留空可取消分组',
      ),
      _ => null,
    };
    if (!mounted ||
        (action == RecentAction.rename &&
            (value == null || value.trim().isEmpty)) ||
        (action == RecentAction.group && value == null)) {
      return;
    }
    if (action == RecentAction.remove && !await _confirmRemoval(device.label)) {
      return;
    }
    if (!mounted) return;
    try {
      await _history.update(device, action, value: value);
    } on StateError {
      if (mounted) _notice('无法更新系统凭据或近期记录。');
    }
  }

  Future<String?> _editLabel(
    String title,
    String value,
    int limit, {
    String? hint,
  }) => NdModal.show<String>(
    context,
    builder: (context) =>
        _EditLabelDialog(title: title, value: value, limit: limit, hint: hint),
  );

  Future<bool> _confirmRemoval(String label) async =>
      await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: '移除近期记录？',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            NdButton(
              variant: NdButtonVariant.danger,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('移除'),
            ),
          ],
          child: Text('将移除 $label 的记录、已保存密码和设备身份。'),
        ),
      ) ==
      true;

  Future<void> _loadPreferences(NativeDesktop desktop) async {
    try {
      final value = await desktop.local({'operation': 'workspace_preferences'});
      if (mounted) {
        _applyWorkspacePreferences(WorkspacePreferences.fromJson(value));
        _host?.syncTransportEngine(_preferences.transportEngine);
        if (NativeDesktop.supportsPreventSleep) {
          final preventSleep = _preferences.preventSleep;
          final applied = await desktop.setPreventSleep(preventSleep);
          if (!applied && preventSleep && mounted) {
            _notice('系统未能开启防休眠。');
          }
        }
      }
    } on StateError {
      // An older native library can continue using its existing defaults.
    } finally {
      if (mounted) {
        _hostNotices.enabled = _preferences.showHostFileTransferNotice;
        _loadingPreferences = false;
        _settingsChanges.value++;
      }
    }
  }

  Future<bool> _savePreferences(
    WorkspacePreferences settings, {
    String? proxyPassword,
    bool reloadProxy = false,
  }) async {
    final native = widget.desktop;
    if (_saving || _loadingPreferences || native == null) return false;
    _saving = true;
    _settingsChanges.value++;
    final previousSleep = _preferences.preventSleep;
    var appliedSleep = false;
    try {
      if (NativeDesktop.supportsPreventSleep &&
          previousSleep != settings.preventSleep) {
        appliedSleep = await native.setPreventSleep(settings.preventSleep);
        if (!appliedSleep) {
          if (mounted) _notice('系统未能应用防休眠设置。');
          return false;
        }
      }
      final result = await native.local({
        'operation': 'save_workspace_preferences',
        'settings': settings.toJson(),
        'proxy_password': ?proxyPassword,
      });
      if (mounted) {
        _applyWorkspacePreferences(WorkspacePreferences.fromJson(result));
        _host?.syncTransportEngine(_preferences.transportEngine);
        if (reloadProxy) {
          _host?.reloadDirectoryProxy();
          unawaited(_history.refresh());
        }
      }
      return true;
    } on StateError catch (error) {
      final restored =
          !appliedSleep || await native.setPreventSleep(previousSleep);
      if (mounted) {
        _notice(
          !restored
              ? '设置未保存，系统未能恢复之前的防休眠状态。'
              : error is LocalSettingsIssue
              ? error.toString()
              : '无法保存工作台设置。',
        );
      }
      return false;
    } finally {
      if (mounted) {
        _saving = false;
        _settingsChanges.value++;
      }
    }
  }

  Future<Map<String, Object?>?> _sessionDisplayPreferences(
    Map<Object?, Object?> change,
  ) async {
    final host = _host;
    if (!mounted || _loadingPreferences || host == null) return null;
    if (change.isNotEmpty) {
      final key = change['key'];
      final value = change['value'];
      final setting = DisplayPreference.values
          .where((item) => item.key == key)
          .firstOrNull;
      if (setting == null || !setting.accepts(value)) return null;
      if (setting == DisplayPreference.hardwareEncoder) {
        if (host.loading || host.hasDeferredSettings) return null;
        final config = host.settings.withLanListener(
          softwareEncoding: value == false,
        );
        if (await host.saveSettings(config, afterSession: true) != null) {
          return null;
        }
      } else if (!await _savePreferences(
        _preferences.withValue(setting.key, value),
      )) {
        return null;
      }
    }
    return {
      for (final item in DisplayPreference.values)
        item.key: item.read(_preferences, host.settingsDraft.softwareEncoding),
    };
  }

  Future<void> _clearPresets() async {
    final native = widget.desktop;
    if (native == null) return;
    final confirm = await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '还原所有设备的连接预设？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('还原'),
          ),
        ],
        child: const Text('下次连接将使用全局显示和画质设置。'),
      ),
    );
    if (!mounted || confirm != true) return;
    try {
      await native.local({'operation': 'clear_session_presets'});
      if (mounted) _notice('已还原设备连接预设。');
    } on StateError {
      if (mounted) _notice('无法还原设备连接预设。');
    }
  }

  Future<void> _changeReceiver(DesktopSettings settings) async {
    final host = _host;
    if (host == null || !mounted) return;
    final saved = await applyReceiverSettings(context, host, settings);
    final proposed = _directoryRequest?.origin;
    if (mounted &&
        saved &&
        proposed != null &&
        settings.activeDirectory(host.defaultDirectory) == proposed) {
      _finishDirectoryRequest(host.directoryOrigin == proposed);
    }
  }

  Future<void> _temporaryPassword() async {
    final host = _host;
    if (host == null) return;
    final result = await askTemporaryPassword(context);
    if (!mounted || result == null) return;
    final issue = await host.changePassword(
      directory: result.$1,
      password: result.$2,
    );
    if (mounted) _notice(issue ?? '临时密码已更新。');
  }

  void _notice(String message) => NdToastOverlay.show(context, message);

  void _selectPage(WorkspaceDestination page, {bool keepFocus = false}) {
    if (page == _page) {
      if (page == WorkspaceDestination.wall && !keepFocus) _wall.back();
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    if (page != WorkspaceDestination.settings) _finishDirectoryRequest(false);
    if (page == WorkspaceDestination.transfer) _fileCenterVisited = true;
    _location.value = page;
    _wall.show(page == WorkspaceDestination.wall);
    _updateDiscovery();
    _devicePresenceTimer?.cancel();
    _devicePresenceTimer = null;
    if (_showsDevices && widget.desktop != null) {
      unawaited(_history.refresh());
      _devicePresenceTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (WidgetsBinding.instance.lifecycleState ==
            AppLifecycleState.resumed) {
          unawaited(_history.refresh());
        }
      });
    }
  }

  bool get _showsDevices =>
      _page == WorkspaceDestination.devices ||
      _page == WorkspaceDestination.transfer;

  void _updateDiscovery() => _discovery.configure(
    showing: _showsDevices || _paletteOpen,
    enabled: _host?.settings.lanDiscoveryDisabled != true,
    network: _host?.interfaces.join(','),
  );

  void _openTransfers(WallSession? session) {
    if (session != null) {
      unawaited(
        requestSessionFiles(context, session, request: _requestLocalFiles),
      );
      return;
    }
    _selectPage(WorkspaceDestination.transfer);
  }

  Future<void> _showFileSession(FileSession session) async {
    final opened = await _files.show(session);
    if (!mounted) return;
    if (opened) {
      unawaited(SessionWindow.updateTabLabels(_preferences.tabShowDeviceCode));
      return;
    }
    if (_files.sessionFor(session.target) != session) return;
    _selectPage(WorkspaceDestination.transfer);
    _notice('独立文件窗口暂不可用，可在文件中心发送文件。');
  }

  Future<int?> _requestLocalFiles(int viewer, List<String> paths) =>
      _requestFiles(viewer, viewer, paths);

  Future<int?> _requestFiles(int tab, int viewer, List<String> paths) async {
    final remote = _wall.sessions
        .where((item) => item.viewer == tab)
        .firstOrNull;
    if (remote == null) return null;
    final result = await _files.companionResult(
      remote.launch,
      viewer,
      notify: false,
    );
    if (!mounted) return null;
    final file = result.session;
    if (file == null) {
      throw PlatformException(
        code: 'file_connect',
        message: result.issue ?? fileConnectionFailure,
      );
    }
    if (paths.isEmpty) {
      await _showFileSession(file);
    } else {
      if (!canWriteFiles(file.capabilities)) {
        throw PlatformException(code: 'denied', message: '被控端尚未授权上传文件。');
      }
      try {
        _transfers.uploadPaths(paths, [file.transferTarget]);
      } on CollaborationIssue catch (error) {
        throw PlatformException(code: 'file_transfer', message: error.message);
      }
    }
    return file.viewer;
  }

  void _settings(SettingsCategory category) {
    _settingsCategory.value = category;
    _selectPage(WorkspaceDestination.settings);
  }

  bool _isOpen(RecentDevice device) => _wall.contains(recentTarget(device));
  String? _devicePresence(RecentDevice device) => _history.presence(device);
  bool get _online =>
      _host?.endpoint != null || _host?.directoryStatus == 'online';
  int get _availableDevices =>
      (_online ? 1 : 0) +
      {
        for (final device in _discovery.devices) device.target,
        for (final device in _history.devices)
          if (_isOpen(device) || _devicePresence(device) == '上次查询在线')
            recentTarget(device),
      }.length;

  String get _status => switch (_host) {
    null => '远控核心不可用',
    HostController host when host.peer != null => '本机正在共享',
    HostController host when host.directoryStatus == 'online' =>
      '本机可被控 · ID 在线',
    HostController host when host.endpoint != null =>
      '本机可被控 · ${LanTarget.fromInput(host.endpoint!, host.settings.port).port}',
    HostController host when host.loading => '正在准备本机接收',
    HostController _ when !_receiverEnabled => '已关闭入站连接',
    HostController host when host.directoryStatus == 'connecting' =>
      '正在连接 ID 服务',
    _ => '本机接收未就绪',
  };

  bool get _canToggleReceiver => switch (_host) {
    final host? => !host.loading && !host.applying,
    _ => false,
  };

  bool get _receiverEnabled => switch (_host) {
    final host? =>
      host.settingsDraft.lanAllowed ||
          (host.directoryOrigin != null &&
              !host.settingsDraft.idReceiveDisabled),
    _ => false,
  };

  Future<void> _toggleReceiver(bool enabled) async {
    final host = _host;
    if (host == null || !_canToggleReceiver || enabled == _receiverEnabled) {
      return;
    }
    final settings = host.settingsDraft;
    if (!enabled) {
      _receiverModes = (
        id: !settings.idReceiveDisabled,
        lan: settings.lanAllowed,
      );
      await _changeReceiver(
        settings.withLanListener(lanAllowed: false, idReceiveDisabled: true),
      );
    } else {
      final previous = _receiverModes;
      final hasDirectory = host.directoryOrigin != null;
      final id = hasDirectory && (previous?.id ?? true);
      final lan = previous?.lan == true || !id;
      await _changeReceiver(
        settings.withLanListener(lanAllowed: lan, idReceiveDisabled: !id),
      );
    }
  }

  bool get _canChangeTheme => !_saving && !_loadingPreferences;

  void _applyWorkspacePreferences(WorkspacePreferences preferences) {
    final labelsChanged =
        preferences.tabShowDeviceCode != _preferences.tabShowDeviceCode;
    _preferences = preferences;
    _hostNotices.enabled = preferences.showHostFileTransferNotice;
    _wall.applyPreferences(preferences);
    _applyAppearance(preferences);
    if (labelsChanged) {
      unawaited(SessionWindow.updateTabLabels(preferences.tabShowDeviceCode));
    }
  }

  void _applyAppearance(WorkspacePreferences preferences) {
    final previous = _appearance.value;
    _appearance.apply(preferences);
    if (_appearance.value != previous) {
      unawaited(SessionWindow.updateThemeMode(_appearance.value));
    }
  }

  Future<void> _saveAppearance(WorkspacePreferences preferences) async {
    if (!_canChangeTheme) return;
    final changes = _preferences.withThemeMode(preferences.themeMode);
    if (widget.desktop != null) {
      await _savePreferences(changes);
    } else {
      _preferences = changes;
      _applyAppearance(changes);
      _settingsChanges.value++;
    }
  }

  @override
  Widget build(BuildContext context) => TransferScope(
    center: _transfers,
    child: Scaffold(
      body: HostTransferNoticeHost(
        controller: _hostNotices,
        themeMode: _appearance,
        child: SafeArea(
          child: FutureBuilder<String?>(
            future: _version,
            builder: (context, version) => LayoutBuilder(
              builder: (context, size) {
                bool compactSidebar() =>
                    size.maxWidth < 760 ||
                    size.maxWidth < 960 &&
                        _page == WorkspaceDestination.wall &&
                        _wall.focused != null;
                final desktop = Row(
                  children: [
                    ListenableBuilder(
                      listenable: _sidebarUpdates,
                      builder: (context, _) => WorkspaceSidebar(
                        destination: _page,
                        onSelect: _selectPage,
                        compact: compactSidebar(),
                        online: _online,
                        status: _status,
                        identity: _host?.directoryDevice ?? _host?.endpoint,
                        receiverEnabled: _receiverEnabled,
                        onReceiverChanged: _canToggleReceiver
                            ? _toggleReceiver
                            : null,
                        onCommands: _showCommands,
                        version: version.data,
                        sessions: _wall.wallCount,
                        onlineDevices: _availableDevices,
                        transfers: _transfers.activeCount,
                      ),
                    ),
                    Expanded(
                      child: ListenableBuilder(
                        listenable: _location,
                        builder: (_, _) => _workspace(version.data),
                      ),
                    ),
                  ],
                );
                if (Theme.of(context).platform != TargetPlatform.windows) {
                  return desktop;
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ListenableBuilder(
                      listenable: _sidebarWidthUpdates,
                      builder: (_, _) => WindowTitleBar(
                        sidebarWidth: compactSidebar()
                            ? WorkspaceSidebar.compactWidth
                            : WorkspaceSidebar.wideWidth,
                      ),
                    ),
                    Expanded(child: desktop),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    ),
  );

  Widget _workspace(String? version) {
    // Keep the assistance draft in the tree while other pages are active.
    return Stack(
      fit: StackFit.expand,
      children: [
        Offstage(
          offstage: _page != WorkspaceDestination.assist,
          child: TickerMode(
            enabled: _page == WorkspaceDestination.assist,
            child: ListenableBuilder(
              listenable: _assistUpdates,
              builder: (context, _) => AssistPage(
                active: _page == WorkspaceDestination.assist,
                rememberPasswords: _preferences.savePasswords,
                host: _host,
                validator: widget.validator,
                connecting: _connecting.value,
                onConnect: (target, mode) =>
                    _connect(input: target, mode: mode),
                canRequestFiles: _canRequestFiles,
                onReceiverChanged: _changeReceiver,
                onSettings: () => _settings(SettingsCategory.network),
              ),
            ),
          ),
        ),
        if (_fileCenterVisited)
          Offstage(
            offstage: _page != WorkspaceDestination.transfer,
            child: TickerMode(
              enabled: _page == WorkspaceDestination.transfer,
              child: ListenableBuilder(
                listenable: _devicesUpdates,
                builder: (_, _) => TransferPage(
                  files: _files,
                  transfers: _transfers,
                  devices: _fileCenterDevices(),
                  active: _page == WorkspaceDestination.transfer,
                  connecting: _connecting.value,
                  connectDevice: (device, {required openWindow}) => _connect(
                    recent: device,
                    mode: DeviceConnectionMode.files,
                    openFileWindow: openWindow,
                  ),
                  connectAddress: _connectFileAddress,
                ),
              ),
            ),
          ),
        if (_page != WorkspaceDestination.assist &&
            _page != WorkspaceDestination.transfer)
          switch (_page) {
            WorkspaceDestination.devices => ListenableBuilder(
              listenable: _devicesUpdates,
              builder: (context, _) => DevicesPage(
                host: _host,
                devices: _history.devices,
                discovered: _discovery.devices,
                presence: _devicePresence,
                sessionFor: (device) => _wall.sessionFor(recentTarget(device)),
                fileConnected: (device) =>
                    _files.sessionFor(recentTarget(device)) != null,
                canRequestFiles: _canRequestFiles,
                connecting: _connecting.value,
                onAdd: _quickConnect,
                onConnect: (device, mode) =>
                    _connect(recent: device, mode: mode),
                onAction: _editRecent,
              ),
            ),
            WorkspaceDestination.settings => ListenableBuilder(
              listenable: _settingsUpdates,
              builder: (context, _) => SettingsPage(
                category: _settingsCategory.value,
                onCategory: (value) => _settingsCategory.value = value,
                preferences: _preferences,
                appearanceSaving: !_canChangeTheme,
                onAppearanceChanged: _saveAppearance,
                host: _host,
                saving:
                    _saving || _loadingPreferences || widget.desktop == null,
                onSave: (settings) async {
                  await _savePreferences(settings);
                },
                onReceiverChanged: _changeReceiver,
                onResetPresets: _clearPresets,
                onTemporaryPassword: _temporaryPassword,
                suggestedDirectory: _directoryRequest?.origin,
                onCancelDirectory: _directoryRequest == null
                    ? null
                    : () => _finishDirectoryRequest(false),
                onSaveProxy: (proxy, password) => _savePreferences(
                  _preferences.withValue('proxy', proxy),
                  proxyPassword: password,
                  reloadProxy: true,
                ),
              ),
            ),
            WorkspaceDestination.feedback => ListenableBuilder(
              listenable: _feedbackUpdates,
              builder: (context, _) =>
                  FeedbackPage(host: _host, mediaReports: _wall.mediaReports),
            ),
            WorkspaceDestination.wall => RemoteFileTransferScope(
              request: _requestLocalFiles,
              child: WallPage(
                wall: _wall,
                onConnect: () => _quickConnect(mode: DeviceConnectionMode.wall),
                onTransfer: _openTransfers,
              ),
            ),
            WorkspaceDestination.assist ||
            WorkspaceDestination.transfer => const SizedBox.shrink(),
          },
      ],
    );
  }
}

class _EditLabelDialog extends StatefulWidget {
  const _EditLabelDialog({
    required this.title,
    required this.value,
    required this.limit,
    this.hint,
  });

  final String title, value;
  final int limit;
  final String? hint;

  @override
  State<_EditLabelDialog> createState() => _EditLabelDialogState();
}

class _EditLabelDialogState extends State<_EditLabelDialog> {
  late final _text = TextEditingController(text: widget.value);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: widget.title,
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: () => Navigator.pop(context, _text.text),
        child: const Text('保存'),
      ),
    ],
    child: NdInput(
      controller: _text,
      autofocus: true,
      hint: widget.hint,
      inputFormatters: [LengthLimitingTextInputFormatter(widget.limit)],
      onSubmitted: (text) => Navigator.pop(context, text),
    ),
  );
}
