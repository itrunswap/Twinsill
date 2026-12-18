import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart';

/// Build metadata is looked up only when requested. The desktop UI can run
/// against an older native library which does not implement this operation.
final class DesktopBuildInfo {
  const DesktopBuildInfo._(
    this.version,
    this.core,
    this.architecture,
    this.number,
  );
  final String? version, core, architecture;
  final int? number;

  static String? _safeVersion(Object? value) =>
      value is String &&
          value.length <= 48 &&
          RegExp(r'^v?[0-9]+\.[0-9]+\.[0-9]+(?:[-+][a-zA-Z0-9.+-]+)?$')
              .hasMatch(value)
      ? value
      : null;

  factory DesktopBuildInfo.parse(Object? version, Object? raw) {
    final data = raw is Map ? raw : const {};
    return DesktopBuildInfo._(
      _safeVersion(version),
      _safeVersion(data['version']),
      switch (data['architecture']) {
        'aarch64' => 'ARM64',
        'x86_64' => 'x64',
        'x86' => 'x86',
        _ => null,
      },
      switch (data['build']) {
        final int n when n > 0 && n < 1000000000000 => n,
        _ => null,
      },
    );
  }

  static Future<DesktopBuildInfo> load(
    Future<Object?> Function(Map<String, Object?>)? local,
  ) async {
    final version = await loadDesktopVersion();
    try {
      return DesktopBuildInfo.parse(
        version,
        await local?.call({'operation': 'build_info'}),
      );
    } on StateError {
      return DesktopBuildInfo.parse(version, null);
    } on Exception {
      return DesktopBuildInfo.parse(version, null);
    }
  }

  String get summary => [
    '版本 ${version ?? '未知'}',
    if (core != null && core != version) '核心 $core',
    '构建号 ${number ?? '未知'}',
    architecture ?? '架构未知',
  ].join(' · ');
}

Future<String?> loadDesktopVersion() async {
  try {
    final String? version;
    if (Platform.isLinux) {
      final data = jsonDecode(await rootBundle.loadString('version.json'));
      version = data is Map && data['version'] is String
          ? data['version'] as String
          : null;
    } else {
      version = await const MethodChannel('dev.nexdesk/background')
          .invokeMethod<String>('appVersion');
    }
    if (version != null && version.trim().isNotEmpty) return version.trim();
  } on MissingPluginException {
    // A developer runner may not include the native metadata bridge.
  } on PlatformException {
    // Use the release build's metadata if the platform could not supply it.
  } on FlutterError {
    // Linux debug bundles can be created without a generated version asset.
  } on FormatException {
    // Ignore a malformed generated asset.
  }
  const fallback = String.fromEnvironment('NEXDESK_RELEASE_VERSION');
  return fallback.isEmpty ? null : fallback;
}
