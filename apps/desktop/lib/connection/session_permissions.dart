import '../lan/native_collaboration.dart' show CollaborationCapability;

final class SessionPermissions {
  const SessionPermissions({required this.control, required this.capabilities});

  static const viewing = SessionPermissions(control: false, capabilities: 1);
  // The outgoing defaults and the approval ceiling are not user-facing modes.
  static const defaultRequest = SessionPermissions(
    control: true,
    capabilities: 51,
  );
  static const approvalLimit = SessionPermissions(
    control: true,
    capabilities: 63,
  );
  // Incoming only. Deliveries are always scoped to their own manifest.
  static const incomingDefault = SessionPermissions(
    control: true,
    capabilities: 63 | 128,
  );

  final bool control;
  final int capabilities;

  int get effectiveCapabilities =>
      control ? capabilities : capabilities & ~CollaborationCapability.text.bit;

  // Legacy "full control" profiles also saved file-manager access (63).
  // A desktop advertises quick transfers independently. Preserve the stored
  // profile, but never negotiate directory access on its video connection.
  int get desktopCapabilities => capabilities & defaultRequest.capabilities;

  String get summary {
    final fileMask =
        CollaborationCapability.fileRead.bit |
        CollaborationCapability.fileWrite.bit;
    final bothFiles = (effectiveCapabilities & fileMask) == fileMask;
    final labels = [
      if (control) '键鼠控制',
      for (final capability in CollaborationCapability.values)
        if (bothFiles && capability == CollaborationCapability.fileRead)
          '浏览、下载和上传文件'
        else if (!(bothFiles &&
                capability == CollaborationCapability.fileWrite) &&
            effectiveCapabilities & capability.bit != 0)
          capability.label,
    ];
    return labels.isEmpty ? '仅观看画面' : labels.join('、');
  }

  bool permits(SessionPermissions previous) =>
      (control || !previous.control) &&
      (effectiveCapabilities & previous.effectiveCapabilities) ==
          previous.effectiveCapabilities;
}

final class DesktopPermissions {
  const DesktopPermissions({
    this.outgoing = SessionPermissions.defaultRequest,
    this.incoming = SessionPermissions.incomingDefault,
    this.deviceAuthorization = true,
    this._allowFileChanges = true,
  });

  factory DesktopPermissions.fromJson(Object? value) {
    if (value is! Map) return const DesktopPermissions();
    return DesktopPermissions(
      outgoing: SessionPermissions(
        control: value['request_control'] as bool? ?? true,
        capabilities:
            value['request_capabilities'] as int? ??
            SessionPermissions.defaultRequest.capabilities,
      ),
      incoming: SessionPermissions(
        control: value['allow_control'] as bool? ?? true,
        capabilities:
            value['allowed_capabilities'] as int? ??
            SessionPermissions.incomingDefault.capabilities,
      ),
      deviceAuthorization: value['device_authorization'] as bool? ?? true,
      allowFileChanges: value['allow_file_changes'] as bool? ?? true,
    );
  }

  final SessionPermissions outgoing, incoming;
  final bool deviceAuthorization, _allowFileChanges;
  bool get allowFileChanges =>
      _allowFileChanges &&
      incoming.capabilities & CollaborationCapability.fileWrite.bit != 0;

  DesktopPermissions withIncoming(SessionPermissions value, {bool? changes}) =>
      DesktopPermissions(
        outgoing: outgoing,
        incoming: value,
        deviceAuthorization: deviceAuthorization,
        allowFileChanges: changes ?? allowFileChanges,
      );

  Map<String, Object?> toJson() => {
    'request_control': outgoing.control,
    'request_capabilities': outgoing.effectiveCapabilities,
    'allow_control': incoming.control,
    'allowed_capabilities': incoming.effectiveCapabilities,
    'device_authorization': deviceAuthorization,
    'allow_file_changes': allowFileChanges,
  };
}
