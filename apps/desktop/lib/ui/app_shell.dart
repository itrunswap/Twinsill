import 'dart:async';
import 'dart:io'
    show
        OSError,
        Platform,
        FileSystemException,
        FileSystemEntity,
        FileSystemEntityType,
        File;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../assist/assist_page.dart';
import '../assist/mac_permission_panel.dart';
import '../assist/enrollment_dialog.dart';
import '../assist/temporary_password_dialog.dart';
import '../connection/add_device_dialogs.dart';
import '../connection/desktop_settings.dart';
import '../connection/password_policy.dart';
import '../connection/window_connection.dart';
import '../connection/device_id.dart';
import '../connection/desktop_version.dart';
import '../connection/directory_origin.dart';
import '../connection/session_permissions.dart';
import '../connection/target_validator.dart';
import '../devices/device_history.dart';
import '../devices/device_identity.dart';
import '../devices/devices_page.dart';
import '../devices/lan_discovery.dart';
import '../lan/connect_dialog.dart';
import '../lan/connection_approval_dialog.dart';
import '../lan/connection_password.dart';
import '../lan/host_controller.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/session_status.dart';
import '../lan/session_window.dart';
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
import '../wall/wall_controller.dart';
import '../wall/wall_page.dart';
import '../wall/wall_session.dart';
import '../wall/wall_window.dart';
import 'components/nd_components.dart';
import 'host_file_access_bar.dart';
import 'theme/nd_theme_controller.dart';
import 'window_title_bar.dart';
import 'workspace_sidebar.dart';

part 'workspace_commands.dart';
part 'workspace_connections.dart';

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

enum _SessionReuse {
  absent,
  opened,
  focused,
  pending,
  failed;

  bool get succeeded => this == opened || this == focused;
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
  HostRequest? _consentRequest;
  late final _history = DeviceHistory(
    widget.desktop,
    includeInRefresh: (device) =>
        _inCurrentDirectory(device) && _host?.isLocalDevice(device) != true,
  );
  late final _discovery = LanDiscovery(
    widget.desktop == null
        ? null
        : () => widget.desktop!.local({'operation': 'discover_lan'}),
  );
  late final _wall = WallController(
    widget.desktop,
    onEnded: _sessionEnded,
    onDeckChanged: _publishDeck,
    onConnectionLost: _endViewer,
    appearance: () => _appearance.value,
  );
  final _joiningWall = <int>{};
  int get _wallMonitorCount => _wall.sessions.where((s) => s.inWall).length;
  bool get _desktopFull => _wall.isFull;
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
  final _liveIdentities = ValueNotifier(<SessionTarget, LiveDeviceIdentity>{});
  Timer? _metadataReload, _windowIdentityPoll;
  bool _saving = false;
  bool _loadingPreferences = true;
  bool _paletteOpen = false;
  bool _quickConnectOpen = false;
  int _wallGeneration = 0;
  bool _fileCenterVisited = false;
  final _fileRecipient = ValueNotifier<FileRecipientRequest?>(null);
  late final OnKeyEventCallback _globalCommandHandler = _commandKey;
  ({bool id, bool lan})? _receiverModes;
  ({String origin, Completer<bool> result})? _directoryRequest;
  late final _devicesUpdates = Listenable.merge([
    _settingsChanges,
    _liveIdentities,
    _host,
    _history,
    _discovery,
    _wall,
    _files,
    _fileRecipient,
    _connecting,
  ]);
  late final _sidebarUpdates = Listenable.merge([
    _devicesUpdates,
    _location,
    _transfers.activeCountChanges,
  ]);
  late final _sidebarWidthUpdates = Listenable.merge([_location, _wall]);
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
    WallWindow.onHomeEvents(
      stateChanged: _updateExternalWall,
      connectTargets: _connectWallTargets,
      requestConnect: () => _quickConnect(mode: DeviceConnectionMode.wall),
      popOutSession: _popOutFromWall,
      focusDeckTab: (id) async =>
          _wall.byViewer(id)?.inDeck == true && await SessionWindow.focus(id),
      requestFiles: _requestFiles,
      openSender: _openLocalSender,
      sessionEnded: _sessionEnded,
      closed: () {
        _wallGeneration++;
        _joiningWall.clear();
        _updateExternalWall(0, const []);
        unawaited(_loadRecent());
      },
    );
    if (widget.desktop case final desktop?) {
      FileTransferWindow.onHomeEvents(
        closed: _files.windowClosed,
        quickConnect: _quickConnectFromFileDeck,
        fromRemote: _requestFiles,
        openSender: _openSender,
      );
      SessionWindow.onClosed(
        (viewer) {
          _wall.windowClosed(viewer);
          _publishDeck();
        },
        viewerEnded: _endViewer,
        pinToWall: _pinToWall,
        displayPreferences: _sessionDisplayPreferences,
        onQuickConnect: _quickConnectFromDeck,
        onQuickConnectTarget: _connectDeckTarget,
      );
      final host = HostController(
        desktop,
        defaultDirectory: widget.defaultDirectory,
        onFileTransfer: _hostNotices.receive,
        onFileSessionEnded: _hostNotices.sessionEnded,
      );
      _host = host;
      host.addListener(_hostChanged);
      _history.addListener(_syncPresenceTimer);
      _wall.addListener(_syncLiveIdentities);
      _files.addListener(_syncLiveIdentities);
      unawaited(_loadRecent(hostReady: host.initialize()));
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
    _metadataReload?.cancel();
    _windowIdentityPoll?.cancel();
    _wall.removeListener(_syncLiveIdentities);
    _files.removeListener(_syncLiveIdentities);
    _liveIdentities.dispose();
    _fileRecipient.dispose();
    _files.dispose();
    _transfers.dispose();
    WallWindow.onHomeEvents();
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

  Future<void> _loadRecent({Future<void>? hostReady}) async {
    await Future.wait([?hostReady, _history.load()]);
    if (mounted && _page == WorkspaceDestination.assist) _trackVisibleDevices();
  }

  void _sessionEnded(String? issue) {
    if (!mounted) return;
    if (issue != null) _notice(issue);
    unawaited(_loadRecent());
  }

  void _syncLiveIdentities() {
    final desktop = widget.desktop;
    if (desktop == null || !mounted) return;
    final next = <SessionTarget, LiveDeviceIdentity>{};
    void observe(SessionTarget target, DesktopInfo info) {
      final name = info.hostName ?? next[target]?.name;
      final os = normalizeDeviceOs(info.remoteOs) ?? next[target]?.os;
      if (name != null || os != null) next[target] = (name: name, os: os);
    }

    for (final session in _files.sessions) {
      observe(session.target, session.info);
    }
    for (final session in _wall.tiles) {
      observe(session.target, session.info);
    }
    // Detached engines own their screen polling. Only read their metadata
    // snapshots here, without binding any additional textures.
    final windows = {
      for (final session in _wall.sessions)
        if (session.inDeck || session.externalWall)
          session.target: session.viewer,
    };
    if (windows.isEmpty) {
      _windowIdentityPoll?.cancel();
      _windowIdentityPoll = null;
    } else {
      _windowIdentityPoll ??= Timer.periodic(const Duration(seconds: 1), (_) {
        // Also cover an engine that missed a terminal viewer notification.
        for (final session in _wall.sessions.toList()) {
          if ((session.inDeck || session.externalWall) &&
              WallController.sessionIssue(
                    desktop.preview.inspect(session.viewer).status,
                    session,
                  ) !=
                  null) {
            _endViewer(session.viewer);
          }
        }
        _syncLiveIdentities();
      });
      windows.forEach(
        (target, viewer) => observe(target, desktop.inspect(viewer)),
      );
    }

    final previous = _liveIdentities.value;
    if (mapEquals(previous, next)) return;
    _liveIdentities.value = next;
    final saved = {
      for (final device in _history.devices) recentTarget(device): device,
    };
    final changed = next.entries.any((entry) {
      final meta = entry.value;
      if (previous[entry.key] == meta) return false;
      final device = saved[entry.key];
      return meta.name != null && meta.name != device?.hostName ||
          meta.os != null && meta.os != normalizeDeviceOs(device?.hostOs);
    });
    if (changed) {
      _metadataReload?.cancel();
      _metadataReload = Timer(
        const Duration(milliseconds: 350),
        () => unawaited(_history.load()),
      );
    }
  }

  RecentDevice _withMetadata(RecentDevice device) {
    final target = recentTarget(device);
    final live = _liveIdentities.value[target];
    final nearby = _discovery.devices
        .where((peer) => peer.target == target)
        .firstOrNull;
    final display = DeviceDisplayInfo.resolve(
      device,
      liveHostName: live?.name,
      liveOs: live?.os,
      discoveredName: nearby?.label,
      discoveredOs: nearby?.os,
    );
    return device.withHostMetadata(display.hostName, display.os);
  }

  void _hostChanged() {
    if (!mounted) return;
    _updateDiscovery();
    _syncPresenceTimer();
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
    if (!identical(_consentRequest, request) && current != null) {
      _consentDialog = null;
      _consentRequest = null;
      if (current.isActive) navigator.removeRoute(current);
    }
    if (host != null &&
        request == null &&
        !host.enrollmentDialogVisible &&
        (host.shouldShowPermissionGuide || host.shouldPromptEnrollment)) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted || host.request != null || host.enrollmentDialogVisible) {
          return;
        }
        if (host.shouldShowPermissionGuide) {
          await showMacPermissionGuide(context, host);
        } else if (host.shouldPromptEnrollment) {
          await showEnrollmentDialog(context, host);
        } else {
          return;
        }
        if (mounted) _hostChanged();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    if (request == null || host == null || _consentDialog != null) return;
    var decided = false;
    String? saveTo;
    var quickFiles = QuickFiles.off;
    final dialog = NdModal.route<void>(
      context,
      barrierDismissible: false,
      builder: (_) => ConnectionApprovalDialog(
        request: request,
        simple: host.settings.approvalPolicy == ApprovalPolicy.manual,
        allowFileChanges: host.settings.permissions.allowFileChanges,
        onSaveTo: (path) => saveTo = path,
        onQuickFiles: (mode) => quickFiles = mode,
        onDecision: (decision, capabilities, remember) {
          if (decided || !identical(_consentRequest, request)) return;
          decided = true;
          host.decide(
            request,
            decision,
            capabilities: capabilities,
            rememberController: remember,
            saveTo: saveTo,
            quickFiles: quickFiles,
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
    _consentRequest = request;
    unawaited(
      navigator.push(dialog).then((_) {
        if (identical(_consentDialog, dialog)) {
          _consentDialog = null;
          _consentRequest = null;
        }
        if (!decided && identical(host.request, request)) {
          host.decide(request, 'deny');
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
    FileCenterBatch? batch,
    String? group,
  }) async {
    if (_connecting.value || (recent == null && input == null)) return null;
    _connecting.value = true;
    try {
      return await _connectTarget(
        recent,
        input,
        mode,
        openFileWindow,
        group: group,
        batch: batch,
      );
    } finally {
      if (mounted) _connecting.value = false;
    }
  }

  Future<FileSession?> _connectTarget(
    RecentDevice? recent,
    AssistTarget? input,
    DeviceConnectionMode mode,
    bool openFileWindow, {
    FileCenterBatch? batch,
    String? group,
    WindowConnection? source,
  }) async {
    final notice = source?.report ?? _notice;
    final fileOnly = mode == DeviceConnectionMode.files;
    final sending = batch != null;
    final delivery = <(String, int?)>[];
    if (sending) {
      if (!fileOnly ||
          openFileWindow ||
          batch.paths.isEmpty ||
          batch.paths.length > TransferCenter.maxFiles) {
        notice('请选择要发送的文件或文件夹。');
        return null;
      }
      try {
        for (final item in batch.paths.entries) {
          final type = await FileSystemEntity.type(
            item.key,
            followLinks: false,
          );
          if (type !=
              (item.value
                  ? FileSystemEntityType.directory
                  : FileSystemEntityType.file)) {
            notice('文件已变化或不可访问，请重新选择。');
            return null;
          }
          delivery.add((
            fileName(item.key),
            item.value ? null : await File(item.key).length(),
          ));
        }
      } on FileSystemException {
        notice('无法读取待发送文件，请检查文件和权限。');
        return null;
      }
      if (!mounted) return null;
    }
    final byIp = input?.lan ?? (recent?.origin == null);
    final host = _host;
    final validator = widget.validator;
    final desktop = widget.desktop;
    if (validator == null || desktop == null) {
      notice('当前构建未加载远控核心。');
      return null;
    }
    final recentKey = recent == null ? null : recentTarget(recent);
    if (recentKey != null && !sending) {
      if (fileOnly) {
        final (:session, :issue) = await _reuseFileSession(
          recentKey,
          source: source,
          identity: recent?.identity,
        );
        if (!mounted || source?.active() == false) return null;
        if (issue != null) {
          notice(issue);
          return null;
        }
        if (session != null) {
          return _useFileSession(session, openFileWindow, source: source);
        }
      } else if (source == null &&
          await _useExistingDesktop(recentKey, mode, group)) {
        return null;
      }
    }
    if (!mounted) return null;
    final oldDirectory = recent?.origin;
    if (oldDirectory != null && oldDirectory != host?.directoryOrigin) {
      if (source != null) {
        notice('请先在设置中切换到此设备的连接服务。');
        return null;
      }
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
      notice('请核对对方识别码、IP 或端口。');
      return null;
    }
    final origin = byIp ? null : host?.directoryOrigin;
    if (!byIp && origin == null) {
      notice('请先在设置中配置 ID 服务。');
      return null;
    }
    final port = byIp ? int.parse(portText) : 0;
    final target = sessionTarget(origin, address, port);
    if (sending) {
      final remote = _wall.sessionFor(target);
      final launch = remote?.launch;
      if (launch != null) {
        final viewer = remote?.viewer ?? launch.viewer;
        final expected =
            recent?.identity ??
            _history.devices
                .where((device) => recentTarget(device) == target)
                .firstOrNull
                ?.identity;
        if (batch.conflict == 'keep_both') {
          final borrowed = _files.quickDelivery(launch, viewer, expected);
          if (borrowed != null) return borrowed;
        }
        final info = desktop.inspect(viewer);
        if (desktop.preview.inspect(viewer).status != 2 ||
            info.identity == null ||
            info.identity!.isEmpty ||
            expected != null && info.identity != expected ||
            launch.identity != null && launch.identity != info.identity) {
          notice('设备身份已变化，请重新核对接收设备。');
          return null;
        }
      }
    }
    if (fileOnly && !sending) {
      final (:session, :issue) = await _reuseFileSession(
        target,
        source: source,
        identity: recent?.identity,
        tryCompanion: target != recentKey,
      );
      if (!mounted || source?.active() == false) return null;
      if (issue != null) {
        notice(issue);
        return null;
      }
      if (session != null) {
        return _useFileSession(session, openFileWindow, source: source);
      }
    } else if (!fileOnly &&
        source == null &&
        await _useExistingDesktop(target, mode, group)) {
      return null;
    }
    if (!mounted) return null;
    if (fileOnly ? _files.isFull : _desktopFull) {
      notice(fileOnly ? '文件连接数已达上限，请先断开一项。' : '已打开 16 路会话，请先断开一项。');
      return null;
    }
    if (desktop.viewerPoolFull) {
      notice(NativeDesktop.viewerLimitMessage);
      return null;
    }
    final label = recent != null
        ? DeviceDisplayInfo.resolve(_withMetadata(recent)).title
        : byIp
        ? LanTarget(address, portText).endpoint
        : address;
    final settings = host?.settings ?? const DesktopSettings();
    final permissions = _outgoingPermissions(
      settings.permissions,
      mode: mode,
      delivery: sending,
    );
    final collaboration = desktop.collaboration != null;
    if (fileOnly && !collaboration) {
      notice('当前构建缺少文件传输功能。');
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
        remember: _preferences.savePasswords && (input?.remember ?? true),
        stored: !supplied && saved,
      );
    } else if (source != null) {
      password = await source.password(
        target: label,
        permissions: permissions,
        allowRemember: _preferences.savePasswords,
        collaboration: collaboration,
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
    final credential = password?.withSavePolicy(_preferences.savePasswords);
    if (!mounted || source?.active() == false || credential == null) {
      return null;
    }
    if (!byIp && origin != host?.directoryOrigin) {
      notice('ID 服务已切换，请重新选择设备。');
      return null;
    }
    final dialog = ConnectDialog(
      delivery: delivery,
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
      onAllocationFailed: notice,
    );
    final launch = source != null
        ? await dialog.connectSilently(source)
        : await NdModal.show<SessionWindowLaunch>(
            context,
            barrierDismissible: false,
            builder: (_) => dialog,
          );
    if (launch == null) return null;
    if (!mounted || source?.active() == false) {
      await desktop.preview.stop(launch.viewer);
      return null;
    }
    if (fileOnly) {
      final file = await _files.add(launch, delivery: sending);
      if (!mounted) return null;
      if (file == null) {
        notice(_files.isFull ? '文件连接数已达上限，请先断开一项。' : '被控端尚未授权文件传输。');
        return null;
      }
      unawaited(_loadRecent());
      return _useFileSession(file, openFileWindow, source: source);
    }
    if (mode == DeviceConnectionMode.wall) {
      if (!await _joinWall(launch, source: source)) return null;
    } else if (source != null) {
      await _openInDeck(launch, source);
    } else if (_wall.add(launch, activate: false, inWall: false)
        case final session?) {
      final result = await _openDeviceSession(session, mode);
      if (!result.succeeded) return null;
    } else {
      if (_wall.isFull) notice('已打开 16 路会话，请先断开一项。');
      await desktop.preview.stop(launch.viewer);
      return null;
    }
    if (mounted &&
        source?.error == null &&
        group != null &&
        group.trim().isNotEmpty) {
      await _saveConnectionGroup(target, group, notice);
    } else if (mounted) {
      await _loadRecent();
    }
    return null;
  }

  void _publishDeck() {
    if (!mounted) return;
    unawaited(WallWindow.updateDeck(_wall.deckSessions.map((s) => s.launch)));
  }

  void _updateExternalWall(int count, List<SessionWindowLaunch> targets) {
    if (!mounted) return;
    final viewers = {for (final launch in targets) launch.viewer};
    for (final session in _wall.sessions.toList()) {
      if (session.externalWall &&
          !viewers.contains(session.viewer) &&
          (!_joiningWall.contains(session.viewer) ||
              count >= WallController.maxSessions)) {
        _wall.externalClosed(session);
      }
    }
    for (final launch in targets) {
      final key = sessionTarget(launch.origin, launch.address, launch.port);
      final session = _wall.sessionFor(key);
      if (session == null) {
        // A queued snapshot must not recreate a viewer that was already ended.
        final status = widget.desktop?.preview.inspect(launch.viewer).status;
        if (status == null ||
            sessionError(status, byId: launch.origin != null) != null) {
          unawaited(WallWindow.removeSession(launch.viewer));
          continue;
        }
        _wall.add(launch, activate: false, external: true);
      } else if (session.viewer == launch.viewer && !session.inWall) {
        _wall.setWall(session, external: true);
      }
    }
    _publishDeck();
  }

  void _endViewer(int viewer) {
    final session = _wall.byViewer(viewer);
    if (session == null) return;
    _joiningWall.remove(viewer);
    widget.desktop?.preview.forceDisconnect(viewer);
    if (session.inDeck) unawaited(SessionWindow.removeTab(viewer));
    if (session.externalWall) unawaited(WallWindow.removeSession(viewer));
    _wall.forget(session);
    _publishDeck();
  }

  Future<bool> _pinToWall(int viewer) async {
    final session = _wall.byViewer(viewer);
    if (session == null || !session.inDeck) return false;
    return (await _openDeviceSession(
      session,
      DeviceConnectionMode.wall,
    )).succeeded;
  }

  Future<bool> _joinWall(
    SessionWindowLaunch launch, {
    WindowConnection? source,
    WallSession? existing,
  }) async {
    final preview = widget.desktop!.preview;
    if (_joiningWall.contains(launch.viewer)) return false;
    final session =
        existing ?? _wall.add(launch, activate: false, inWall: false);
    if (session == null) {
      preview.release(launch.viewer);
      return false;
    }
    if (existing != null && !preview.retain(launch.viewer)) return false;
    // Reserve the tile before starting the engine. The deck can close while
    // addSession is pending without dropping the wall's independent reference.
    _joiningWall.add(launch.viewer);
    final generation = _wallGeneration;
    _wall.setWall(session, external: true);
    final bool? added;
    try {
      added = await WallWindow.addSession(launch, inDeck: session.inDeck);
    } finally {
      if (generation == _wallGeneration) _joiningWall.remove(launch.viewer);
    }
    // A later wall can already be watching the same viewer by the time an
    // old window replies. Only roll back the old request's unused reference.
    if (generation != _wallGeneration) {
      if (added != true) preview.release(launch.viewer);
      return false;
    }
    if (added == true) {
      if (mounted && _wall.byViewer(launch.viewer) == session) {
        _publishDeck();
        return true;
      }
      if (mounted) unawaited(WallWindow.removeSession(launch.viewer));
      return false;
    }
    if (mounted &&
        added == null &&
        source == null &&
        _wall.byViewer(launch.viewer) == session) {
      _wall.setWall(session, external: false);
      _wall.back();
      _selectPage(WorkspaceDestination.wall, keepFocus: true);
      return true;
    }
    preview.release(launch.viewer);
    if (mounted) {
      _wall.externalClosed(session);
      if (existing == null) {
        (source?.report ?? _notice)(
          _wall.isFull ? '已打开 16 路会话，请先断开一项。' : '屏幕墙未接收该会话。',
        );
      }
    }
    return false;
  }

  Future<bool> _popOutFromWall(SessionWindowLaunch launch) async {
    final session = _wall.byViewer(launch.viewer);
    if (session == null ||
        !session.externalWall ||
        session.target !=
            sessionTarget(launch.origin, launch.address, launch.port)) {
      return false;
    }
    return _wall.popOut(session, launch: launch);
  }

  Future<CompanionConnectResult> _reuseFileSession(
    SessionTarget target, {
    WindowConnection? source,
    String? identity,
    bool tryCompanion = true,
  }) async {
    final remote = _wall.sessionFor(target);
    final launch = remote?.launch;
    final viewer = remote?.viewer ?? launch?.viewer;
    final connected =
        viewer != null && widget.desktop?.preview.inspect(viewer).status == 2;
    final live = connected ? widget.desktop?.inspect(viewer).identity : null;
    // An endpoint may now belong to another machine. Only the authenticated
    // peer and its matching history entry can identify a reusable manager.
    final expected =
        identity ??
        _history.devices
            .where((device) => recentTarget(device) == target)
            .firstOrNull
            ?.identity;
    if (connected &&
        (live == null ||
            live.isEmpty ||
            expected != null && live != expected ||
            launch?.identity != null && launch?.identity != live)) {
      return (session: null, issue: '设备身份已变化，请核对设备后重连。');
    }
    // A discovered address may have no history yet. Opening its already-live
    // file tab still requires the same pinned and currently verified identity.
    final current = launch == null ? _files.sessionFor(target)?.identity : null;
    final session = _files.reusableSessionFor(
      target,
      identity: live ?? expected ?? current,
    );
    // Reuse a pending companion even at capacity. Otherwise report the
    // limit once in _connectTarget, before prompting for a password.
    if (session == null &&
        tryCompanion &&
        (_files.isConnecting(target) ||
            !_files.isFull && widget.desktop?.viewerPoolFull != true)) {
      // Passive reuse must never request new permissions. Without an existing
      // grant the caller continues through its regular file-only connection.
      if (launch != null &&
          connected &&
          (expected == null || expected == live) &&
          (_files.isConnecting(target) ||
              _desktopFiles(viewer) != 0 ||
              hasManagerLink(
                widget.desktop?.collaboration?.toolbarState(viewer).grant ?? 0,
              ))) {
        final result = await _files.companionResult(
          launch,
          viewer,
          notify: false,
          active: source?.active,
        );
        // A rejected or expired linked request must not be retried as an
        // independent file connection in the same user action.
        return result.session == null && result.issue == null
            ? (session: null, issue: '远控会话已变化，请重新打开文件传输。')
            : result;
      }
    }
    return (session: session, issue: null);
  }

  int _desktopFiles(int viewer) =>
      (widget.desktop?.collaboration?.toolbarState(viewer).grant ?? 0) &
      _fileCapabilities;

  Future<FileSession?> _useFileSession(
    FileSession session,
    bool openWindow, {
    WindowConnection? source,
  }) async {
    if (source != null) {
      if (!source.active()) return null;
      if (!await _files.show(session)) {
        source.report('未能打开文件标签。');
      }
    } else if (openWindow) {
      await _showFileSession(session);
    }
    return mounted ? session : null;
  }

  Future<bool> _useExistingDesktop(
    SessionTarget target,
    DeviceConnectionMode mode,
    String? group,
  ) async {
    final result = await _reuseDesktopSession(target, mode);
    if (!mounted || result == _SessionReuse.absent) return false;
    if (result.succeeded) {
      await _saveConnectionGroup(target, group, _notice);
    } else {
      _notice(
        result == _SessionReuse.pending ? '正在打开屏幕墙，请稍后重试。' : '未能打开已有会话，请重试。',
      );
    }
    // An existing session still owns its target when activation fails.
    return true;
  }

  Future<_SessionReuse> _reuseDesktopSession(
    SessionTarget target,
    DeviceConnectionMode mode,
  ) async {
    final session = _wall.sessionFor(target);
    if (session == null) return _SessionReuse.absent;
    return _openDeviceSession(session, mode);
  }

  static final _fileCapabilities =
      CollaborationCapability.fileRead.bit |
      CollaborationCapability.fileWrite.bit;

  bool get _canRequestFiles => widget.desktop?.collaboration != null;

  DesktopPermissions _outgoingPermissions(
    DesktopPermissions settings, {
    required DeviceConnectionMode mode,
    bool delivery = false,
  }) {
    final clipboard = _preferences.get<bool>('clipboard');
    final bit = CollaborationCapability.clipboard.bit;
    final capabilities = settings.outgoing.desktopCapabilities;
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
        capabilities: delivery
            ? CollaborationCapability.fileDrop.bit
            : _fileCapabilities,
      ),
      DeviceConnectionMode.wall => SessionPermissions(
        control: settings.outgoing.control,
        capabilities: configured,
      ),
    };
    return DesktopPermissions(
      deviceAuthorization: settings.deviceAuthorization,
      incoming: settings.incoming,
      allowFileChanges: settings.allowFileChanges,
      outgoing: outgoing,
    );
  }

  Future<_SessionReuse> _openDeviceSession(
    WallSession session,
    DeviceConnectionMode mode, {
    int? tab,
  }) async {
    if (mode == DeviceConnectionMode.files) return _SessionReuse.failed;
    if (mode == DeviceConnectionMode.wall) {
      if (_joiningWall.contains(session.viewer)) {
        return _SessionReuse.pending;
      }
      if (!session.inWall) {
        final joined = await _joinWall(
          session.windowLaunch(
            workspace: _preferences,
            theme: _appearance.value,
          ),
          existing: session,
        );
        return joined ? _SessionReuse.opened : _SessionReuse.failed;
      }
      if (session.externalWall) {
        return await WallWindow.selectSession(session.viewer)
            ? _SessionReuse.focused
            : _SessionReuse.failed;
      }
      _wall.back();
      if (!session.inDeck) _wall.select(session);
      _selectPage(WorkspaceDestination.wall, keepFocus: true);
      return _SessionReuse.focused;
    }
    if (session.inDeck) {
      return await SessionWindow.focus(session.viewer)
          ? _SessionReuse.focused
          : _SessionReuse.failed;
    }
    if (session.localTile) session.poll(inspectHidden: true);
    final launch = session.windowLaunch(
      workspace: _preferences,
      theme: _appearance.value,
      paused: mode == DeviceConnectionMode.view && session.inWall ? true : null,
    );
    if (await _wall.popOut(session, tab: tab, launch: launch)) {
      return _SessionReuse.opened;
    }
    if (!mounted || _wall.sessionFor(session.target) != session) {
      return _SessionReuse.failed;
    }
    if (session.externalWall) {
      return await WallWindow.selectSession(session.viewer)
          ? _SessionReuse.focused
          : _SessionReuse.failed;
    }
    if (!session.localTile) return _SessionReuse.failed;
    if (mode == DeviceConnectionMode.view) session.setControlPaused(true);
    _wall.focus(session);
    _selectPage(WorkspaceDestination.wall, keepFocus: true);
    return _SessionReuse.focused;
  }

  Future<void> _quickConnectFromDeck(int tab) => _quickConnect(forDeck: tab);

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
    return FileCenterDevice(
      _withMetadata(device),
      online: _deviceOnline(device, discovered: discovered),
      connected: file != null,
      // A read-only manager grant says nothing about one-batch deliveries.
    );
  }

  Future<FileSession?> _connectFileAddress(
    String text,
    FileCenterBatch? batch,
  ) async {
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
    final target = sessionTarget(origin, address, port);
    final name = value.toLowerCase();
    final matching = _fileCenterDevices()
        .where((item) {
          if (isId || isLan) return item.target == target;
          final display = item.display;
          return display.title.toLowerCase() == name ||
              display.hostName?.toLowerCase() == name;
        })
        .take(2)
        .toList();
    if (matching.length > 1) {
      _notice('有多台设备使用这个名称，请输入设备代码或局域网地址。');
      return null;
    }
    final device = matching.firstOrNull?.device;
    if (device != null) {
      return _connect(
        recent: device,
        mode: DeviceConnectionMode.files,
        openFileWindow: false,
        batch: batch,
      );
    }
    if (!isId && !isLan) {
      _notice('请输入 9 位设备代码、已知电脑名、别名或局域网地址。');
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
        remember: null,
      ),
      mode: DeviceConnectionMode.files,
      openFileWindow: false,
      batch: batch,
    );
  }

  List<RecentDeviceChoice> _wallConnectDevices() {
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

  RecentDeviceChoice _wallConnectDevice(
    RecentDevice device,
    SessionTarget target, {
    required bool discovered,
  }) {
    final session = _wall.sessionFor(target);
    return RecentDeviceChoice(
      device: _withMetadata(device),
      online:
          session?.ready == true ||
              session?.inWall == true ||
              session?.inDeck == true ||
              _files.sessionFor(target) != null ||
              discovered
          ? true
          : switch (_devicePresence(device)) {
              '上次查询在线' => true,
              '上次查询离线' => false,
              _ => null,
            },
      inDeck: session?.inDeck == true,
      disabledReason: session?.inWall == true ? '已在屏幕墙' : null,
    );
  }

  Future<void> _wakeDevice(RecentDevice device) async {
    final desktop = widget.desktop;
    final mac = device.macAddress;
    if (desktop == null || mac == null) return;
    final relays = <int, String>{
      for (final session in _wall.sessions)
        if (session.target != recentTarget(device) &&
            desktop.preview.inspect(session.viewer).status == 2 &&
            desktop.inspect(session.viewer).wolRelay)
          session.viewer: session.label,
    };
    final route = await showWakeDialog(context, device, relays);
    if (!mounted || route == null) return;
    try {
      final response = await desktop.local({
        'operation': 'wake_lan',
        'mac': mac,
        if (route != 0) 'relay_viewer': route,
      });
      if (!mounted) return;
      _notice(switch (response) {
        {'ok': 'ok'} || {'ok': {'kind': 'ok'}} => '已发送唤醒包。设备上线可能需要一些时间。',
        {'error': 'busy'} => '跳板设备忙或发送过于频繁，请稍后再试。',
        _ => '未能发送唤醒包，请检查局域网和跳板连接。',
      });
    } on StateError {
      if (mounted) _notice('无法发送唤醒包。');
    }
  }

  Future<void> _editRecent(RecentDevice device, RecentAction action) async {
    switch (action) {
      case RecentAction.wake:
        await _wakeDevice(device);
        return;
      case RecentAction.presence:
        await _history.checkPresence(device);
        return;
      case RecentAction.disconnect:
        final target = recentTarget(device);
        if (_wall.sessionFor(target) case final session?) {
          _endViewer(session.viewer);
        }
        return;
      case RecentAction.mac:
      case RecentAction.rename:
      case RecentAction.group:
      case RecentAction.forget:
      case RecentAction.remove:
        break;
    }
    if (!mounted) return;
    final display = DeviceDisplayInfo.resolve(_withMetadata(device));
    final value = switch (action) {
      RecentAction.mac => await editDeviceMac(context, device.macAddress),
      RecentAction.rename => await _editLabel(
        '编辑别名',
        display.manualAlias ?? display.hostName ?? '',
        64,
      ),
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
        ((action == RecentAction.group || action == RecentAction.mac) &&
            value == null)) {
      return;
    }
    if (action == RecentAction.remove) {
      final label = display.hasName
          ? '${display.title} · ${display.code}'
          : display.code;
      if (!await _confirmRemoval(label)) return;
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

  void _notice(String message) => NdToastOverlay.show(
    context,
    message,
    bottomInset: _page == WorkspaceDestination.transfer
        ? TransferPage.maxFooterHeight
        : 0,
  );

  Future<void> _openWall() async {
    final opened = await WallWindow.open(
      WallWindowLaunch(
        preferences: _preferences.withThemeMode(_appearance.value),
      ),
    );
    if (opened || !mounted) return;
    _wall.back();
    _selectPage(WorkspaceDestination.wall, keepFocus: true);
  }

  void _selectPage(WorkspaceDestination page, {bool keepFocus = false}) {
    if (page == WorkspaceDestination.wall && !keepFocus) {
      unawaited(_openWall());
      return;
    }
    if (page == _page) return;
    FocusManager.instance.primaryFocus?.unfocus();
    if (page != WorkspaceDestination.settings) _finishDirectoryRequest(false);
    if (page == WorkspaceDestination.transfer) _fileCenterVisited = true;
    _location.value = page;
    _wall.show(page == WorkspaceDestination.wall);
    _trackVisibleDevices();
  }

  void _trackVisibleDevices() {
    _updateDiscovery();
    if (widget.desktop == null) return;
    _syncPresenceTimer();
    _refreshVisibleDevices();
  }

  bool _inCurrentDirectory(RecentDevice device) =>
      device.origin != null && device.origin == _host?.directoryOrigin;

  void _refreshVisibleDevices() {
    if (_showsDevices) {
      unawaited(_history.refresh());
      return;
    }
    for (final device in _recent.where(_inCurrentDirectory)) {
      unawaited(_history.checkPresence(device));
    }
  }

  void _syncPresenceTimer() {
    final visible = _showsDevices ? _history.devices : _recent;
    if (!visible.any(_inCurrentDirectory)) {
      _devicePresenceTimer?.cancel();
      _devicePresenceTimer = null;
      return;
    }
    _devicePresenceTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _refreshVisibleDevices();
      }
    });
  }

  List<RecentDevice> _recentDevices() {
    final seen = <SessionTarget>{};
    return _history.devices
        .where(
          (device) =>
              _host?.isLocalDevice(device) != true &&
              seen.add(recentTarget(device)),
        )
        .take(AssistPage.recentLimitFor(_preferences.assistLayout))
        .map(_withMetadata)
        .toList(growable: false);
  }

  Iterable<RecentDevice> get _recent =>
      _page == WorkspaceDestination.assist ? _recentDevices() : const [];

  bool get _showsDevices =>
      _page == WorkspaceDestination.devices ||
      _page == WorkspaceDestination.transfer;

  void _updateDiscovery() => _discovery.configure(
    showing:
        _showsDevices ||
        _paletteOpen ||
        (_host?.loading == false &&
            _recent.any((device) => device.origin == null)),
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

  SessionWindowLaunch? _fileSource(int tab, int viewer) {
    final remote = _wall.sessions
        .where((item) => item.viewer == tab)
        .firstOrNull;
    // A reconnected tab can have a new viewer handle. It must still
    // identify the original authenticated device.
    if (tab != viewer) {
      final pinned =
          remote?.launch.identity ?? widget.desktop?.inspect(tab).identity;
      if (pinned == null ||
          pinned.isEmpty ||
          widget.desktop?.inspect(viewer).identity != pinned) {
        return null;
      }
    }
    return remote?.launch;
  }

  Future<bool> _openLocalSender(int viewer) => _openSender(viewer, viewer);

  Future<bool> _openSender(int tab, int viewer) async {
    if (!mounted) return false;
    final launch = _fileSource(tab, viewer);
    if (launch == null || !launch.videoEnabled) return false;
    // Resolve the peer locally. A child window cannot supply a new destination.
    final target = sessionTarget(launch.origin, launch.address, launch.port);
    if (!_fileCenterDevices().any((d) => d.target == target && d.canSelect)) {
      return false;
    }
    _fileRecipient.value = FileRecipientRequest(target);
    _selectPage(WorkspaceDestination.transfer);
    return true;
  }

  Future<int?> _requestFiles(int tab, int viewer, List<String> paths) async {
    final launch = _fileSource(tab, viewer);
    if (launch == null || !launch.videoEnabled) return null;
    final granted = _desktopFiles(viewer);
    if (paths.isNotEmpty && !canWriteFiles(granted)) {
      throw PlatformException(code: 'denied', message: '本次远控未授权上传，请使用文件中心。');
    }
    final initial = widget.desktop?.inspect(viewer);
    bool active() {
      if (!mounted ||
          _fileSource(tab, viewer) == null ||
          widget.desktop?.preview.inspect(viewer).status != 2) {
        return false;
      }
      final info = widget.desktop?.inspect(viewer);
      return initial?.identity == info?.identity &&
          initial?.generation == info?.generation;
    }

    final result = await _files.companionResult(
      launch,
      viewer,
      notify: false,
      requestAccess: paths.isEmpty && granted == 0,
      active: active,
    );
    if (!active()) return null;
    final file = result.session;
    if (file == null || file.capabilities & _fileCapabilities == 0) {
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
  bool? _deviceOnline(RecentDevice device, {bool? discovered}) {
    final target = recentTarget(device);
    if (_files.sessionFor(target) != null ||
        _wall.contains(target) ||
        (discovered ??
            _discovery.devices.any((item) => item.target == target))) {
      return true;
    }
    return switch (_devicePresence(device)) {
      '上次查询在线' => true,
      '上次查询离线' => false,
      _ => null,
    };
  }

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
    HostController host when host.incomingStarting => '正在建立来访连接',
    HostController host when host.peer != null => '本机正在共享',
    HostController host when host.directoryStatus == 'online' =>
      '本机可被控 · ID 在线',
    HostController host when host.needsEnrollment => '本机 ID 需要注册密钥',
    HostController host when host.directoryStatus == 'revoked' => '设备已被撤销',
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
    final layoutChanged = preferences.assistLayout != _preferences.assistLayout;
    final keyboardChanged = !preferences.sameKeyboardSettings(_preferences);
    final labelsChanged =
        preferences.tabShowDeviceCode != _preferences.tabShowDeviceCode;
    final savingChanged =
        preferences.savePasswords != _preferences.savePasswords;
    _preferences = preferences;
    if (layoutChanged && _page == WorkspaceDestination.assist) {
      _trackVisibleDevices();
    }
    _hostNotices.enabled = preferences.showHostFileTransferNotice;
    _wall.applyPreferences(preferences);
    _applyAppearance(preferences);
    if (keyboardChanged) {
      unawaited(SessionWindow.updateImeSettings(preferences));
    }
    if (labelsChanged) {
      unawaited(SessionWindow.updateTabLabels(preferences.tabShowDeviceCode));
    }
    if (savingChanged) {
      unawaited(SessionWindow.updateSavePasswords(preferences.savePasswords));
    }
  }

  void _applyAppearance(WorkspacePreferences preferences) {
    final previous = _appearance.value;
    _appearance.apply(preferences);
    if (_appearance.value != previous) {
      unawaited(SessionWindow.updateThemeMode(_appearance.value));
    }
  }

  Future<void> _saveAppearance(WorkspacePreferences changes) async {
    if (!_canChangeTheme) return;
    if (widget.desktop != null) {
      await _savePreferences(changes);
    } else {
      _applyWorkspacePreferences(changes);
      _settingsChanges.value++;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _settingsChanges,
    builder: (context, child) =>
        NdDeviceCoverScope(style: _preferences.deviceCoverStyle, child: child!),
    child: _shell(context),
  );

  Widget _shell(BuildContext context) => TransferScope(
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
                        sessions: _wallMonitorCount,
                        onlineDevices: _availableDevices,
                        transfers: _transfers.activeCount,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_host case final host?)
                            HostFileAccessBar(host: host),
                          Expanded(
                            child: ListenableBuilder(
                              listenable: _location,
                              builder: (_, _) => _workspace(version.data),
                            ),
                          ),
                        ],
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
                        allowMaximize: false,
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
              listenable: _devicesUpdates,
              builder: (context, _) => AssistPage(
                layout: _preferences.assistLayout,
                active: _page == WorkspaceDestination.assist,
                rememberPasswords: _preferences.savePasswords,
                host: _host,
                validator: widget.validator,
                connecting: _connecting.value,
                recentDevices: _recentDevices(),
                recentOnline: _deviceOnline,
                recentConnected: _isOpen,
                onConnectRecent: (device, mode) =>
                    _connect(recent: device, mode: mode),
                onViewAllDevices: () =>
                    _selectPage(WorkspaceDestination.devices),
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
                  recipient: _fileRecipient.value,
                  files: _files,
                  transfers: _transfers,
                  devices: _fileCenterDevices(),
                  active: _page == WorkspaceDestination.transfer,
                  connecting: _connecting.value,
                  connectDevice: (device, {required openWindow, batch}) =>
                      _connect(
                        recent: device,
                        batch: batch,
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
                layout: _preferences.devicesLayout,
                host: _host,
                devices: _history.devices,
                liveIdentities: _liveIdentities.value,
                discovered: _discovery.devices,
                presence: _devicePresence,
                sessionFor: (device) => _wall.sessionFor(recentTarget(device)),
                onExternalWall: (device) =>
                    _wall.sessionFor(recentTarget(device))?.externalWall ==
                    true,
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
              openSender: _openLocalSender,
              child: WallPage(
                wall: _wall,
                onConnect: (entry) => _quickConnect(
                  mode: DeviceConnectionMode.wall,
                  initial: entry,
                ),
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
