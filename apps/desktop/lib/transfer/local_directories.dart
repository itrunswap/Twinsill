import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../preview/native_preview.dart';
import '../ui/components/nd_components.dart';
import 'file_paths.dart';

typedef DirectoryOpener = Future<bool> Function(String path);

typedef LocalFileLocation = ({String path, String label, NdFileKind kind});

Future<List<LocalFileLocation>> fileLocations() async {
  Map<String, Object?> paths = const {};
  try {
    paths = await NativePreview.fileLocations();
  } on PlatformException {
    // Use known local directories when a system shortcut is unavailable.
  } on MissingPluginException {
    // A directory picker remains available with older runners.
  }
  final home =
      Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  final volumes = (paths['volumes'] as List?)?.whereType<String>().toList();
  final drive = Platform.environment['SystemDrive'] ?? 'C:';
  final roots =
      (volumes?.isNotEmpty == true
              ? volumes!
              : [Platform.isWindows ? '$drive\\' : '/'])
          .where((path) => path.isNotEmpty)
          .map(formatLocalFilePath)
          .toSet();
  final folders = await Future.wait([
    for (final key in fileShortcuts.keys.where((key) => key != 'home'))
      (() async {
        final (label, kind) = fileShortcuts[key]!;
        final reported = paths[key];
        final path = reported is String && reported.isNotEmpty
            ? reported
            : key == 'downloads'
            ? await defaultDownloadDirectory()
            : home == null || home.isEmpty
            ? null
            : formatLocalFilePath(home, [
                Platform.isMacOS && key == 'videos'
                    ? 'Movies'
                    : '${key[0].toUpperCase()}${key.substring(1)}',
              ]);
        if (path == null || path.isEmpty) return null;
        if (reported == null && !await Directory(path).exists()) return null;
        return (path: formatLocalFilePath(path), label: label, kind: kind);
      })(),
  ]);
  return [
    for (final root in roots) (path: root, label: root, kind: NdFileKind.drive),
    ...folders.nonNulls,
  ];
}

Future<String?> defaultDownloadDirectory() async {
  try {
    final native = await NativePreview.defaultDownloadDirectory();
    if (native != null && Directory(native).isAbsolute) return native;
  } on PlatformException {
    // Fall back to the conventional directory on older or restricted runners.
  } on MissingPluginException {
    // The file picker and directory opener also work independently.
  }
  final home =
      Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  if (home == null || home.isEmpty) return null;
  return '$home${Platform.pathSeparator}Downloads';
}

Future<bool> openLocalDirectory(String path) async {
  try {
    final directory = Directory(path);
    if (!directory.isAbsolute || !await directory.exists()) return false;
    final command = Platform.isWindows
        ? 'explorer.exe'
        : Platform.isMacOS
        ? '/usr/bin/open'
        : 'xdg-open';
    await Process.start(command, [path], mode: ProcessStartMode.detached);
    return true;
  } on IOException {
    return false;
  }
}

Future<void> openDownloadDirectory(
  BuildContext context,
  String configured, {
  DirectoryOpener open = openLocalDirectory,
}) async {
  final fallback = configured.isEmpty;
  final path = fallback ? await defaultDownloadDirectory() : configured;
  final opened = path != null && await open(path);
  if (!context.mounted) return;
  if (!opened) {
    NdToastOverlay.show(context, '无法打开接收文件夹。', tone: NdBadgeTone.danger);
  } else if (fallback) {
    NdToastOverlay.show(context, '已打开系统默认下载目录。');
  }
}
