import '../connection/device_id.dart';
import '../lan/native_desktop.dart';
import '../ui/components/nd_icons.dart';

typedef LiveDeviceIdentity = ({String? name, String? os});

String? normalizeDeviceOs(String? raw) => switch (raw?.trim().toLowerCase()) {
  'windows' => 'windows',
  'macos' => 'macos',
  'linux' => 'linux',
  _ => null,
};

String? deviceOsLabel(String? os) => switch (normalizeDeviceOs(os)) {
  'windows' => 'Windows',
  'macos' => 'macOS',
  'linux' => 'Linux',
  _ => null,
};

NdGlyph deviceOsGlyph(String? os, {bool lan = false}) =>
    switch (normalizeDeviceOs(os)) {
      'windows' => NdGlyph.windows,
      'macos' => NdGlyph.laptop,
      'linux' => NdGlyph.terminal,
      _ => lan ? NdGlyph.lan : NdGlyph.desktop,
    };

/// Display only. The endpoint and raw ID remain the connection and copy keys.
final class DeviceDisplayInfo {
  const DeviceDisplayInfo._(
    this.code,
    this.manualAlias,
    this.hostName,
    this.os,
    this.isLan,
  );

  factory DeviceDisplayInfo.resolve(
    RecentDevice device, {
    String? discoveredName,
    String? discoveredOs,
    String? liveHostName,
    String? liveOs,
  }) {
    final lan = device.origin == null;
    final code = lan ? device.endpoint : formatDeviceId(device.address);
    String? name(String? raw) {
      final value = raw?.trim();
      if (value == null ||
          value.isEmpty ||
          value == device.endpoint ||
          value == device.address ||
          value == code) {
        return null;
      }
      return value;
    }

    return DeviceDisplayInfo._(
      code,
      name(device.label),
      name(liveHostName) ?? name(discoveredName) ?? name(device.hostName),
      normalizeDeviceOs(liveOs) ??
          normalizeDeviceOs(discoveredOs) ??
          normalizeDeviceOs(device.hostOs),
      lan,
    );
  }

  final String code;
  final String? manualAlias, hostName, os;
  final bool isLan;

  String get title => manualAlias ?? hostName ?? code;
  bool get hasName => title != code;
  String? get subtitleCode => hasName ? code : null;
  String get channel => isLan ? '局域网直连' : '设备 ID';
}
