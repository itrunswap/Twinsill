import '../lan/native_collaboration.dart' show canWriteFiles;
import 'directory_origin.dart';
import 'session_permissions.dart';
import 'transport_engine.dart';
import 'video_quality.dart';

enum ApprovalPolicy {
  passwordAccess('password_access', '输入密码直接连接', '密码正确即可按下方权限远控和传文件。'),
  manual('manual', '手动同意', '每次连接由本机批准。'),
  trustedDevices('trusted_devices', '每次连接需本机同意', '同意时可记住设备，30 天内已授权的操作免确认。'),
  password('password', '密码直连，仅限桌面', '当前沿用旧版设置，仅远控免确认，传文件仍需本机同意。'),
  trustedOnly('trusted_only', '仅允许可信设备连接', '仅已信任的设备可凭密码连接，权限限于此前批准的范围。');

  const ApprovalPolicy(this.value, this.label, this.description);
  final String value, label, description;

  // Keep all five protocol values. Only project legacy modes for the settings UI.
  ApprovalPolicy get desktopAdmission => switch (this) {
    password => passwordAccess,
    manual => trustedDevices,
    _ => this,
  };

  static ApprovalPolicy fromValue(Object? value) => values.firstWhere(
    (policy) => policy.value == value,
    orElse: () => manual,
  );
}

enum FileAccessScope {
  askEachTime('ask_each_time', '每次询问'),
  shareRoot('share_root', '指定文件夹'),
  fullSystem('full_system', '全部目录');

  const FileAccessScope(this.value, this.label);
  final String value, label;

  // Older settings omit the scope when using a shared folder. Never change
  // their mode or discard a previously selected folder while loading them.
  static FileAccessScope fromValue(Object? value) => values.firstWhere(
    (scope) => scope.value == value,
    orElse: () => shareRoot,
  );
}

final class DesktopSettings {
  const DesktopSettings({
    this.useSelfHosted = false,
    this.directory = '',
    this.forceRelay = false,
    this._transportEngine,
    this.lanAllowed = true,
    this.lanDiscoveryDisabled = false,
    this.idReceiveDisabled = false,
    this.address = '',
    this.port = 53980,
    this.source = '',
    String shareRoot = '',
    FileAccessScope? fileAccessScope,
    bool allowShell = false,
    this.allowVirtualDisplay = true,
    this.privacyAllowed = 0,
    this.approvalPolicy = ApprovalPolicy.passwordAccess,
    this.downloadRoot = '',
    this.quality = 'auto',
    this.fps = 30,
    this.streamResolution = StreamResolution.native,
    this.maxVideoMbps,
    this.videoCodec = DesktopVideoCodec.auto,
    this.softwareEncoding = false,
    this.permissions = const DesktopPermissions(),
  }) : shareRoot = fileAccessScope == FileAccessScope.askEachTime
           ? ''
           : shareRoot,
       fileAccessScope =
           fileAccessScope ??
           (shareRoot == ''
               ? FileAccessScope.fullSystem
               : FileAccessScope.shareRoot),
       allowShell = allowShell && approvalPolicy != ApprovalPolicy.trustedOnly;

  factory DesktopSettings.fromJson(Map<String, Object?> json) {
    final video = json['video'] as Map?;
    final encoding = video?['encoding'] as Map?;
    final quality = VideoQuality.fromJson({
      'preset': json['quality'],
      'fps': json['fps'],
      'resolution': video?['resolution'],
      'max_mbps': video?['max_mbps'],
    });
    return DesktopSettings(
      useSelfHosted: json['use_self_hosted'] == true,
      directory: json['directory'] as String,
      forceRelay: json['force_relay'] == true,
      transportEngine: TransportEnginePreference.tryParse(
        json['transport_engine'],
      ),
      lanAllowed: json['lan_allowed'] == true,
      lanDiscoveryDisabled: json['lan_discovery_disabled'] == true,
      idReceiveDisabled: json['id_receive_disabled'] == true,
      address: json['address'] as String,
      port: json['port'] as int,
      source: json['source'] as String,
      shareRoot: json['share_root'] as String,
      fileAccessScope: FileAccessScope.fromValue(json['file_access_scope']),
      allowShell: json['allow_shell'] == true,
      allowVirtualDisplay: json['allow_virtual_display'] != false,
      privacyAllowed: switch (json['privacy_allowed']) {
        final int bits when bits >= 0 => bits & 7,
        _ => 0,
      },
      approvalPolicy: ApprovalPolicy.fromValue(
        json['approval_policy'] ??
            (json['unattended'] == true
                ? ApprovalPolicy.trustedDevices.value
                : null),
      ),
      downloadRoot: json['download_root'] as String,
      quality: quality.profile.name,
      fps: quality.fps,
      streamResolution: quality.resolution,
      maxVideoMbps: quality.maxMbps,
      videoCodec: DesktopVideoCodec.parse(encoding?['codec']),
      softwareEncoding: encoding?['software'] == true,
      permissions: DesktopPermissions.fromJson(json['permissions']),
    );
  }

  final bool useSelfHosted,
      forceRelay,
      lanAllowed,
      lanDiscoveryDisabled,
      idReceiveDisabled,
      allowShell,
      softwareEncoding;
  final ApprovalPolicy approvalPolicy;
  final FileAccessScope fileAccessScope;
  final String directory, address, source, shareRoot, downloadRoot, quality;
  final bool allowVirtualDisplay;
  final int port, fps, privacyAllowed;
  final StreamResolution streamResolution;
  final DesktopVideoCodec videoCodec;
  final int? maxVideoMbps;
  final DesktopPermissions permissions;
  final TransportEnginePreference? _transportEngine;

  TransportEnginePreference get transportEngine =>
      _transportEngine ?? TransportEnginePreference.platformDefault;

  bool get usesNativeUdp =>
      transportEngine == TransportEnginePreference.nativeUdp;

  // Mirror the managed Agent's per-session policy. Keep the saved WebRTC
  // preferences intact when changing the transport or unrelated settings.
  DesktopVideoCodec get effectiveVideoCodec =>
      usesNativeUdp && videoCodec == DesktopVideoCodec.vp8
      ? DesktopVideoCodec.auto
      : videoCodec;

  bool get effectiveSoftwareEncoding => !usesNativeUdp && softwareEncoding;

  VideoQuality get videoQuality => VideoQuality(
    profile: VideoProfile.parse(quality),
    fps: fps,
    resolution: streamResolution,
    maxMbps: maxVideoMbps,
  );

  String? activeDirectory(String defaultDirectory) =>
      normalizeDirectoryOrigin(useSelfHosted ? directory : defaultDirectory);

  String get accessNotice {
    final notice = switch (approvalPolicy) {
      ApprovalPolicy.password =>
        '${approvalPolicy.description}点击「应用新策略」或修改来访权限后，传文件也可凭密码直连。',
      ApprovalPolicy.manual =>
        '当前沿用旧版设置，每次连接都需本机同意。点击「应用新策略」或修改来访权限后，可信设备在已授权范围内免确认。',
      _ => null,
    };
    if (notice == null) return approvalPolicy.description;
    final ask =
        fileAccessScope == FileAccessScope.askEachTime ||
        fileAccessScope == FileAccessScope.shareRoot &&
            shareRoot.trim().isEmpty;
    final enableChanges =
        canWriteFiles(permissions.incoming.capabilities) &&
        !permissions.allowFileChanges;
    return [
      notice,
      if (ask) '文件管理仍需逐次确认。',
      if (enableChanges) '应用或重选当前策略还将允许覆盖、改名和删除文件。',
    ].join();
  }

  DesktopSettings withLanListener({
    bool? useSelfHosted,
    String? directory,
    bool? forceRelay,
    TransportEnginePreference? transportEngine,
    String? address,
    int? port,
    bool? lanAllowed,
    bool? lanDiscoveryDisabled,
    bool? idReceiveDisabled,
    bool? allowShell,
    bool? allowVirtualDisplay,
    int? privacyAllowed,
    ApprovalPolicy? approvalPolicy,
    DesktopPermissions? permissions,
    bool? softwareEncoding,
    String? source,
    String? shareRoot,
    FileAccessScope? fileAccessScope,
    String? downloadRoot,
    DesktopVideoCodec? videoCodec,
  }) => DesktopSettings(
    useSelfHosted: useSelfHosted ?? this.useSelfHosted,
    directory: directory ?? this.directory,
    forceRelay: forceRelay ?? this.forceRelay,
    transportEngine: transportEngine ?? _transportEngine,
    lanAllowed: lanAllowed ?? this.lanAllowed,
    lanDiscoveryDisabled: lanDiscoveryDisabled ?? this.lanDiscoveryDisabled,
    idReceiveDisabled: idReceiveDisabled ?? this.idReceiveDisabled,
    address: address ?? this.address,
    port: port ?? this.port,
    source: source ?? this.source,
    shareRoot: shareRoot ?? this.shareRoot,
    fileAccessScope: fileAccessScope ?? this.fileAccessScope,
    allowShell: allowShell ?? this.allowShell,
    allowVirtualDisplay: allowVirtualDisplay ?? this.allowVirtualDisplay,
    privacyAllowed: privacyAllowed ?? this.privacyAllowed,
    approvalPolicy: approvalPolicy ?? this.approvalPolicy,
    downloadRoot: downloadRoot ?? this.downloadRoot,
    quality: quality,
    fps: fps,
    streamResolution: streamResolution,
    maxVideoMbps: maxVideoMbps,
    videoCodec: videoCodec ?? this.videoCodec,
    softwareEncoding: softwareEncoding ?? this.softwareEncoding,
    permissions: permissions ?? this.permissions,
  );

  Map<String, Object?> toJson() => {
    'use_self_hosted': useSelfHosted,
    'directory': directory,
    if (forceRelay) 'force_relay': true,
    'transport_engine': transportEngine.value,
    'lan_allowed': lanAllowed,
    if (lanDiscoveryDisabled) 'lan_discovery_disabled': true,
    if (idReceiveDisabled) 'id_receive_disabled': true,
    'address': address,
    'port': port,
    'source': source,
    'share_root': shareRoot,
    if (fileAccessScope != FileAccessScope.shareRoot)
      'file_access_scope': fileAccessScope.value,
    'allow_shell': allowShell,
    'allow_virtual_display': allowVirtualDisplay,
    'privacy_allowed': privacyAllowed,
    'approval_policy': approvalPolicy.value,
    'download_root': downloadRoot,
    'quality': quality,
    'fps': fps,
    if (streamResolution != StreamResolution.native ||
        maxVideoMbps != null ||
        videoCodec != DesktopVideoCodec.auto ||
        softwareEncoding)
      'video': {
        'resolution': streamResolution.value,
        'max_mbps': maxVideoMbps,
        'encoding': {'codec': videoCodec.value, 'software': softwareEncoding},
      },
    'permissions': permissions.toJson(),
  };
}

/// Keep the two adjacent port concepts separate at the connection boundary.
final class LanTarget {
  const LanTarget(this.address, this.port);

  factory LanTarget.fromInput(String input, int defaultPort) =>
      LanTarget.fromFields(input, defaultPort.toString());

  factory LanTarget.fromFields(String input, String separatePort) {
    final value = input.trim().replaceAll('：', ':');
    final bracketed = RegExp(r'^\[([^\]]+)\]\s*(?::(.*))?$').firstMatch(value);
    if (bracketed != null) {
      return LanTarget(
        bracketed[1]!.trim(),
        bracketed[2]?.trim() ?? separatePort,
      );
    }
    final first = value.indexOf(':');
    if (first >= 0 && first == value.lastIndexOf(':')) {
      return LanTarget(
        value.substring(0, first).trim(),
        value.substring(first + 1).trim(),
      );
    }
    return LanTarget(value, separatePort);
  }

  final String address, port;

  String get endpoint =>
      address.contains(':') ? '[$address]:$port' : '$address:$port';
}
