import '../ui/components/nd_file_icon.dart';

const fileShortcuts = {
  'desktop': ('桌面', NdFileKind.desktop),
  'downloads': ('下载', NdFileKind.downloads),
  'documents': ('文档', NdFileKind.documents),
  'pictures': ('图片', NdFileKind.pictures),
  'videos': ('视频', NdFileKind.videos),
  'music': ('音乐', NdFileKind.music),
  'home': ('主目录', NdFileKind.home),
};

final _drivePrefix = RegExp(r'^([a-zA-Z]):(?=$|[/\\])');
final _driveMount = RegExp(r'^drive-([a-zA-Z])$');

NdFileKind fileMountKind(String id) =>
    id == 'filesystem' || _driveMount.hasMatch(id)
    ? NdFileKind.drive
    : fileShortcuts[id]?.$2 ?? NdFileKind.folder;

String formatLocalFilePath(String root, [List<String> path = const []]) {
  final windows = _drivePrefix.hasMatch(root) || root.startsWith(r'\\');
  final slash = windows ? '\\' : '/';
  final normalized = windows ? root.replaceAll('/', slash) : root;
  final base = normalized.replaceFirst(
    windows ? RegExp(r'\\+$') : RegExp(r'/+$'),
    '',
  );
  if (path.isNotEmpty) return [base, ...path].join(slash);
  if (base.isEmpty || windows && base.endsWith(':')) return '$base$slash';
  return base;
}

String formatRemoteFilePath(
  List<String> path, {
  required bool fullSystem,
  required Map<String, String> mounts,
  Map<String, String> mountPaths = const {},
}) {
  if (path.isEmpty) return '';
  if (!fullSystem) return path.join('/');
  final first = path.first;
  final rest = path.sublist(1);
  if (_driveMount.firstMatch(first) case final drive?) {
    return formatLocalFilePath('${drive[1]!.toUpperCase()}:', rest);
  }
  if (first == 'filesystem') return formatLocalFilePath('/', rest);
  final location = _shortcutLocation(first, mounts, mountPaths);
  if (location != null) {
    return formatRemoteFilePath(
      [...location, ...rest],
      fullSystem: true,
      mounts: mounts,
    );
  }
  final slash = mounts.keys.any(_driveMount.hasMatch) ? '\\' : '/';
  return [mounts[first] ?? first, ...rest].join(slash);
}

/// At the top of a shortcut, translate its parent back to an advertised
/// volume ID. Without that information the only safe parent is "Computer".
List<String> parentRemoteFilePath(
  List<String> path, {
  required bool fullSystem,
  required Map<String, String> mounts,
  required Map<String, String> mountPaths,
}) {
  if (path.isEmpty) return const [];
  final physical = fullSystem && path.length == 1
      ? _shortcutLocation(path.first, mounts, mountPaths)
      : null;
  final parts = physical ?? path;
  return parts.sublist(0, parts.length - 1);
}

List<String>? _shortcutLocation(
  String id,
  Map<String, String> mounts,
  Map<String, String> mountPaths,
) {
  final absolute = mountPaths[id];
  if (absolute == null ||
      !fileShortcuts.containsKey(id) ||
      !mounts.containsKey(id) ||
      !(_drivePrefix.hasMatch(absolute) || absolute.startsWith('/')) ||
      absolute.startsWith('//') ||
      absolute.contains(RegExp(r'[\x00-\x1f]'))) {
    return null;
  }
  return parseRemoteFilePath(absolute, fullSystem: true, mounts: mounts);
}

/// Translate a displayed path into protocol mount IDs and relative segments.
/// The host still validates every segment and resolves it under its pinned root.
List<String>? parseRemoteFilePath(
  String text, {
  required bool fullSystem,
  required Map<String, String> mounts,
}) {
  final input = text.trim();
  if (input.isEmpty) return const [];
  if (!fullSystem) return _parts(input);
  if (_drivePrefix.firstMatch(input) case final drive?) {
    final id = 'drive-${drive[1]!.toUpperCase()}';
    return _under(mounts, id, input.substring(drive.end));
  }
  if (input.startsWith('/')) return _under(mounts, 'filesystem', input);
  if (input.startsWith(r'\\')) return null;
  final segments = _parts(input);
  if (segments == null || segments.isEmpty) return null;
  final prefix = segments.first.toLowerCase();
  final mount = mounts.entries
      .where(
        (entry) =>
            entry.key.toLowerCase() == prefix ||
            entry.value.toLowerCase() == prefix ||
            prefix == '~' && entry.key == 'home',
      )
      .firstOrNull;
  return mount == null ? null : [mount.key, ...segments.skip(1)];
}

List<String>? _under(Map<String, String> mounts, String id, String path) {
  final mount = mounts.keys
      .where((key) => key.toLowerCase() == id.toLowerCase())
      .firstOrNull;
  final parts = _parts(path);
  return mount == null || parts == null ? null : [mount, ...parts];
}

List<String>? _parts(String input) {
  final parts = input
      .split(RegExp(r'[/\\]+'))
      .where((part) => part.isNotEmpty)
      .toList();
  return parts.any((part) => part == '.' || part == '..' || part.contains(':'))
      ? null
      : parts;
}
