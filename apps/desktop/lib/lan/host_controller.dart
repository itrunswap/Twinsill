import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;

import '../connection/desktop_settings.dart';
import '../connection/password_policy.dart';
import '../connection/directory_origin.dart';
import '../connection/session_permissions.dart';
import '../connection/transport_engine.dart';
import '../transfer/host_transfer_notice.dart';
import '../ui/brand.dart';
import 'native_collaboration.dart'
    show CollaborationCapability, canReadFiles, canWriteFiles, isFileDelivery;
import 'native_desktop.dart';
import 'receiver_diagnostics.dart';

part 'host_enrollment.dart';
part 'host_permissions.dart';

enum QuickFiles {
  off('关闭'),
  receive('仅接收对方发来的文件'),
  both('允许双向传文件');

  const QuickFiles(this.label);
  final String label;
  static QuickFiles parse(Object? value) => switch (value) {
    'both' => both,
    'receive' => receive,
    _ => off,
  };
}

final class HostRequest {
  const HostRequest(
    this.id,
    this.peer,
    this.canControl,
    this.displays,
    this.capabilities,
    this.directory,
    this.controller, {
    this.controlNotice,
    this.quickLimit = QuickFiles.off,
    this.delivery = const [],
    this.inbox = '',
    this.share,
    this.askFileAccess = false,
    this.canRememberFiles = false,
    this.videoEnabled = true,
  });
  final int id;
  final String peer;
  final bool canControl;
  final bool displays;
  final int capabilities;
  final bool directory;
  final String? controller;
  final String? controlNotice;
  final QuickFiles quickLimit;
  final List<(String, int?)> delivery;
  final String inbox;
  final String? share;
  final bool askFileAccess;
  final bool canRememberFiles;
  final bool videoEnabled;

  static const shell = 64;
  bool get requestsShell => capabilities & shell != 0;
  bool get isDesktop => videoEnabled && !requestsShell;
  bool get isFileManagement =>
      !videoEnabled && !requestsShell && !isFileDelivery(capabilities);
  bool get canRemember =>
      controller?.isNotEmpty == true &&
      (isDesktop ||
          (isFileManagement &&
              canRememberFiles &&
              !askFileAccess &&
              share != null));

  static final fileMask =
      CollaborationCapability.fileRead.bit |
      CollaborationCapability.fileWrite.bit;

  static final transferMask = fileMask | CollaborationCapability.fileDrop.bit;

  // The transport also uses 'view' for a dedicated file or terminal session.
  // A desktop viewing decision grants only the requested system audio.
  int approvedCapabilities(String decision) {
    if (decision != 'view' && decision != 'control') return 0;
    if (requestsShell) return shell;
    if (!videoEnabled) {
      if (isFileDelivery(capabilities)) {
        return capabilities;
      }
      // A receiver must describe the boundary before the user can consent.
      return share == null ? 0 : capabilities & fileMask;
    }
    return capabilities &
        (canControl && decision == 'control'
            ? SessionPermissions.approvalLimit.capabilities & ~fileMask
            : SessionPermissions.viewing.capabilities);
  }
}

String fileAccessLabel(int capabilities, {bool? changes}) {
  if (canWriteFiles(capabilities) && changes != null) {
    if (changes) {
      return canReadFiles(capabilities) ? '可下载、新建、覆盖、改名和删除' : '可新建、覆盖、改名和删除';
    }
    return canReadFiles(capabilities) ? '下载与新建' : '仅新建';
  }
  if (canReadFiles(capabilities)) {
    return canWriteFiles(capabilities) ? '读写' : '只读';
  }
  return canWriteFiles(capabilities) ? '仅写入' : '已关闭';
}

typedef HostFileAccess = ({
  int id,
  bool? changes,
  String peer,
  String? share,
  int capabilities,
  bool starting,
  bool unattended,
});

typedef HostSourceProbe = ({List<HostSource> sources, bool recordingDenied});

final class HostSource {
  const HostSource(this.id, this.label);
  final String id, label;

  static String resolve(DesktopSettings config, List<HostSource> sources) {
    // An explicit system-picker choice is a consent boundary. Never replace
    // it with an unattended screen share, even if a display is available.
    if (config.source == 'picker') return 'picker';
    final choices = config.usesNativeUdp
        ? sources.where((source) => source.id.startsWith('screen:'))
        : sources;
    if (config.source.isEmpty) return choices.firstOrNull?.id ?? '';
    return choices.any((source) => source.id == config.source)
        ? config.source
        : '';
  }
}

typedef _IncomingSession = ({
  QuickFiles quick,
  bool? changes,
  String peer,
  String? share,
  String grant,
  int capabilities,
  bool directory,
  bool unattended,
  bool videoEnabled,
  bool starting,
});

final class HostController extends ChangeNotifier {
  HostController(
    this.native, {
    required this.defaultDirectory,
    this.onFileTransfer,
    this.onFileSessionEnded,
  }) : _platform = Platform.operatingSystem,
       _permissionChannel = Platform.isMacOS ? _macPermissions : null,
       _permissions = null,
       _openPrivacy = null,
       _freshPermissions = _probeFreshPermissions,
       _startReceiver = _startManaged,
       _interfaces = _listInterfaces,
       _sources = _listSources;

  @visibleForTesting
  HostController.withReceiver(
    this.native, {
    this.defaultDirectory = '',
    this.onFileTransfer,
    this.onFileSessionEnded,
    required this._platform,
    required this._startReceiver,
    this._permissions,
    this._permissionChannel,
    this._freshPermissions,
    this._openPrivacy,
    Future<List<String>> Function()? interfaces,
    Future<HostSourceProbe?> Function()? listSources,
  }) : _interfaces = interfaces ?? (() async => const ['127.0.0.1']),
       _sources =
           listSources ??
           (() async => (
             sources: const [HostSource('screen:1', '显示器 1')],
             recordingDenied: false,
           ));

  static const _receiverCrashLimit = 2;
  static const _receiverStableAfter = Duration(minutes: 2);
  static const _macRetryDelay = Duration(seconds: 5);

  final String _platform;
  final Future<Process> Function() _startReceiver;
  final Future<List<String>> Function() _interfaces;
  final Future<HostSourceProbe?> Function() _sources;
  final Future<MacPermissionStatus> Function(MacPermission?)? _permissions;
  final MethodChannel? _permissionChannel;
  final Future<MacPermissionStatus> Function()? _freshPermissions;
  final Future<bool> Function(MacPermission)? _openPrivacy;

  final NativeDesktop native;
  final String defaultDirectory;
  final ValueChanged<HostTransferActivity>? onFileTransfer;
  final ValueChanged<int?>? onFileSessionEnded;
  String? _publishedFilePeerCode, _requestedFilePeerCode;
  bool _publishingFilePeer = false;
  Timer? _filePeerRetry;
  List<String> interfaces = const ['127.0.0.1'];
  List<HostSource> sources = const [];
  DesktopSettings settings = const DesktopSettings();
  DesktopSettings? _deferred;
  HostRequest? request;
  String? peer, grant, issue, lanIssue, shareIssue, code, identity, endpoint;
  String? directoryDevice, directoryStatus, directoryCode, directoryIdentity;
  String? lanDiscoveryLabel;
  final _passwordModes = <bool, ConnectionPasswordMode>{};
  final _securityConfigured = <bool>{};
  int activeCapabilities = 0;

  bool unattendedSession = false;
  bool loading = true;
  bool _saving = false;
  bool get applying => _saving || _unconfirmed != null;
  bool get confirmingSettings => _unconfirmed != null;
  ({int id, bool save, String? address, String source})? _unconfirmed;
  static const _confirmingSettings = '更新接收设置超时，正在确认实际接收状态。';
  bool _reloadAfterExit = false;
  bool _settingsLoaded = false;
  bool _accessReviewPending = false;
  bool _disposed = false;
  bool _rechecking = false;
  int _nextRequest = 0;
  int _receiverCrashes = 0;
  String? _receiverExitStatus;
  bool _receiverStopped = false;
  Timer? _retryTimer, _stableTimer;
  final _requests = <int, HostRequest>{};
  final _incoming = <int, _IncomingSession>{};
  final _quickRequests = <int, QuickFiles>{};
  Iterable<({int id, String peer, QuickFiles mode, QuickFiles limit})>
  get quickSessions sync* {
    for (final entry in _incoming.entries) {
      final session = entry.value;
      if (!session.videoEnabled || session.starting) continue;
      final limit = _quickRequests[entry.key] ?? session.quick;
      if (limit != QuickFiles.off) {
        yield (
          id: entry.key,
          peer: session.peer,
          mode: session.quick,
          limit: limit,
        );
      }
    }
  }

  void setQuickFiles(int id, QuickFiles mode) {
    if (_disposed ||
        !quickSessions.any((s) => s.id == id && mode.index <= s.limit.index)) {
      return;
    }
    _current?.send({
      'command': 'set_quick_files',
      'session': id,
      'mode': mode.name,
    });
  }

  final _diagnostics = ReceiverDiagnostics();
  bool _incomingStarting = false;
  final _approvals = <int, ({bool directory, Timer timer})>{};
  int? _directoryGeneration;
  int _presenceRevision = 0;
  bool _enrolling = false, _enrollmentDialog = false;
  String? _dismissedEnrollment;
  bool? _activeDirectory;
  Timer? _networkTimer;
  _HostProcess? _starting;
  _HostProcess? _current;
  String? _resolvedAddress;
  String? _resolvedSource;
  String? _sourceError;
  bool _discoveryFailed = false;
  bool _discoveringSources = false;
  bool _recordingDenied = false;
  int _refreshRevision = 0;
  bool _sourcePending = false;
  bool _syncingSource = false;
  AppLifecycleListener? _lifecycle;
  MacPermissionStatus? _permissionStatus;
  String? _permissionIssue;
  bool _requestingPermission = false;
  bool _checkingPermissions = false;
  bool _permissionGuideVisible = false;
  bool _permissionGuideShown = false;
  final _requestedMacPermissions = <MacPermission>{};
  bool _restartReceiverForPermissions = false;
  bool _permissionRestartAttempted = false;
  bool _restartingForPermissions = false;
  Timer? _permissionPoll, _permissionGrace;
  int _permissionRevision = 0;
  bool get _recordingUnavailable =>
      _recordingDenied || _permissionStatus?.recording == false;

  String? get sourceIssue {
    final config = settingsDraft;
    if (config.usesNativeUdp && config.source == 'picker') {
      return '当前连接方式无法使用系统选屏窗口。请改选自动或具体显示器。';
    }
    if (_discoveryFailed) return _settingsError('discovery');
    if (_recordingUnavailable && config.source != 'picker') {
      return _settingsError('recording_denied');
    }
    if (_sourceError != null) return _sourceError;
    if (_discoveringSources && sources.isEmpty) return null;
    if (config.source.isNotEmpty && _sourceFor(config).isEmpty) {
      return '指定的显示器不可用。请重新连接显示器或选择其他共享来源。';
    }
    if (!loading && _sourceFor(config).isEmpty) {
      return '没有可共享的显示器。请刷新列表或选择其他显示器。';
    }
    return null;
  }

  String? get directoryOrigin => _settingsLoaded && native.supportsDirectory
      ? settings.activeDirectory(defaultDirectory)
      : null;
  bool get hasDeferredSettings => _deferred != null;
  String? get receiverExitStatus => _receiverExitStatus;
  List<ReceiverStage> get receiverStages => _diagnostics.stages;
  Listenable get receiverStageUpdates => _diagnostics;
  bool get incomingStarting => _incomingStarting;

  Iterable<HostFileAccess> get fileSessions sync* {
    for (final entry in _incoming.entries) {
      final session = entry.value;
      if (session.videoEnabled ||
          session.capabilities & HostRequest.fileMask == 0) {
        continue;
      }
      yield (
        id: entry.key,
        peer: session.peer,
        share: session.share,
        capabilities: session.capabilities,
        changes: session.changes,
        starting: session.starting,
        unattended: session.unattended,
      );
    }
  }

  void clearReceiverDiagnostics() {
    _diagnostics.clear();
    _receiverExitStatus = null;
    _notify();
  }

  DesktopSettings get settingsDraft => _deferred ?? settings;
  void syncTransportEngine(TransportEnginePreference engine) {
    final changed = settings.transportEngine != engine;
    settings = settings.withLanListener(transportEngine: engine);
    _deferred = _deferred?.withLanListener(transportEngine: engine);
    if (changed && !_disposed) {
      _sourcePending = true;
      unawaited(_syncSource());
    }
  }

  bool get canConfigurePassword => _current != null && !applying && !_disposed;
  ConnectionPasswordMode passwordMode(bool directory) =>
      _passwordModes[directory] ?? ConnectionPasswordMode.temporary;
  bool hasSecurityPassword(bool directory) =>
      _securityConfigured.contains(directory);

  bool isLocalDevice(RecentDevice device) {
    final directory = device.origin != null;
    final fingerprint = directory ? directoryIdentity : identity;
    if (fingerprint != null &&
        fingerprint.isNotEmpty &&
        device.identity == fingerprint) {
      return true;
    }
    return directory
        ? device.origin == directoryOrigin && device.address == directoryDevice
        : device.endpoint == endpoint;
  }

  static String get _executable {
    const configured = String.fromEnvironment('NEXDESK_AGENT_PATH');
    if (configured.isNotEmpty) return configured;
    final directory = File(Platform.resolvedExecutable).parent.path;
    final separator = Platform.pathSeparator;
    final suffix = Platform.isWindows ? '.exe' : '';
    final current = '$directory${separator}twinsill-agent$suffix';
    final previous = '$directory${separator}nexdesk-agent$suffix';
    return !File(current).existsSync() && File(previous).existsSync()
        ? previous
        : current;
  }

  @visibleForTesting
  static Map<String, String> managedEnvironment(Map<String, String> parent) => {
    // A managed receiver can change directories. Never pass a process-wide
    // enrollment key, including to older agents and on case-insensitive hosts.
    for (final entry in parent.entries)
      if (entry.key.toUpperCase() != 'NEXDESK_ENROLLMENT_KEY')
        entry.key: entry.value,
  };

  static Future<Process> _startManaged() => Process.start(
    _executable,
    ['host', '--managed'],
    environment: managedEnvironment(Platform.environment),
    includeParentEnvironment: false,
  );

  static Future<ProcessResult> _probeAgent(List<String> arguments) =>
      Process.run(
        _executable,
        arguments,
        environment: managedEnvironment(Platform.environment),
        includeParentEnvironment: false,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 6));

  Future<String?>? _serviceStatus;

  Future<String?> serviceStatus({bool refresh = false}) {
    if (refresh) _serviceStatus = null;
    return _serviceStatus ??= _readServiceStatus();
  }

  Future<String?> _readServiceStatus() async {
    try {
      final result = await native
          .local(const {'operation': 'service_status'})
          .timeout(const Duration(seconds: 3), onTimeout: () => null);
      return result is String ? result : null;
    } on StateError {
      // Older local libraries do not recognize the diagnostic operation.
      return null;
    } on Exception {
      return null;
    }
  }

  bool get showAccessReview =>
      _accessReviewPending && !loading && _receiving(settings);

  Future<void> _loadAccessReview() async {
    try {
      final pending = await native.local({
        'operation': 'access_review_pending',
      });
      if (_disposed || pending != true) return;
      _accessReviewPending = true;
      _notify();
    } on StateError {
      // Older cores do not expose the first-use marker.
    } on Exception {
      // Leave the persistent marker intact for the next launch.
    }
  }

  Future<bool> acknowledgeAccessReview() async {
    if (_disposed || !_accessReviewPending) return false;
    try {
      await native.local({'operation': 'acknowledge_access_review'});
      if (_disposed) return false;
      _accessReviewPending = false;
      _notify();
      return true;
    } on StateError {
      return false;
    } on Exception {
      return false;
    }
  }

  Future<void> initialize() async {
    _publishFilePeer();
    try {
      final saved = await native.local({'operation': 'desktop_preferences'});
      if (_disposed) return;
      settings = DesktopSettings.fromJson(
        (saved as Map).cast<String, Object?>(),
      );
      _settingsLoaded = true;
      // A slow screen probe must not delay the managed receiver or its ID.
      unawaited(refreshDevices());
      await _apply(settings, save: false);
    } on StateError catch (error) {
      issue = error.message.toString();
    } on TimeoutException {
      issue = _unconfirmed == null ? '准备本机连接超时。' : _confirmingSettings;
    } on Exception {
      issue = '无法加载本机设置。';
    } finally {
      loading = false;
      _notify();
      if (!_disposed) {
        if (_settingsLoaded) unawaited(_loadAccessReview());
        if (supportsMacPermissions) _observeMacPermissions();
        // Never queue a service query ahead of starting the receiver.
        if (defaultTargetPlatform == TargetPlatform.windows) {
          unawaited(serviceStatus());
        }
        _syncStartupAddress();
        unawaited(_syncSource());
        _networkTimer = Timer.periodic(
          const Duration(seconds: 15),
          (_) => unawaited(_refreshNetwork()),
        );
      }
    }
  }

  Future<void> refreshDevices() async {
    final revision = ++_refreshRevision;
    final startup = loading;
    Future<void>? sourceUpdate;
    bool current() => !_disposed && revision == _refreshRevision;

    Future<void> refreshInterfaces() async {
      final List<String> addresses;
      try {
        addresses = await _interfaces();
      } on Exception {
        // Keep the last known interfaces until the next network check.
        return;
      }
      if (!current()) return;
      interfaces = addresses;
      _notify();
      if (startup && !loading) {
        // A network update would be skipped while refresh_source is in flight.
        // Wait only for an already submitted update, never for enumeration.
        if (sourceUpdate != null) await sourceUpdate;
        if (current()) _syncStartupAddress();
      }
    }

    Future<void> refreshSources() async {
      _discoveringSources = true;
      HostSourceProbe? displays;
      try {
        displays = await _sources();
      } on Exception {
        // A failed probe is not evidence that the selected screen disappeared.
        displays = null;
      }
      if (!current()) return;
      _discoveringSources = false;
      _recordSources(displays);
      _notify();
      sourceUpdate = _syncSource();
      await sourceUpdate;
    }

    await Future.wait([refreshInterfaces(), refreshSources()]);
  }

  void _syncStartupAddress() {
    // Discovery can finish on either side of the first apply_settings reply.
    if (_current != null &&
        issue == null &&
        _addressFor(settings) != _resolvedAddress) {
      unawaited(_refreshNetwork(knownAddresses: interfaces));
    }
  }

  void _recordSources(HostSourceProbe? displays) {
    final retrying = _discoveryFailed;
    _discoveryFailed = displays == null;
    if (displays == null) {
      // A discovery failure doesn't establish that a screen disappeared.
      // The Agent still validates the original source before capture.
      return;
    }
    sources = displays.sources;
    _recordingDenied = displays.recordingDenied;
    if (retrying) _resolvedSource = null;
    _sourcePending = true;
  }

  // The Agent validates the actual screen again, independently of the
  // discovery subprocess. Only update the capture target, never reapply LAN
  // listeners, file roots or deferred permission changes during a refresh.
  Future<void> _syncSource() async {
    final receiver = _current;
    if (!_sourcePending ||
        receiver == null ||
        _disposed ||
        loading ||
        applying ||
        _rechecking ||
        _syncingSource) {
      return;
    }
    _sourcePending = false;
    final source = _sourceFor(settings);
    if (source == _resolvedSource && _sourceError == null) return;
    _syncingSource = true;
    try {
      final id = ++_nextRequest;
      final response = await receiver.exchange(id, {
        'command': 'refresh_source',
        'request': id,
        'source': source,
      });
      if (_disposed || !identical(receiver, _current)) return;
      if (response['error'] == 'busy') {
        _sourcePending = true;
        _sourceError = '正在共享屏幕。会话结束后将更新显示器。';
      } else {
        _recordSourceResult(source, response['error']);
      }
    } on StateError {
      _sourceError = '显示器更新失败，请刷新显示器列表。';
    } on TimeoutException {
      _sourceError = '更新显示器超时，请刷新显示器列表。';
    } finally {
      _syncingSource = false;
      _notify();
      if (_sourcePending && _sourceFor(settings) != source) {
        unawaited(_syncSource());
      }
      if (_deferred != null || _restartReceiverForPermissions) {
        _applyDeferredWhenIdle();
      }
    }
  }

  void _recordSourceResult(String source, Object? error) {
    if (error == 'discovery') _discoveryFailed = true;
    if (error == 'recording_denied') _recordingDenied = true;
    _sourceError = _receiverIssue(error);
    _resolvedSource = _sourceError == null ? source : null;
  }

  bool _receiving(DesktopSettings config) =>
      config.lanAllowed ||
      (!config.idReceiveDisabled &&
          native.supportsDirectory &&
          config.activeDirectory(defaultDirectory) != null);

  bool get _restartBlocked =>
      _receiverStopped ||
      _retryTimer != null ||
      _receiverCrashes >= _receiverCrashLimit;

  Future<void> _refreshNetwork({List<String>? knownAddresses}) async {
    if (_disposed) return;
    if (_unconfirmed != null) {
      _requestSettingsStatus();
      return;
    }
    if (loading ||
        _syncingSource ||
        applying ||
        _rechecking ||
        !_settingsLoaded ||
        (_current == null && _restartBlocked) ||
        (!_reloadAfterExit && !_receiving(settings))) {
      return;
    }
    _rechecking = true;
    final receiver = _current;
    try {
      if (_reloadAfterExit) {
        // A crashed Agent may have persisted a change without replying.
        // Never restart a listener from a potentially obsolete setting.
        final saved = await native.local({'operation': 'desktop_preferences'});
        if (_disposed || !identical(receiver, _current)) return;
        settings = DesktopSettings.fromJson(
          (saved as Map).cast<String, Object?>(),
        );
        _reloadAfterExit = false;
        if (!_receiving(settings)) return;
      }
      final addresses = knownAddresses ?? await _interfaces();
      if (applying || _disposed || !identical(receiver, _current)) return;
      interfaces = addresses;
      if (knownAddresses == null &&
          !_discoveringSources &&
          (_discoveryFailed || _current == null && sources.isEmpty)) {
        final revision = _refreshRevision;
        final displays = await _sources();
        if (_disposed || !identical(receiver, _current)) return;
        if (revision == _refreshRevision) _recordSources(displays);
      }
      final address = _addressFor(settings);
      if (_current != null &&
          address == _resolvedAddress &&
          (endpoint != null || address == null)) {
        return;
      }
      await _apply(settings, save: false);
    } on StateError catch (error) {
      issue = error.message.toString();
    } on TimeoutException {
      lanIssue = '正在等待本机监听更新。';
    } finally {
      _rechecking = false;
      _notify();
      _applyDeferredWhenIdle();
    }
  }

  static bool isLanInterfaceAddress(InternetAddress ip) {
    final octets = ip.rawAddress;
    if (ip.type == InternetAddressType.IPv6) return (octets[0] & 0xfe) == 0xfc;
    return octets[0] == 10 ||
        (octets[0] == 100 && (octets[1] & 0xc0) == 64) ||
        (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) ||
        (octets[0] == 192 && octets[1] == 168);
  }

  static Future<List<String>> _listInterfaces() async {
    try {
      final adapters = await NetworkInterface.list(
        includeLoopback: true,
        includeLinkLocal: false,
      );
      final preferred = <String>{};
      final alternatives = <String>{};
      final virtual = RegExp(
        r'vethernet|virtual|vmware|vbox|docker|wsl|tunnel|tailscale|zerotier',
        caseSensitive: false,
      );
      for (final adapter in adapters) {
        for (final ip in adapter.addresses) {
          if (isLanInterfaceAddress(ip)) {
            // Keep existing physical interfaces first when an overlay appears.
            final primary =
                ip.type == InternetAddressType.IPv4 &&
                ip.rawAddress.first != 100 &&
                !virtual.hasMatch(adapter.name);
            (primary ? preferred : alternatives).add(ip.address);
          }
        }
      }
      return {
        ...preferred,
        ...alternatives,
        '127.0.0.1',
        '::1',
      }.toList(growable: false);
    } on SocketException {
      return const ['127.0.0.1'];
    }
  }

  static Future<HostSourceProbe?> _listSources() async {
    final sources = <HostSource>[];
    final bool denied;
    try {
      final result = await _probeAgent(['sources', 'screen']);
      if (result.exitCode != 0) return null;
      denied = const LineSplitter()
          .convert(result.stderr as String)
          .contains('screen_recording_denied');
      final options = jsonDecode(result.stdout as String);
      if (options is! List) return null;
      for (final (index, source) in options.indexed) {
        if (source is! Map) return null;
        final title = source['title'];
        final id = source['id'];
        if (title is! String || id is! int) return null;
        sources.add(
          HostSource('screen:$id', title.isEmpty ? '显示器 ${index + 1}' : title),
        );
      }
    } on ProcessException {
      return null;
    } on TimeoutException {
      return null;
    } on FormatException {
      return null;
    }
    if (Platform.isMacOS ||
        Platform.isLinux &&
            Platform.environment.containsKey('WAYLAND_DISPLAY')) {
      sources.add(const HostSource('picker', '使用系统选屏窗口'));
    }
    return (sources: sources, recordingDenied: denied);
  }

  String? _addressFor(DesktopSettings config) {
    if (!config.lanAllowed) return null;
    if (config.address.isEmpty) return interfaces.firstOrNull;
    return interfaces.contains(config.address) ? config.address : null;
  }

  String _sourceFor(DesktopSettings config) =>
      _recordingUnavailable && config.source != 'picker'
      ? ''
      : HostSource.resolve(config, sources);

  Future<String?> checkDirectory(String origin) async {
    try {
      final result = await native.local({
        'operation': 'directory_health',
        'origin': origin,
      });
      return switch (result) {
        'ready' => null,
        'not_ready' => '目录服务暂未就绪，请稍后重试或联系管理员检查注册表。',
        'timeout' => '目录响应超时。请检查域名、端口和网络。',
        'tls' => 'HTTPS 握手失败。请核对域名和证书信任。',
        'proxy' => '无法读取代理配置或系统凭据。',
        'incompatible' => '目录协议或就绪检查不兼容，请核对地址并升级目录服务。',
        'invalid_response' => '该地址没有返回 邻窗 Twinsill 目录健康状态。',
        _ => '无法访问目录服务。请检查域名、端口和网络。',
      };
    } on StateError {
      return '无法检查此目录，请核对 HTTPS 地址。';
    }
  }

  bool affectsCurrentSession(
    DesktopSettings config, {
    bool ignoreFileAccess = false,
  }) {
    final modes = {
      for (final session in _incoming.values) session.directory,
      for (final approval in _approvals.values) approval.directory,
      for (final pending in _requests.values) pending.directory,
      if (request case final pending?) pending.directory,
    };
    if (modes.isEmpty) return false;
    final approvalChanges = config.approvalPolicy != settings.approvalPolicy;
    final previous = settings.permissions.incoming;
    final fileMask = ignoreFileAccess ? HostRequest.transferMask : 0;
    final requiredPermissions = SessionPermissions(
      control: previous.control,
      capabilities: previous.capabilities & ~fileMask,
    );
    if (_sourceFor(config) != _sourceFor(settings) ||
        !ignoreFileAccess &&
            (config.fileAccessScope != settings.fileAccessScope ||
                config.shareRoot != settings.shareRoot ||
                config.downloadRoot != settings.downloadRoot ||
                config.permissions.allowFileChanges !=
                    settings.permissions.allowFileChanges) ||
        !config.permissions.incoming.permits(requiredPermissions) ||
        approvalChanges &&
            (unattendedSession ||
                _incoming.values.any((item) => item.unattended) ||
                config.approvalPolicy == ApprovalPolicy.trustedOnly)) {
      return true;
    }
    return modes.contains(true) &&
            (config.activeDirectory(defaultDirectory) != directoryOrigin ||
                config.idReceiveDisabled != settings.idReceiveDisabled ||
                config.allowShell != settings.allowShell) ||
        modes.contains(false) &&
            (_addressFor(config) != _addressFor(settings) ||
                config.lanAllowed && config.port != settings.port);
  }

  Future<String?> saveSettings(
    DesktopSettings config, {
    bool afterSession = false,
  }) async {
    if (loading || applying || _rechecking || _syncingSource || _disposed) {
      return '正在处理其他设置，请稍后再试。';
    }
    _saving = true;
    _notify();
    try {
      final origin = config.activeDirectory(defaultDirectory);
      if (origin != null && origin != directoryOrigin) {
        final error = await checkDirectory(origin);
        if (error != null) return error;
      }
      if (_disposed) return '应用已关闭。';
      if (afterSession && affectsCurrentSession(config)) {
        _deferred = config;
        return null;
      }
      final enabling =
          !afterSession &&
          ((!settings.lanAllowed && config.lanAllowed) ||
              (settings.idReceiveDisabled && !config.idReceiveDisabled));
      await _apply(config, save: true, enabling: enabling);
      _deferred = null;
      return null;
    } on StateError catch (error) {
      return error.message.toString();
    } on TimeoutException {
      return _unconfirmed == null ? '更新接收设置超时，请重试。' : _confirmingSettings;
    } finally {
      _saving = false;
      _notify();
      unawaited(_syncSource());
      _resumePermissionRestart();
    }
  }

  void cancelDeferredSettings() {
    _deferred = null;
    _notify();
  }

  Future<void> _apply(
    DesktopSettings config, {
    required bool save,
    bool enabling = false,
  }) async {
    if (_platform == 'macos' && _current == null && save) {
      // Saving a deferred change after a crash must not revive the receiver.
      // The Assist page can re-enable ID or LAN independently.
      if (!_receiving(config) || (!enabling && _restartBlocked)) {
        await _saveWithoutReceiver(config);
        if (!_disposed && !_receiving(settings)) {
          _retryTimer?.cancel();
          _retryTimer = null;
          issue = null;
        }
        return;
      }
      if (enabling) {
        _retryTimer?.cancel();
        _retryTimer = null;
        _receiverCrashes = 0;
        _receiverStopped = false;
      }
    }
    final reuseSource = _current != null && config.source == settings.source;
    final _HostProcess receiver;
    try {
      if (save && _current == null && _platform != 'macos') {
        _receiverCrashes = 0;
      }
      receiver = await _launch();
    } on StateError catch (error) {
      if (!save || _disposed || _current != null) rethrow;
      await _saveWithoutReceiver(config);
      issue = error.message.toString();
      return;
    }
    if (_disposed || !identical(receiver, _current)) return;
    // Use fast discovery results that arrived while the receiver launched.
    final source = _sourcePending && reuseSource
        ? _resolvedSource ?? _sourceFor(config)
        : _sourceFor(config);
    final address = _addressFor(config);
    final id = ++_nextRequest;
    final Map<String, Object?> response;
    try {
      response = await receiver.apply(id, {
        'settings': config.toJson(),
        'default_directory': native.supportsDirectory
            ? normalizeDirectoryOrigin(defaultDirectory) ?? ''
            : '',
        'lan_address': address,
        'source': source,
        'save': save,
      });
    } on TimeoutException {
      if (!_disposed && identical(receiver, _current)) {
        _unconfirmed = (id: id, save: save, address: address, source: source);
        issue = _confirmingSettings;
        _requestSettingsStatus();
      }
      rethrow;
    } on StateError {
      if (save && receiver.closed) _reloadAfterExit = true;
      rethrow;
    }
    if (_disposed || !identical(receiver, _current)) return;
    _acceptSettings(receiver, response, address, source, save);
  }

  // The Agent serializes commands. Ask for the outcome of this exact write
  // rather than retrying it or reapplying the last known listener state.
  void _requestSettingsStatus() {
    if (_unconfirmed case final pending?) {
      try {
        _current?.send({'command': 'settings_status', 'request': pending.id});
      } on StateError {
        // The exit callback clears the pending result and reports the fault.
      } on IOException {
        // The receiver closed the pipe before reporting its exit.
      }
    }
  }

  void _acceptSettings(
    _HostProcess receiver,
    Map<String, Object?> response,
    String? address,
    String source,
    bool save,
  ) {
    if (response['error'] case final String error) {
      throw StateError(_settingsError(error));
    }
    // A managed process can report ready and then crash on the first call.
    // Require a stable, configured lifetime before forgetting a previous crash.
    if (_platform == 'macos' && _receiverCrashes > 0) {
      _stableTimer ??= Timer(_receiverStableAfter, () {
        _stableTimer = null;
        if (identical(receiver, _current) && !receiver.closed) {
          _receiverCrashes = 0;
        }
      });
    }
    final wasReceiving = _receiving(settings);
    final inputEnabled = settings.permissions.incoming.control;
    if (save) {
      final value = response['settings'] as Map;
      settings = DesktopSettings.fromJson(value.cast<String, Object?>());
      _settingsLoaded = true;
      _reloadAfterExit = false;
      _deferred = null;
    }
    _resolvedAddress = address;
    _recordSourceResult(source, response['source_issue']);
    final generation = response['generation'] as int?;
    if (_directoryGeneration != generation) {
      directoryDevice = null;
      directoryStatus = generation == null ? null : 'connecting';
      _directoryGeneration = generation;
      if (receiver.presence case final status?) _setPresence(status);
    }
    endpoint = response['endpoint'] as String?;
    lanIssue = _receiverIssue(response['lan_issue']);
    shareIssue = _receiverIssue(response['share_issue']);
    issue = null;
    if (supportsMacPermissions) {
      if (!_receiving(settings)) {
        _resetPermissionCheck();
      } else if (!wasReceiving ||
          inputEnabled != settings.permissions.incoming.control ||
          !receiver.checkedPermissions) {
        receiver.checkedPermissions = true;
        if (!_restartingForPermissions) unawaited(checkSystemPermissions());
      }
    }
  }

  Future<void> _saveWithoutReceiver(DesktopSettings config) async {
    final saved = await native.local({
      'operation': 'save_desktop_preferences',
      'settings': config.toJson(),
    });
    if (_disposed) return;
    settings = DesktopSettings.fromJson((saved as Map).cast<String, Object?>());
    _settingsLoaded = true;
    _reloadAfterExit = false;
  }

  Future<_HostProcess> _launch() async {
    if (_current case final receiver?) return receiver;
    final Process process;
    try {
      process = await _startReceiver();
    } on ProcessException {
      throw StateError(_launchFailure('无法启动本机接收。请检查 邻窗 Twinsill 安装。'));
    }
    final receiver = _HostProcess(
      process,
      _event,
      _exited,
      windows: _platform == 'windows',
    );
    _starting = receiver;
    if (_disposed) unawaited(receiver.stop());
    try {
      final ready = await receiver.ready.future.timeout(
        const Duration(seconds: 9),
      );
      if (receiver.closed) await receiver.exited.future;
      if (_disposed || receiver.closed || ready['managed'] != true) {
        throw StateError('本机接收程序不可用。请检查 邻窗 Twinsill 安装。');
      }
      _current = receiver;
      code = ready['code'] as String?;
      identity = ready['identity'] as String?;
      lanDiscoveryLabel = twinsillLanLabel(ready['lan_discovery_label']);
      directoryCode = ready['directory_code'] as String?;
      directoryIdentity = ready['directory_identity'] as String?;
      _updatePasswordPolicy(
        false,
        ready['password_mode'],
        ready['security_configured'],
      );
      _updatePasswordPolicy(
        true,
        ready['directory_password_mode'],
        ready['directory_security_configured'],
      );
      return receiver;
    } on TimeoutException {
      unawaited(receiver.stop());
      throw StateError(_launchFailure('本机接收程序启动超时。'));
    } on StateError catch (error) {
      unawaited(receiver.stop());
      if (!_disposed &&
          receiver.closed &&
          (_platform == 'macos' || receiver.windowsFault != null)) {
        throw StateError(_receiverFailure(receiver));
      }
      throw StateError(_launchFailure(error.message.toString()));
    } finally {
      _starting = null;
    }
  }

  void decide(
    HostRequest pending,
    String decision, {
    int capabilities = 0,
    String? saveTo,
    bool rememberController = false,
    QuickFiles quickFiles = QuickFiles.off,
  }) {
    // Request IDs are local to the receiver process and restart from one.
    // A closing dialog from an older receiver must never authorize a new peer.
    if (_disposed || !identical(request, pending)) return;
    if (decision != 'view' &&
        (decision != 'control' || !pending.isDesktop || !pending.canControl)) {
      decision = 'deny';
    }
    capabilities &= pending.approvedCapabilities(decision);
    if (pending.isFileManagement) {
      capabilities &= settings.permissions.incoming.capabilities;
      if (capabilities == 0) decision = 'deny';
    }
    final id = pending.id;
    if (decision != 'deny') {
      _approvals[id]?.timer.cancel();
      _approvals[id] = (
        directory: pending.directory,
        timer: Timer(const Duration(seconds: 12), () => _approvalFinished(id)),
      );
    }
    _current?.send({
      'command': 'decide',
      'request': id,
      'decision': decision,
      if (decision == 'control' &&
          pending.canControl &&
          pending.isDesktop &&
          quickFiles != QuickFiles.off &&
          quickFiles.index <= pending.quickLimit.index &&
          settings.permissions.incoming.capabilities &
                  CollaborationCapability.fileDrop.bit !=
              0)
        'quick_files': quickFiles.name,
      if (pending.delivery.isNotEmpty && decision != 'deny' && saveTo != null)
        'save_to': saveTo,
      if (capabilities != 0) 'capabilities': capabilities,
      if (decision != 'deny' &&
          pending.isFileManagement &&
          pending.askFileAccess)
        'confirm_file_access': true,
      if (decision != 'deny' && rememberController && pending.canRemember)
        'remember_controller': true,
    });
  }

  void revoke() => _current?.send({'command': 'revoke'});

  void stopFileAccess(int sessionId) {
    if (!_disposed && fileSessions.any((item) => item.id == sessionId)) {
      _current?.send({'command': 'stop_file_access', 'session': sessionId});
    }
  }

  void abortFileTransfer(int sessionId) {
    if (_incoming.containsKey(sessionId)) {
      _current?.send({'command': 'abort_file_transfer', 'session': sessionId});
    }
  }

  void reloadDirectoryProxy() =>
      _current?.send({'command': 'reload_directory_proxy'});

  bool get incomingById => _activeDirectory == true;

  Future<List<Map<String, Object?>>> trustedDevices() async {
    final devices =
        (await native.local({'operation': 'trusted_devices'})) as List;
    return devices
        .map((item) => (item as Map).cast<String, Object?>())
        .toList();
  }

  Future<bool> revokeTrustedDevice(String scope, String identity) async {
    if (_disposed) return false;
    try {
      if (_current case final receiver?) {
        final id = ++_nextRequest;
        final result = await receiver.exchange(id, {
          'command': 'revoke_controller',
          'request': id,
          'scope': scope,
          'identity': identity,
        });
        return result['ok'] == true;
      }
      await native.local({
        'operation': 'revoke_trusted_device',
        'scope': scope,
        'identity': identity,
      });
      return true;
    } on StateError {
      return false;
    } on TimeoutException {
      return false;
    }
  }

  Future<String?> changePassword({
    required bool directory,
    String? password,
  }) async {
    final receiver = _current;
    if (_disposed || receiver == null) return '本机接收程序不可用。';
    final id = ++_nextRequest;
    try {
      final result = await receiver.exchange(id, {
        'command': 'rotate',
        'request': id,
        'directory': directory,
        'password': ?password,
      });
      if (result['ok'] == true) return null;
      return result['error'] == 'invalid_code'
          ? '请输入六位英文字母或数字。'
          : '系统凭据库无法更新密码。';
    } on StateError catch (error) {
      return error.message.toString();
    } on TimeoutException {
      return '更新密码超时，请核对当前显示的密码。';
    }
  }

  Future<String?> configurePassword(
    bool directory,
    ConnectionPasswordMode mode, {
    String? password,
  }) async {
    final receiver = _current;
    if (_disposed || receiver == null) return '本机接收程序不可用。';
    final id = ++_nextRequest;
    try {
      final result = await receiver.exchange(id, {
        'command': 'password_policy',
        'request': id,
        'directory': directory,
        'mode': mode.key,
        'password': ?password,
      });
      if (result['ok'] == true) return null;
      return result['error'] == 'invalid_security_password'
          ? '请输入 6 至 24 位不含空格的英文字母、数字或符号。'
          : '系统凭据库无法更新密码模式。';
    } on StateError catch (error) {
      return error.message.toString();
    } on TimeoutException {
      return '保存密码模式超时。';
    }
  }

  void _updatePasswordPolicy(bool directory, Object? mode, Object? configured) {
    _passwordModes[directory] = ConnectionPasswordMode.fromKey(mode);
    if (configured == true) {
      _securityConfigured.add(directory);
    } else {
      _securityConfigured.remove(directory);
    }
  }

  void _approvalFinished(int id) {
    _approvals.remove(id)?.timer.cancel();
    _applyDeferredWhenIdle();
  }

  void _clearApprovals() {
    for (final approval in _approvals.values) {
      approval.timer.cancel();
    }
    _approvals.clear();
  }

  void _updateIncoming() {
    final active =
        _incoming.values.where((item) => item.videoEnabled).firstOrNull ??
        _incoming.values.lastOrNull;
    _activeDirectory = active?.directory;
    _incomingStarting = active?.starting ?? false;
    peer = active?.peer;
    grant = active?.grant;
    activeCapabilities = active?.capabilities ?? 0;
    unattendedSession = active?.unattended ?? false;
  }

  void _applyDeferredWhenIdle() {
    if (_syncingSource) return;
    final deferred = _deferred;
    if (deferred == null) {
      _resumePermissionRestart();
      unawaited(_syncSource());
      return;
    }
    if (applying ||
        _rechecking ||
        _disposed ||
        affectsCurrentSession(deferred)) {
      return;
    }
    _deferred = null;
    unawaited(
      saveSettings(deferred, afterSession: true).then((error) {
        if (error != null && !_disposed) {
          issue = error;
          _notify();
        }
      }),
    );
  }

  String _controlNotice(Object? reason, bool displays) {
    if (reason == 'input_view_only') {
      return '本机仅授权此设备观看画面。';
    }
    if (reason == 'input_disabled' || !settings.permissions.incoming.control) {
      return '本机已关闭「允许远程键鼠控制」。可在「设置 → 安全与授权」中开启。';
    }
    // Older receivers report only the shared source and can_input.
    if (reason == 'input_requires_screen' || (reason == null && !displays)) {
      return '当前共享来源仅支持观看。可在「设置 → 连接设置 → 高级设置」选择具体显示器后重新连接。';
    }
    return _platform == 'macos'
        ? '键鼠输入暂不可用。请在 macOS「隐私与安全性 → 辅助功能」中检查 邻窗 Twinsill 的权限。'
        : '系统的键鼠输入暂不可用。';
  }

  void _event(_HostProcess process, Map<String, Object?> event) {
    if (_disposed || !identical(process, _current)) return;
    switch (event['event']) {
      case 'permission_status':
        // Completed through receiver.exchange; don't notify with stale state.
        return;
      case 'settings_result':
        final pending = _unconfirmed;
        if (pending == null || pending.id != event['request']) return;
        _unconfirmed = null;
        try {
          _acceptSettings(
            process,
            event,
            pending.address,
            pending.source,
            pending.save,
          );
        } on StateError catch (error) {
          issue = error.message;
        }
        _applyDeferredWhenIdle();
      case 'request':
        final videoEnabled = event['video_enabled'] != false;
        final requestedControl = videoEnabled && event['request_input'] == true;
        final reason = event['input_notice'];
        final canControl =
            requestedControl &&
            reason == null &&
            event['can_input'] == true &&
            settings.permissions.incoming.control;
        final displays = event['displays'] == true;
        final id = event['request'] as int;
        final bits = event['capabilities'] as int? ?? 0;
        final fileRequest =
            !videoEnabled &&
            !isFileDelivery(bits) &&
            bits & HostRequest.shell == 0;
        _requests[id] = HostRequest(
          id,
          event['peer'] as String,
          canControl,
          displays,
          fileRequest
              ? bits &
                    settings.permissions.incoming.capabilities &
                    HostRequest.fileMask
              : bits,
          event['mode'] == 'id',
          event['controller'] as String?,
          quickLimit: canControl
              ? QuickFiles.parse(event['quick_limit'])
              : QuickFiles.off,
          delivery: [
            for (final item in (event['delivery'] as List? ?? const []))
              if (item case [final String name, final int? size]) (name, size),
          ],
          inbox: event['inbox'] as String? ?? '',
          share: event['share'] as String?,
          askFileAccess: event['ask_file_access'] == true,
          canRememberFiles: event['can_remember_files'] == true,
          videoEnabled: videoEnabled,
          controlNotice: requestedControl && !canControl
              ? _controlNotice(reason, displays)
              : null,
        );
        request = _requests.values.firstOrNull;
      case 'request_closed':
        _requests.remove(event['request']);
        request = _requests.values.firstOrNull;
        _applyDeferredWhenIdle();
      case 'session_stage':
        _diagnostics.add(event);
        // Only the feedback timeline listens to these fine-grained updates.
        return;
      case 'quick_request':
        final id = event['request'];
        if (id is int && _incoming[id]?.videoEnabled == true) {
          _quickRequests[id] = QuickFiles.parse(event['quick_limit']);
        }
      case 'starting':
      case 'active':
        final id = event['request'] as int;
        _quickRequests.remove(id);
        _incoming[id] = (
          quick: QuickFiles.parse(event['quick_files']),
          changes: event['allow_file_changes'] as bool?,
          peer: event['peer'] as String,
          share: event['share'] as String? ?? _incoming[id]?.share,
          grant: event['grant'] as String,
          capabilities: event['capabilities'] as int? ?? 0,
          directory: event['mode'] == 'id',
          unattended: event['unattended'] == true,
          videoEnabled: event['video_enabled'] != false,
          starting: event['event'] == 'starting',
        );
        _updateIncoming();
        _approvalFinished(id);
      case 'ended':
        _quickRequests.remove(event['request']);
        if (event['request'] case final int id) _diagnostics.finish(id);
        if (_incoming.remove(event['request']) != null) {
          onFileSessionEnded?.call(event['request'] as int);
          _updateIncoming();
          _applyDeferredWhenIdle();
        }
      case 'file_transfer_activity':
        final activity = HostTransferActivity.tryParse(event);
        if (activity != null && _incoming.containsKey(activity.session)) {
          onFileTransfer?.call(activity);
        }
        return;
      case 'code':
        if (event['directory'] == true) {
          directoryCode = event['code'] as String?;
        } else {
          code = event['code'] as String?;
        }
      case 'directory':
        _setPresence(event);
      case 'password_policy':
        _updatePasswordPolicy(
          event['directory'] == true,
          event['mode'],
          event['configured'],
        );
      case 'lan_issue':
        if (endpoint == event['endpoint']) {
          endpoint = null;
          lanIssue = _receiverIssue(event['error']);
        }
      case 'issue':
        issue = event['code'] == 'trust_store'
            ? '本次会话已授权，设备授权记录无法保存。'
            : '系统凭据库无法更新密码。';
    }
    _notify();
  }

  void _exited(_HostProcess process) {
    if (_disposed || !identical(process, _current)) return;
    _diagnostics.exited(abnormal: process.exitCode != 0);
    _stableTimer?.cancel();
    _stableTimer = null;
    _current = null;
    _resetPermissionCheck();
    if (_unconfirmed?.save == true) _reloadAfterExit = true;
    _unconfirmed = null;
    _requests.clear();
    request = null;
    code = identity = endpoint = null;
    lanIssue = shareIssue = null;
    _resolvedSource = _sourceError = null;
    lanDiscoveryLabel = null;
    directoryCode = directoryIdentity = directoryDevice = directoryStatus =
        null;
    _directoryGeneration = null;
    _incoming.clear();
    _quickRequests.clear();
    onFileSessionEnded?.call(null);
    _updateIncoming();
    issue = _receiverFailure(process);
    _clearApprovals();
    _applyDeferredWhenIdle();
    _notify();
  }

  String _launchFailure(String message) {
    if (_disposed || _platform != 'macos') return message;
    _receiverCrashes++;
    if (_receiverCrashes >= _receiverCrashLimit) {
      return '自动重试已暂停。请关闭再开启「允许连接本机」。$message';
    }
    _retryTimer = Timer(_macRetryDelay, () {
      _retryTimer = null;
      unawaited(_refreshNetwork());
    });
    return '$message${_macRetryDelay.inSeconds} 秒后自动重试。';
  }

  String _receiverFailure(_HostProcess process) {
    if (_platform == 'macos') {
      final code = process.exitCode;
      _receiverExitStatus = switch (code) {
        final int n when n < 0 && n >= -31 => 'signal ${-n}',
        final int n when n > 0 && n <= 255 => 'exit $n',
        _ => null,
      };
      if (code == 0) {
        _receiverStopped = true;
        return process.failure = '本机接收程序已退出。请关闭再开启「允许连接本机」。';
      }
      final message = switch (code) {
        -6 => '本机接收程序异常退出（SIGABRT）。',
        -11 => '本机接收程序异常退出（SIGSEGV）。',
        final int n when n < 0 => '本机接收程序异常退出（信号 ${-n}）。',
        _ => process.failure ?? '本机接收程序异常退出。',
      };
      final failure = _launchFailure(message);
      process.failure = failure;
      return failure;
    }
    final fault = process.windowsFault;
    if (fault == null) {
      return process.failure ?? '本机接收程序已退出。保存设置可重新应用配置。';
    }
    final status = '0x${fault.toRadixString(16).padLeft(8, '0').toUpperCase()}';
    _receiverExitStatus = status;
    if (process.uptime.elapsed >= _receiverStableAfter) _receiverCrashes = 0;
    _receiverCrashes++;
    final recovery = _receiverCrashes >= _receiverCrashLimit
        ? '自动重试已暂停，保存连接设置可再次启动。'
        : '稍后将自动重试。';
    final failure = '本机接收程序异常退出（Windows $status）。$recovery';
    process.failure = failure;
    return failure;
  }

  void _notify() {
    if (!_disposed) {
      _publishFilePeer();
      notifyListeners();
    }
  }

  static String _settingsError(String error) => switch (error) {
    'port_in_use' => '该 IP 和端口已被占用，请选择其他端口。',
    'address' || 'listen' => '无法监听所选地址，请检查网卡和端口。',
    'source' => '无法使用所选显示器，请刷新并选择可共享的来源。',
    'discovery' => '无法获取显示器列表，请稍后刷新。',
    'recording_denied' => '系统未授权屏幕录制。请在「隐私与安全性」中开启，显示器列表将自动更新。',
    'share_root' => '无法打开被控端共享目录，请检查路径和权限。',
    'file_access_scope' => '无法打开本机磁盘，请检查系统文件访问权限。',
    'download_root' => '无法打开本机接收文件的目录。',
    'directory' => '请输入有效的目录 HTTPS 地址。',
    'storage' => '本机设置无法保存。',
    _ => '无法应用设置，请检查输入。',
  };

  static String? _receiverIssue(Object? code) =>
      code is String ? _settingsError(code) : null;

  @override
  void dispose() {
    _disposed = true;
    _diagnostics.dispose();
    _resetPermissionCheck();
    _permissionChannel?.setMethodCallHandler(null);
    _lifecycle?.dispose();
    _networkTimer?.cancel();
    _filePeerRetry?.cancel();
    _retryTimer?.cancel();
    _stableTimer?.cancel();
    _clearApprovals();
    if (_starting case final receiver?) unawaited(receiver.stop());
    if (_current case final receiver?) unawaited(receiver.stop());
    super.dispose();
  }
}

final class _HostProcess {
  _HostProcess(
    this.process,
    void Function(_HostProcess, Map<String, Object?>) onEvent,
    void Function(_HostProcess) onExit, {
    required bool windows,
  }) {
    // Retain only diagnostic metadata. Agent stderr can contain local paths.
    var reportedError = false;
    final stderrDone = process.stderr
        .forEach((bytes) {
          if (bytes.isNotEmpty) reportedError = true;
        })
        .catchError((Object _) {});
    Future<void> completeExit({bool streamFailed = false}) async {
      if (closed) return;
      closed = true;
      uptime.stop();
      if (streamFailed) {
        failure ??= '读取本机接收程序的状态失败。';
        process.kill();
      }
      final code = await process.exitCode
          .then<int?>((value) => value, onError: (Object _) => null)
          .timeout(const Duration(milliseconds: 300), onTimeout: () => null);
      if (!_stopping && !streamFailed) exitCode = code;
      if (windows && !_stopping && !streamFailed && code != null) {
        final status = code.toUnsigned(32);
        if ((status >= 0xc0000000 &&
                status <= 0xc000ffff &&
                status != 0xc000013a) ||
            status == 0xe06d7363) {
          windowsFault = status;
        }
      }
      await stderrDone.timeout(
        const Duration(milliseconds: 300),
        onTimeout: () {},
      );
      if (failure == null && !_stopping) {
        if (code != null && code != 0) {
          failure = reportedError
              ? '本机接收程序报告错误并退出（退出码 $code）。'
              : '本机接收程序异常退出（退出码 $code）。';
        } else if (reportedError) {
          failure = '本机接收程序报告错误后关闭。';
        }
      }
      onExit(this);
      exited.complete();
      final error = StateError(failure ?? '本机接收程序已退出。');
      if (!ready.isCompleted) ready.completeError(error);
      for (final request in _settings.values) {
        request.completeError(error);
      }
      _settings.clear();
    }

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (closed || !line.startsWith('{')) return;
            try {
              final event = (jsonDecode(line) as Map).cast<String, Object?>();
              switch (event['event']) {
                case 'ready':
                  supportsPermissionStatus =
                      event['supports_permission_status'] == true;
                  if (!ready.isCompleted) ready.complete(event);
                case 'directory':
                  final generation = event['generation'] as int? ?? 0;
                  final cached = presence?['generation'] as int? ?? 0;
                  if (generation >= cached) presence = event;
                case 'permission_status':
                case 'settings_result':
                  final result = _settings.remove(event['request']);
                  result?.complete(event);
                case 'receiver_error':
                  failure = switch (event['code']) {
                    'credential_store' => '本机接收程序无法访问系统凭据库。请解锁后重试。',
                    'credential_lock' => '本机凭据正在被其他 邻窗 Twinsill 进程使用。请稍后重试。',
                    'credential_data' => '本机设备凭据无法读取。请检查系统凭据库。',
                    'storage' => '本机数据目录或数据库无法访问。请检查磁盘空间和权限。',
                    _ => '本机接收程序初始化失败。请检查 邻窗 Twinsill 安装。',
                  };
              }
              onEvent(this, event);
            } on FormatException {
              // The last line can be interrupted when closing the application.
            }
          },
          onDone: () => unawaited(completeExit()),
          onError: (Object _) => unawaited(completeExit(streamFailed: true)),
          cancelOnError: true,
        );
    unawaited(process.stdin.done.then<void>((_) {}).catchError((Object _) {}));
  }

  final Process process;
  final uptime = Stopwatch()..start();
  final ready = Completer<Map<String, Object?>>();
  final exited = Completer<void>();
  final _settings = <int, Completer<Map<String, Object?>>>{};
  Map<String, Object?>? presence;
  String? failure;
  int? exitCode;
  int? windowsFault;
  bool closed = false;
  bool supportsPermissionStatus = false;
  bool checkedPermissions = false;
  bool _stopping = false;

  Future<Map<String, Object?>> apply(int id, Map<String, Object?> settings) =>
      exchange(id, {
        'command': 'apply_settings',
        'config': {'request': id, ...settings},
      });

  Future<Map<String, Object?>> exchange(
    int id,
    Map<String, Object?> command,
  ) async {
    if (closed || _stopping) throw StateError('本机接收程序不可用。');
    final response = Completer<Map<String, Object?>>();
    _settings[id] = response;
    try {
      send(command);
      return await response.future.timeout(const Duration(seconds: 12));
    } finally {
      _settings.remove(id);
    }
  }

  void send(Map<String, Object?> command) {
    if (!_stopping && !closed) process.stdin.writeln(jsonEncode(command));
  }

  Future<void> stop() async {
    if (_stopping || closed) return;
    _stopping = true;
    unawaited(_closeInput());
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill();
    }
  }

  Future<void> _closeInput() async {
    // A crash can close the pipe before stdout reports EOF. Always attempt
    // to signal EOF too, without delaying the bounded wait for process exit.
    try {
      try {
        process.stdin.writeln(jsonEncode({'command': 'stop'}));
      } finally {
        await process.stdin.close();
      }
    } on StateError {
      // The input sink has already closed.
    } on IOException {
      // The receiver exited before the stop command was flushed.
    }
  }
}
