import 'dart:async';
import 'dart:io' show Directory;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/desktop_settings.dart' show FileAccessScope;
import '../lan/local_clipboard_media.dart';
import '../lan/native_collaboration.dart';
import '../preview/native_preview.dart';
import '../session/cascading_menu.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'file_paths.dart';
import 'local_directories.dart';
import 'transfer_center.dart';
import 'transfer_conflicts.dart';
import 'window_file_drop.dart';

class FileAccessBadge extends StatelessWidget {
  const FileAccessBadge(
    this.capabilities, {
    super.key,
    this.scope = FileAccessScope.shareRoot,
  });
  final int capabilities;
  final FileAccessScope scope;

  @override
  Widget build(BuildContext context) {
    final writable = canWriteFiles(capabilities);
    final access = writable
        ? (canChangeFiles(capabilities)
              ? '可修改和删除'
              : canReadFiles(capabilities)
              ? '下载与新建'
              : '仅上传')
        : '只读';
    return NdBadge(
      '${scope == FileAccessScope.fullSystem ? '可用目录' : '共享目录'} · $access',
      tone: writable ? NdBadgeTone.blue : NdBadgeTone.neutral,
    );
  }
}

class DualPaneFileBrowser extends StatefulWidget {
  const DualPaneFileBrowser({
    super.key,
    required this.native,
    required this.transfers,
    required this.target,
    required this.capabilities,
    this.initialDirectory = '',
    this.visible = true,
    this.localName,
    this.localDeviceCode,
    this.remoteDeviceCode,
    this.remotePeer,
    this.onFileEvent,
  });

  final NativeCollaboration native;
  final TransferCenter transfers;
  final TransferTarget target;
  final int capabilities;
  final String initialDirectory;
  final bool visible;
  final String? localName, localDeviceCode, remoteDeviceCode;
  final RemoteFilePeer? remotePeer;
  final ValueChanged<String>? onFileEvent;

  @override
  State<DualPaneFileBrowser> createState() => _DualPaneFileBrowserState();
}

class _DualPaneFileBrowserState extends State<DualPaneFileBrowser> {
  static const _prefetchPages = 2;
  static const _scrollPrefetchDistance = 240.0;
  static const _progressDelay = Duration(milliseconds: 150);

  final _local = _Browser(remote: false);
  final _remote = _Browser(remote: true);
  String? _root;
  Completer<void>? _rootChange;
  int _rootEpoch = 0;
  bool _busy = false, _confirming = false;
  int _tabEpoch = 0;
  bool _readingClipboard = false;
  ({_Selection selection, Future<int?> sequence})? _copied;

  int get _viewer => widget.target.viewer;
  bool get _canUpload => canWriteFiles(widget.capabilities);
  bool get _canDownload => canReadFiles(widget.capabilities);
  bool get _canBrowse => _canUpload || _canDownload;
  bool get _localReady => _root != null && _rootChange == null;

  @override
  void initState() {
    super.initState();
    widget.transfers.downloadRoot.addListener(_defaultChanged);
    widget.transfers.addListener(_tasksChanged);
    _busy = _hasTasks;
    unawaited(_refreshLocations());
    if (_canBrowse) unawaited(_open(_remote, const []));
    unawaited(_initializeRoot());
  }

  @override
  void didUpdateWidget(DualPaneFileBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    final peerChanged =
        oldWidget.target != widget.target ||
        oldWidget.remotePeer != widget.remotePeer ||
        oldWidget.remoteDeviceCode != widget.remoteDeviceCode;
    final switched = oldWidget.visible != widget.visible || peerChanged;
    if (switched) {
      for (final side in [_local, _remote]) {
        side.selected.clear();
        side.anchor = null;
      }
    }
    if (switched || oldWidget.capabilities != widget.capabilities) {
      _tabEpoch++;
      _copied = null;
    }
    final hadAccess =
        canWriteFiles(oldWidget.capabilities) ||
        canReadFiles(oldWidget.capabilities);
    if (peerChanged || hadAccess != _canBrowse) {
      _remote
        ..reset()
        ..clearScope();
      if (_canBrowse) unawaited(_open(_remote, const []));
    }
    if (oldWidget.target.viewer != _viewer) {
      _busy = _hasTasks;
      _root = null;
      _local.reset();
      _local.history.clear();
      unawaited(_downloadRoot());
    }
  }

  @override
  void dispose() {
    widget.transfers.downloadRoot.removeListener(_defaultChanged);
    widget.transfers.removeListener(_tasksChanged);
    _local.dispose();
    _remote.dispose();
    super.dispose();
  }

  bool get _hasTasks =>
      widget.transfers.tasksFor(_viewer).any((task) => !task.terminal);

  void _tasksChanged() {
    final busy = _hasTasks;
    if (_busy && !busy) {
      if (_localReady && !_local.loading && !_local.virtualRoot) {
        unawaited(_open(_local, _local.path));
      }
      if (_canBrowse && !_remote.loading) {
        unawaited(_open(_remote, _remote.path));
      }
    }
    _busy = busy;
  }

  Future<void> _initializeRoot() async {
    await widget.transfers.refreshDownloadRoot();
    if (!mounted || _rootEpoch != 0) return;
    final configured =
        widget.transfers.downloadRoot.value ?? widget.initialDirectory;
    final existing = widget.transfers.localRoot(_viewer);
    if (existing != null && existing == configured) {
      _root = existing;
      await _open(_local, const []);
    } else {
      await _downloadRoot(configured);
    }
  }

  void _defaultChanged() {
    if (widget.transfers.downloadRoot.value case final path?) {
      if (path != _root || _rootChange != null) {
        unawaited(_downloadRoot(path));
      }
    }
  }

  Future<void> _downloadRoot([String? configured]) async {
    final current =
        configured ??
        widget.transfers.downloadRoot.value ??
        widget.initialDirectory;
    final version = ++_rootEpoch;
    final path = current.isNotEmpty
        ? current
        : await defaultDownloadDirectory();
    if (!mounted || version != _rootEpoch) return;
    if (path == null) {
      _clearUnavailableRoot();
      return;
    }
    await _setRoot(path, fromSettings: true, defaultInbox: current.isEmpty);
  }

  void _clearUnavailableRoot() {
    setState(() {
      _root = null;
      _local.reset();
      _local.issue = '接收文件夹不可用，请在基本设置中更改接收位置。';
    });
  }

  Future<bool> _setRoot(
    String path, {
    bool fromSettings = false,
    bool defaultInbox = false,
    bool remember = false,
    List<String> openPath = const [],
    bool toastFailure = false,
  }) async {
    if (!mounted || path.isEmpty) return false;
    if (!fromSettings && _rootChange == null && _root == path) {
      return _open(
        _local,
        openPath,
        remember: remember,
        toastFailure: toastFailure,
      );
    }
    _rootEpoch++;
    final revision = _beginOpening(_local);
    // A local list resolves its path against the viewer's mutable native root.
    if (_rootChange case final pending?) {
      await pending.future;
      if (!mounted || revision != _local.revision) return false;
    }
    final previous = _location(_local);
    final change = _rootChange = Completer<void>();
    var changed = false;
    var loaded = false;
    try {
      if (fromSettings || path != previous.root) {
        await _setNativeRoot(path, defaultInbox: defaultInbox);
        changed = true;
        if (!mounted || revision != _local.revision) return false;
      }
      final page = await _readPage(_local, openPath);
      if (!mounted || revision != _local.revision) return false;
      setState(() {
        if (remember &&
            (previous.computer ||
                previous.root != null &&
                    (previous.root != path ||
                        !listEquals(previous.path, openPath)))) {
          _local.remember(previous);
        }
        _root = path;
        _applyPage(_local, openPath, page);
      });
      loaded = true;
      return true;
    } on CollaborationIssue catch (error) {
      if (mounted && revision == _local.revision) {
        if (fromSettings) {
          _clearUnavailableRoot();
        } else {
          _reportPathError(_local, error, toastFailure);
        }
      }
      return false;
    } finally {
      if (mounted &&
          changed &&
          !loaded &&
          previous.root != null &&
          _root != null) {
        try {
          await _setNativeRoot(previous.root!);
        } on CollaborationIssue {
          if (mounted) {
            setState(() {
              _root = null;
              if (revision == _local.revision) _local.reset();
            });
          }
        }
      }
      _rootChange = null;
      change.complete();
      if (mounted && revision == _local.revision) {
        setState(_local.finishOpening);
        if (loaded) unawaited(_loadMore(_local, pages: _prefetchPages));
      }
    }
  }

  Future<void> _setNativeRoot(String path, {bool defaultInbox = false}) async {
    await widget.native.request(_viewer, {
      'operation': 'local_root',
      'path': path,
      if (defaultInbox) 'default_inbox': true,
    });
  }

  _Location _location(_Browser side) => (
    root: side.remote ? null : _root,
    path: side.path,
    computer: side.computer,
  );

  Future<void> _refreshLocations() async {
    final locations = await fileLocations();
    if (!mounted) return;
    setState(() {
      _local.mounts
        ..clear()
        ..addEntries(
          locations.map((location) {
            final id = location.kind == NdFileKind.drive
                ? location.path
                : location.kind.name;
            return MapEntry(
              id,
              _Entry(
                id,
                0,
                true,
                location.label,
                null,
                mountKind: location.kind,
                localPath: location.path,
              ),
            );
          }),
        );
    });
  }

  void _showComputer({bool remember = true}) {
    if (_local.computer && !_local.loading) return;
    setState(() {
      if (remember && _root != null && !_local.computer) {
        _local.remember(_location(_local));
      }
      _rootEpoch++;
      _local.reset();
      _local.computer = true;
    });
  }

  Future<void> _browseLocal() async {
    try {
      final path = await NativePreview.selectDirectory();
      if (mounted && path != null) {
        await _setRoot(
          formatLocalFilePath(path),
          remember: true,
          toastFailure: true,
        );
      }
    } on PlatformException {
      _notice('无法打开目录选择器。');
    } on MissingPluginException {
      _notice('当前客户端的目录选择器不可用。');
    }
  }

  Future<void> _submitPath(_Browser side, String text) async {
    final input = text.trim();
    if (!side.remote) {
      if (input.isEmpty) {
        _showComputer();
      } else if (!Directory(input).isAbsolute) {
        _notice('请输入本机目录的绝对路径。');
      } else {
        await _setRoot(
          formatLocalFilePath(input),
          remember: true,
          toastFailure: true,
        );
      }
      return;
    }
    final path = parseRemoteFilePath(
      input,
      fullSystem: side.fullSystem,
      mounts: side.mountLabels,
    );
    if (path == null) {
      _notice(side.fullSystem ? '请输入已列出的远端磁盘或常用目录路径。' : '请输入共享目录内的相对路径。');
    } else {
      await _open(side, path, remember: true, toastFailure: true);
    }
  }

  Future<_DirectoryPage> _readPage(
    _Browser side,
    List<String> path, {
    String? after,
  }) async {
    final result = await widget.native.request(_viewer, {
      'operation': 'list',
      'remote': side.remote,
      'path': path,
      'after': after,
    });
    final page = result['ok'];
    if (page is! Map) throw const CollaborationIssue('invalid');
    final scope = FileAccessScope.fromValue(page['scope']);
    // A request policy is never a directory listing or an access grant.
    if (scope == FileAccessScope.askEachTime) {
      throw const CollaborationIssue('denied');
    }
    final mounts =
        side.remote && scope == FileAccessScope.fullSystem && path.isEmpty;
    final hints = page['mount_paths'];
    return (
      scope: scope,
      management: page['management'] == true,
      next: page['next'] as String?,
      entries: [
        if (page case {'entries': final List entries})
          for (final entry in entries.whereType<Map>())
            _Entry.fromJson(
              entry,
              mount: mounts,
              mountPaths: hints is Map ? hints : null,
            ),
      ],
    );
  }

  void _applyPage(_Browser side, List<String> path, _DirectoryPage page) {
    side.scrollToStart();
    if (side.remote && side.scope != page.scope) side.clearScope();
    side
      ..path = List.of(path)
      ..computer = false
      ..scope = page.scope
      ..management = page.management
      ..listed = true
      ..issue = null
      ..anchor = null
      ..openMenu = null
      ..selected.clear()
      ..entries.clear();
    if (side.virtualRoot) side.mounts.clear();
    _appendPage(side, page);
    side.finishOpening();
    if (widget.remotePeer case final peer? when side.remote) {
      widget.transfers.rememberRemoteDirectory(
        _viewer,
        peer,
        side.fullSystem ? path : const [],
      );
    }
  }

  void _appendPage(_Browser side, _DirectoryPage page) {
    side.cursor = page.next;
    if (side.virtualRoot) {
      side.mounts.addEntries(
        page.entries.map((entry) => MapEntry(entry.name, entry)),
      );
    } else {
      side.entries.addAll(page.entries);
    }
  }

  void _reportPathError(_Browser side, CollaborationIssue error, bool toast) {
    if (!mounted) return;
    final message = side.remote && side.listed && error.code == 'denied'
        ? '无法访问此远端目录，请检查目录权限或选择其他位置。'
        : error.message;
    if (toast) {
      _notice(message);
    } else {
      setState(() => side.issue = message);
    }
  }

  int _beginOpening(_Browser side) {
    final revision = ++side.revision;
    side.progressTimer?.cancel();
    setState(() {
      side.loading = true;
      side.loadingMore = false;
    });
    if (!side.showProgress) {
      side.progressTimer = Timer(_progressDelay, () {
        if (mounted && side.revision == revision && side.loading) {
          setState(() => side.showProgress = true);
        }
      });
    }
    return revision;
  }

  /// The root request is always first, including on reconnect. A directory
  /// hint never grants access, and is never sent to a shared-folder peer.
  Future<({List<String> path, _DirectoryPage page})?> _initialRemoteDirectory(
    _DirectoryPage root,
    int revision,
  ) async {
    bool current() => mounted && _remote.revision == revision && _canBrowse;
    final peer = widget.remotePeer;
    final previous = peer == null
        ? null
        : await widget.transfers.lastRemoteDirectory(_viewer, peer);
    if (!current()) return null;
    final mounts = root.entries
        .where((entry) => entry.folder)
        .map((e) => e.name)
        .toSet();
    final candidates = <List<String>>[
      if (previous != null &&
          previous.isNotEmpty &&
          mounts.contains(previous.first))
        previous,
      for (final id in ['downloads', 'home'])
        if (mounts.contains(id) && !listEquals(previous, [id])) [id],
    ];
    for (final path in candidates) {
      final _DirectoryPage page;
      try {
        page = await _readPage(_remote, path);
      } on CollaborationIssue catch (error) {
        if (!current()) return null;
        if (!const {
          'denied',
          'missing',
          'unavailable',
          'limit',
          'changed',
        }.contains(error.code)) {
          rethrow;
        }
        continue;
      }
      if (!current()) return null;
      if (page.scope != root.scope) throw const CollaborationIssue('denied');
      if (previous != null && !listEquals(path, previous)) {
        _notice('上次访问的目录已不可用，已切换到其他位置。');
      } else if (path.first == 'home' && mounts.contains('downloads')) {
        _notice('无法打开远端下载目录，已切换到主目录。');
      }
      return (path: path, page: page);
    }
    if (candidates.isNotEmpty) _notice('无法打开远端起始目录，请选择其他位置。');
    return (path: const <String>[], page: root);
  }

  Future<bool> _open(
    _Browser side,
    List<String> path, {
    bool remember = false,
    bool toastFailure = false,
  }) async {
    if (!mounted) return false;
    if (side.remote && (!_canBrowse || (!side.listed && path.isNotEmpty))) {
      return false;
    }
    if (!side.remote) {
      final root = _root;
      if (root == null) return false;
      if (_rootChange != null) {
        return _setRoot(
          root,
          openPath: path,
          remember: remember,
          toastFailure: toastFailure,
        );
      }
    }
    final revision = _beginOpening(side);
    try {
      var page = await _readPage(side, path);
      if (!mounted || revision != side.revision) return false;
      if (side.remote &&
          page.scope == FileAccessScope.fullSystem &&
          path.isEmpty) {
        // A virtual root is small, but older peers may split it across pages.
        // Resolve all advertised drives before interpreting shortcut paths.
        final cursors = <String>{};
        while (page.next != null) {
          final cursor = page.next!;
          if (!cursors.add(cursor) || cursors.length > 64) {
            throw const CollaborationIssue('invalid');
          }
          final next = await _readPage(side, path, after: cursor);
          if (!mounted || revision != side.revision) return false;
          if (page.scope != next.scope) {
            throw const CollaborationIssue('denied');
          }
          page = (
            scope: page.scope,
            management: page.management,
            next: next.next,
            entries: [...page.entries, ...next.entries],
          );
        }
        if (!side.listed) {
          final start = await _initialRemoteDirectory(page, revision);
          if (start == null || !mounted || revision != side.revision) {
            return false;
          }
          setState(() {
            _applyPage(side, start.path, start.page);
            if (start.path.isNotEmpty) {
              side.mounts
                ..clear()
                ..addEntries(page.entries.map((e) => MapEntry(e.name, e)));
            }
          });
          unawaited(_loadMore(side, pages: _prefetchPages));
          return true;
        }
      }
      if (side.remote && path.isNotEmpty && page.scope != side.scope) {
        throw const CollaborationIssue('denied');
      }
      setState(() {
        if (remember && (side.computer || !listEquals(side.path, path))) {
          side.remember(_location(side));
        }
        _applyPage(side, path, page);
      });
      unawaited(_loadMore(side, pages: _prefetchPages));
      return true;
    } on CollaborationIssue catch (error) {
      if (mounted && revision == side.revision) {
        final same = listEquals(side.path, path);
        if (side.remote && same) {
          // Do not leave deleted or inaccessible entries actionable on refresh.
          setState(() {
            side.entries.clear();
            side.selected.clear();
            side.cursor = side.anchor = side.openMenu = null;
            if (side.virtualRoot) side.mounts.clear();
          });
        }
        _reportPathError(side, error, !same && (toastFailure || side.listed));
      }
      return false;
    } finally {
      if (mounted && revision == side.revision && side.loading) {
        setState(side.finishOpening);
      }
    }
  }

  Future<void> _loadMore(_Browser side, {int pages = 1}) async {
    if (!mounted ||
        side.cursor == null ||
        side.loadingMore ||
        side.loading ||
        !side.remote && !_localReady) {
      return;
    }
    final revision = side.revision;
    final path = side.path;
    setState(() => side.loadingMore = true);
    try {
      for (var remaining = pages; remaining > 0; remaining--) {
        final after = side.cursor;
        if (after == null) break;
        final page = await _readPage(side, path, after: after);
        if (!mounted || revision != side.revision) return;
        if (page.scope != side.scope || page.next == after) {
          throw const CollaborationIssue('invalid');
        }
        setState(() => _appendPage(side, page));
      }
    } on CollaborationIssue catch (error) {
      if (mounted && revision == side.revision) _notice(error.message);
    } finally {
      if (mounted && revision == side.revision) {
        setState(() => side.loadingMore = false);
      }
    }
  }

  Future<void> _goBack(_Browser side) async {
    final previous = side.history.lastOrNull;
    if (previous == null) return;
    final bool restored;
    if (previous.computer) {
      _showComputer(remember: false);
      restored = true;
    } else {
      restored = previous.root != null && previous.root != _root
          ? await _setRoot(previous.root!, openPath: previous.path)
          : await _open(side, previous.path);
    }
    if (mounted && restored && side.history.lastOrNull == previous) {
      setState(side.history.removeLast);
    }
  }

  Future<void> _goUp(_Browser side) async {
    if (side.path.isNotEmpty) {
      await _open(
        side,
        side.remote
            ? parentRemoteFilePath(
                side.path,
                fullSystem: side.fullSystem,
                mounts: side.mountLabels,
                mountPaths: side.mountPaths,
              )
            : side.path.sublist(0, side.path.length - 1),
        remember: true,
      );
      return;
    }
    final root = _root;
    if (side.remote || side.computer || root == null) return;
    final directory = Directory(root);
    final parent = formatLocalFilePath(directory.parent.path);
    final isVolume = side.mounts.values.any(
      (entry) => entry.icon == NdFileKind.drive && entry.localPath == root,
    );
    if (parent == formatLocalFilePath(root) || isVolume) {
      _showComputer();
    } else {
      await _setRoot(parent, remember: true, toastFailure: true);
    }
  }

  Future<void> _newFolder(_Browser side) async {
    if (!_canCreate(side)) return;
    final epoch = _tabEpoch;
    final path = List<String>.of(side.path);
    final revision = side.revision;
    final root = side.remote ? null : _root;
    final name = await NdModal.show<String>(
      context,
      builder: (_) => const _FolderDialog(),
    );
    if (name == null || !mounted) return;
    if (_rootChange case final pending? when !side.remote) {
      await pending.future;
    }
    if (!mounted ||
        epoch != _tabEpoch ||
        revision != side.revision ||
        !side.remote && root != _root ||
        !listEquals(path, side.path)) {
      return;
    }
    if (!_canCreate(side)) return;
    try {
      final created = await (side.remote
          ? widget.transfers.createRemoteDirectory(_viewer, [
              ...path,
              name,
            ], conflict: 'skip')
          : widget.transfers.createLocalDirectory(_viewer, [...path, name]));
      if (created == null) _notice('目标目录已有同名项目。');
      if (mounted && created != null) {
        widget.onFileEvent?.call('新建${side.remote ? '远端' : '本机'}目录 $created');
      }
      if (mounted &&
          revision == side.revision &&
          !side.loading &&
          listEquals(path, side.path)) {
        await _open(side, path);
      }
    } on CollaborationIssue catch (error) {
      await _managementError(error, side, revision, path);
    }
  }

  Future<void> _managementError(
    CollaborationIssue error,
    _Browser side,
    int revision,
    List<String> path,
  ) async {
    if (error.code != 'timeout') {
      _notice(error.message);
      return;
    }
    _notice('等待超时，操作结果尚未确认。请核对目录内容后再重试。');
    if (mounted &&
        side.revision == revision &&
        !side.loading &&
        listEquals(side.path, path)) {
      await _open(side, path);
    }
  }

  void _notice(String message) {
    if (mounted) NdToastOverlay.show(context, message);
  }

  bool _canCreate(_Browser side) =>
      widget.visible &&
      side.issue == null &&
      !side.loading &&
      !side.virtualRoot &&
      (side.remote ? _canUpload && side.listed : _localReady);

  bool _canManage(_Browser side) =>
      _canCreate(side) &&
      (!side.remote || side.management && canChangeFiles(widget.capabilities));

  Future<void> _manage(
    _Browser side,
    _Entry entry, {
    required bool deleting,
  }) async {
    if (!_canManage(side) || _confirming) return;
    final epoch = _tabEpoch;
    final parent = List<String>.of(side.path);
    final revision = side.revision;
    final path = [...parent, entry.name];
    final location = side.remote ? '远端' : '本机';
    _confirming = true;
    try {
      if (deleting) {
        final device = _identity(side);
        final fullPath = _pathText(side, path);
        final confirmed = await NdModal.show<bool>(
          context,
          builder: (context) => NdModal(
            title: '删除$location${entry.folder ? '文件夹' : '文件'}？',
            actions: [
              NdButton(
                variant: NdButtonVariant.ghost,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              NdButton(
                variant: NdButtonVariant.danger,
                onPressed: () => Navigator.pop(context, true),
                child: const Text('删除'),
              ),
            ],
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: NdSpace.sm,
              children: [
                Text('目标设备  $device'),
                Text(
                  '目标路径  ${side.remote && !side.fullSystem ? '共享目录/' : ''}$fullPath',
                ),
                Text(
                  entry.folder
                      ? '将永久删除 1 个文件夹及其中的所有内容，无法恢复。'
                      : '将永久删除 1 个文件，无法恢复。',
                  style: NdTextStyle.body.copyWith(
                    color: context.nd.dangerText,
                  ),
                ),
              ],
            ),
          ),
        );
        if (!mounted ||
            confirmed != true ||
            epoch != _tabEpoch ||
            revision != side.revision ||
            !_canManage(side)) {
          return;
        }
        if (side.remote) {
          await widget.transfers.deleteRemote(_viewer, path);
        } else {
          await widget.native.request(_viewer, {
            'operation': 'delete_local',
            'path': path,
          });
        }
        if (mounted) widget.onFileEvent?.call('删除$location项目 ${entry.title}');
      } else {
        final name = await NdModal.show<String>(
          context,
          builder: (_) => _FolderDialog(originalName: entry.name),
        );
        if (!mounted ||
            name == null ||
            epoch != _tabEpoch ||
            revision != side.revision ||
            !_canManage(side)) {
          return;
        }
        final destination = [...parent, name];
        if (side.remote) {
          await widget.transfers.renameRemote(_viewer, path, destination);
        } else {
          await widget.native.request(_viewer, {
            'operation': 'rename_local',
            'from': path,
            'to': destination,
          });
        }
        if (mounted) {
          widget.onFileEvent?.call('重命名$location项目 ${entry.title} → $name');
        }
      }
      if (mounted && revision == side.revision) await _open(side, parent);
    } on CollaborationIssue catch (error) {
      await _managementError(error, side, revision, parent);
    } finally {
      _confirming = false;
    }
  }

  bool _canCopy(_Browser side) =>
      widget.visible &&
      !side.loading &&
      !side.virtualRoot &&
      side.issue == null &&
      side.selected.isNotEmpty &&
      (side.remote ? _canDownload : _canUpload && _localReady);

  bool _canPaste(_Browser side) =>
      widget.visible &&
      _remote.listed &&
      !side.loading &&
      !side.virtualRoot &&
      side.issue == null &&
      (side.remote ? _canUpload : _canDownload && _localReady);

  void _copy(_Browser source) {
    if (_confirming || !_canCopy(source)) return;
    // Keep viewer-relative names in this tab only. The system clipboard never
    // receives a text path or a reference to a remote file.
    final selection = _selection(source, source.selected);
    _copied = (
      selection: selection,
      sequence: LocalClipboardMedia.sequence().onError((error, _) {
        if (mounted && _copied?.selection == selection) {
          _copied = null;
          _notice('无法读取剪贴板状态，请重新复制后再试。');
        }
        return null;
      }),
    );
    source.tableFocus.requestFocus();
    _notice(
      '已复制 ${source.selected.length} 个项目，请在${source.remote ? '本机' : '远端'}目录粘贴。',
    );
  }

  Future<void> _paste(_Browser destination) async {
    if (_confirming || _readingClipboard || !_canPaste(destination)) return;
    destination.tableFocus.requestFocus();
    final epoch = _tabEpoch;
    final revision = destination.revision;
    var expected = _copied;
    bool current() =>
        mounted &&
        epoch == _tabEpoch &&
        revision == destination.revision &&
        expected == _copied &&
        ModalRoute.isCurrentOf(context) != false &&
        _canPaste(destination);

    final _Selection selection;
    int? systemSequence;
    _readingClipboard = true;
    try {
      if (expected case final copied?) {
        final sequence = await copied.sequence;
        if (!current()) return;
        final latest = await LocalClipboardMedia.sequence();
        if (!current()) return;
        if (sequence != latest) expected = _copied = null;
      }
      if (expected case final copied?) {
        selection = copied.selection;
        final source = selection.remote ? _remote : _local;
        if (source == destination) {
          _notice('请在另一侧的目录粘贴。');
          return;
        }
        if (source.revision != selection.revision) {
          _notice('源目录已更新，请重新复制。');
          return;
        }
      } else {
        if (!destination.remote) {
          _notice('请先在远端复制文件或文件夹。');
          return;
        }
        systemSequence = await LocalClipboardMedia.sequence();
        if (!current()) return;
        final files = await LocalClipboardMedia.readFiles();
        if (!current()) return;
        if (files.isEmpty) {
          _notice('剪贴板中没有可粘贴的文件或文件夹。');
          return;
        }
        selection = _Selection.files(files);
      }
    } on CollaborationIssue catch (error) {
      if (current()) _notice(error.message);
      return;
    } catch (_) {
      if (current()) _notice('无法读取剪贴板中的文件，请重新复制后再试。');
      return;
    } finally {
      _readingClipboard = false;
    }
    await _send(
      selection,
      destination,
      confirmPaste: selection.localFiles != null,
      systemSequence: systemSequence,
    );
  }

  KeyEventResult _fileShortcut(_Browser side, KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    if (event is! KeyDownEvent ||
        event.synthesized ||
        keys.isAltPressed ||
        keys.isShiftPressed ||
        keys.isControlPressed == keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.keyC:
        _copy(side);
      case LogicalKeyboardKey.keyV:
        unawaited(_paste(side));
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Future<Set<String>?> _detectConflict(
    _Browser destination,
    List<String> names,
  ) async {
    if (destination.cursor == null) {
      final existing = destination.entries.map((item) => item.name).toSet();
      return names.where(existing.contains).toSet();
    }
    final response = await widget.native.request(_viewer, {
      'operation': 'target_conflicts',
      'remote': destination.remote,
      'path': destination.path,
      'items': names,
    });
    final indices = response['ok'];
    if (indices == null) return null; // Older peers cannot stat a selection.
    if (indices is! List ||
        indices.any((i) => i is! int || i < 0 || i >= names.length)) {
      throw const CollaborationIssue('invalid');
    }
    return {for (final index in indices.cast<int>()) names[index]};
  }

  bool _hasTransferAccess(_Browser source, _Browser destination) =>
      _root != null &&
      _remote.listed &&
      source.issue == null &&
      destination.issue == null &&
      !source.virtualRoot &&
      !destination.virtualRoot &&
      (source.remote ? _canDownload : _canUpload);

  bool _canSend(_Browser source, _Browser destination) =>
      _hasTransferAccess(source, destination) &&
      _rootChange == null &&
      !source.loading &&
      !destination.loading;

  Future<void> _send(
    _Selection selected,
    _Browser destination, {
    bool confirmPaste = false,
    int? systemSequence,
  }) async {
    final source = selected.remote ? _remote : _local;
    final epoch = _tabEpoch;
    final revision = destination.revision;
    final files = selected.localFiles;
    bool allowed() =>
        mounted &&
        widget.visible &&
        epoch == _tabEpoch &&
        revision == destination.revision &&
        selected.remote != destination.remote &&
        (files == null
            ? source.revision == selected.revision &&
                  _canSend(source, destination)
            : _canPaste(destination));
    if (_confirming || selected.items.isEmpty || !allowed()) return;
    final maxItems = files == null
        ? TransferCenter.maxSelection
        : TransferCenter.maxFiles;
    if (selected.items.length > maxItems) {
      _notice('一次最多传输 $maxItems 项，请分批选择。');
      return;
    }
    _confirming = true;
    final path = List<String>.of(destination.path);
    try {
      final collisions = await _detectConflict(destination, selected.items);
      if (!mounted || !allowed() || ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final label = _pathText(destination);
      final policy = !confirmPaste && collisions != null && collisions.isEmpty
          ? 'keep_both'
          : await chooseTransferConflict(
              context,
              title: selected.remote ? '下载到主控端' : '上传到被控端',
              destination:
                  '${_identity(destination)} · ${label.isEmpty ? '共享目录' : label}',
              allowReplace:
                  !destination.remote || canChangeFiles(widget.capabilities),
              matches: collisions?.toList() ?? const [],
              incomplete: collisions == null,
              clipboardItems: confirmPaste ? selected.items : null,
            );
      if (policy == null || !allowed()) return;
      if (files != null) {
        if (confirmPaste) {
          final latest = await LocalClipboardMedia.sequence();
          if (!allowed()) return;
          if (latest != systemSequence) {
            _notice('剪贴板已变化，请重新粘贴。');
            return;
          }
        }
        widget.transfers.uploadPaths(
          files,
          [widget.target],
          destination: path,
          conflict: policy,
          replaceNames: collisions ?? const {},
        );
        return;
      }
      final start = selected.remote
          ? widget.transfers.downloadSelection
          : widget.transfers.uploadSelection;
      await start(
        widget.target,
        source: selected.path,
        destination: path,
        items: selected.items,
        conflict: policy,
        replaceNames: collisions ?? const {},
      );
    } on CollaborationIssue catch (error) {
      if (mounted && allowed()) {
        _notice(
          error.code == 'limit' ? '文件名、路径或项目总量超出限制，请分批选择。' : error.message,
        );
      }
    } finally {
      _confirming = false;
    }
  }

  _Selection _selection(_Browser side, Iterable<String> names) => _Selection(
    side.remote,
    side.revision,
    List.of(side.path),
    List.of(names),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      const minPaneHeight = 288.0;
      final local = _pane(_local);
      final remote = WindowFileDrop(
        enabled: _canPaste(_remote),
        identity: (_viewer, _remote.revision),
        onRejectedDrop: () => _notice('目标目录已变化，请重新拖入文件。'),
        onDrop: (paths) => _send(_Selection.files(paths), _remote),
        builder: (context, hovering) => Stack(
          fit: StackFit.expand,
          children: [
            _pane(_remote),
            if (hovering) const NdDropZone.overlay(label: '松开上传到当前文件夹'),
          ],
        ),
      );
      if (bounds.maxWidth >= 720) {
        final height = bounds.hasBoundedHeight
            ? math.max(minPaneHeight, bounds.maxHeight)
            : 420.0;
        final panes = SizedBox(
          height: height,
          child: Row(
            spacing: NdSpace.md,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: local),
              Expanded(child: remote),
            ],
          ),
        );
        return height > bounds.maxHeight
            ? SingleChildScrollView(child: panes)
            : panes;
      }
      final height = bounds.hasBoundedHeight
          ? math.max(minPaneHeight, bounds.maxHeight / 2)
          : minPaneHeight;
      return SingleChildScrollView(
        child: Column(
          spacing: NdSpace.md,
          children: [
            SizedBox(height: height, child: local),
            SizedBox(height: height, child: remote),
          ],
        ),
      );
    },
  );

  Widget _pane(_Browser side) {
    return DragTarget<_Selection>(
      onWillAcceptWithDetails: (details) =>
          details.data.remote != side.remote &&
          _canSend(side.remote ? _local : _remote, side),
      onAcceptWithDetails: (details) => _send(details.data, side),
      builder: (context, candidates, _) => Stack(
        fit: StackFit.expand,
        children: [
          _browser(side),
          if (candidates.isNotEmpty)
            const NdDropZone.overlay(label: '松开传输到当前文件夹'),
        ],
      ),
    );
  }

  String _identity(_Browser side) {
    final name = side.remote ? widget.target.label : widget.localName ?? '主控端';
    final code = side.remote ? widget.remoteDeviceCode : widget.localDeviceCode;
    return code == null || code.isEmpty || code == name
        ? name
        : '$name ($code)';
  }

  Widget _browser(_Browser side) {
    final palette = context.nd;
    final target = side.remote ? _local : _remote;
    final enabled = _canSend(side, target);
    final selectable = !side.virtualRoot && (side.remote || _root != null);
    final entries = side.filtered;
    final role = side.remote ? '远端计算机' : '本地计算机';
    final identity = _identity(side);
    if (side.remote && !_canBrowse) {
      return const Center(
        child: NdEmptyState(glyph: NdGlyph.folder, title: '尚未获得文件访问权限'),
      );
    }
    return NdCard(
      active: side.tableFocus.hasFocus,
      padding: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _bar(
            child: Row(
              spacing: NdSpace.sm,
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: side.remote ? palette.accentSoft : palette.bgSubtle,
                    borderRadius: BorderRadius.circular(NdRadius.md),
                    border: side.remote
                        ? null
                        : Border.all(color: palette.border),
                  ),
                  alignment: Alignment.center,
                  child: NdIcon(
                    NdGlyph.desktop,
                    color: side.remote
                        ? palette.accentText
                        : palette.textSecondary,
                    size: NdSpace.lg,
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Tooltip(
                        message: identity,
                        child: Text(
                          identity,
                          style: NdTextStyle.heading,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        role,
                        style: NdTextStyle.caption.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                if (side.remote && side.listed)
                  FileAccessBadge(widget.capabilities, scope: side.scope),
              ],
            ),
          ),
          _bar(
            fill: true,
            child: Row(
              spacing: NdSpace.xs,
              children: [
                _navButton(
                  NdGlyph.back,
                  '后退',
                  side.history.isNotEmpty ? () => _goBack(side) : null,
                ),
                _navButton(
                  NdGlyph.up,
                  '上一级',
                  side.path.isNotEmpty ||
                          !side.remote && !side.computer && _root != null
                      ? () => _goUp(side)
                      : null,
                ),
                Expanded(child: _pathBar(side)),
                _navButton(
                  NdGlyph.refresh,
                  '刷新',
                  !side.remote && side.computer
                      ? _refreshLocations
                      : side.remote || _root != null
                      ? () => _open(side, side.path)
                      : side.issue != null
                      ? _downloadRoot
                      : null,
                ),
              ],
            ),
          ),
          Stack(
            children: [
              _bar(child: _toolbar(side, target, enabled)),
              if (side.showProgress)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 2 * NexDeskPalette.line,
                  child: IgnorePointer(
                    child: NdProgress(
                      key: ValueKey('file-directory-progress-${side.remote}'),
                      label: '正在加载目录',
                    ),
                  ),
                ),
            ],
          ),
          if (side.issue case final issue?)
            Padding(
              padding: const EdgeInsets.all(NdSpace.sm),
              child: Text(
                issue,
                style: NdTextStyle.caption.copyWith(color: palette.dangerText),
              ),
            ),
          // Scope file shortcuts to the listing, outside path and search fields.
          Expanded(
            child: Focus(
              focusNode: side.tableFocus,
              onFocusChange: (_) => setState(() {}),
              onKeyEvent: (_, event) => _fileShortcut(side, event),
              child: Listener(
                key: ValueKey('file-table-${side.remote}'),
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) => side.tableFocus.requestFocus(),
                child: _fileTable(side, entries, selectable, enabled),
              ),
            ),
          ),
          _bar(
            fill: true,
            bottom: true,
            child: Row(
              spacing: NdSpace.xs,
              children: [
                Expanded(
                  child: Tooltip(
                    message: side.remote && !_canUpload
                        ? '只读，无法上传或修改文件'
                        : '可按 Shift 连续选择',
                    child: Text(
                      side.virtualRoot
                          ? '请先打开磁盘或文件夹'
                          : '已选 ${side.selected.length} 个对象（可按 Shift 多选）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyle.caption
                          .merge(NdTextStyle.tnum)
                          .copyWith(color: palette.textSecondary),
                    ),
                  ),
                ),
                NdCheckbox(
                  key: ValueKey('file-hidden-${side.remote}'),
                  label: '显示隐藏文件',
                  value: side.showHidden,
                  onChanged: (value) => setState(() {
                    side.showHidden = value;
                    if (!value) {
                      side.selected.removeWhere((name) => name.startsWith('.'));
                    }
                  }),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _bar({required Widget child, bool fill = false, bool bottom = false}) {
    final p = context.nd;
    final line = BorderSide(color: p.border);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.sm,
        vertical: NdSpace.xs,
      ),
      decoration: BoxDecoration(
        color: fill ? p.bgSubtle : p.bgCard,
        border: Border(
          top: bottom ? line : BorderSide.none,
          bottom: bottom ? BorderSide.none : line,
        ),
      ),
      child: child,
    );
  }

  Widget _navButton(NdGlyph glyph, String label, VoidCallback? onPressed) =>
      NdIconButton(
        glyph: glyph,
        size: NdButtonSize.sm,
        tooltip: label,
        onPressed: onPressed,
      );

  Widget _pathBar(_Browser side) {
    final computerRoot = !side.remote || side.fullSystem;
    final mounts = computerRoot ? side.mounts.values : const <_Entry>[];
    final VoidCallback goRoot = side.remote
        ? () => _open(side, const [], remember: true)
        : _showComputer;
    NdPathChoice choice(_Entry entry) =>
        NdPathChoice(entry.title, entry.icon, () => _openEntry(side, entry));
    return NdPathBar(
      key: ValueKey('file-path-${side.remote}'),
      path: _pathText(side),
      rootLabel: computerRoot ? '此电脑' : '共享目录',
      rootKind: computerRoot ? NdFileKind.desktop : NdFileKind.folder,
      onRoot: goRoot,
      onSubmitted: (text) => unawaited(_submitPath(side, text)),
      volumes: mounts
          .where((entry) => entry.icon == NdFileKind.drive)
          .map(choice)
          .toList(),
      shortcuts: computerRoot
          ? mounts
                .where((entry) => entry.icon != NdFileKind.drive)
                .map(choice)
                .toList()
          : [NdPathChoice('共享目录', NdFileKind.folder, goRoot)],
      onBrowse: side.remote ? null : _browseLocal,
    );
  }

  String _pathText(_Browser side, [List<String>? parts]) {
    if (side.remote) {
      return formatRemoteFilePath(
        parts ?? side.path,
        fullSystem: side.fullSystem,
        mounts: side.mountLabels,
        mountPaths: side.mountPaths,
      );
    }
    final root = _root;
    return root == null || side.computer
        ? ''
        : formatLocalFilePath(root, parts ?? side.path);
  }

  void _openEntry(_Browser side, _Entry entry) {
    if (entry.localPath case final path?) {
      unawaited(_setRoot(path, remember: true, toastFailure: true));
    } else {
      final parent = entry.mountKind != null ? const <String>[] : side.path;
      unawaited(
        _open(
          side,
          [...parent, entry.name],
          remember: true,
          toastFailure: entry.mountKind != null,
        ),
      );
    }
  }

  Widget _toolbar(_Browser side, _Browser target, bool enabled) {
    final canCreate = _canCreate(side);
    final create = NdIconButton(
      key: ValueKey('file-create-${side.remote}'),
      glyph: NdGlyph.folderPlus,
      size: NdButtonSize.sm,
      tooltip: side.virtualRoot
          ? '请先打开磁盘或目录'
          : side.remote && !_canUpload
          ? '新建文件夹（需要写入权限）'
          : '新建文件夹',
      onPressed: canCreate ? () => _newFolder(side) : null,
    );
    final modifier = Theme.of(context).platform == TargetPlatform.macOS
        ? '⌘'
        : 'Ctrl+';
    final copy = NdIconButton(
      key: ValueKey('file-copy-${side.remote}'),
      glyph: NdGlyph.copy,
      size: NdButtonSize.sm,
      tooltip: '复制所选项目（${modifier}C）',
      onPressed: _canCopy(side) ? () => _copy(side) : null,
    );
    final paste = NdIconButton(
      key: ValueKey('file-paste-${side.remote}'),
      glyph: NdGlyph.paste,
      size: NdButtonSize.sm,
      tooltip: '粘贴到${side.remote ? '远端' : '本机'}当前目录（${modifier}V）',
      onPressed: _canPaste(side) ? () => _paste(side) : null,
    );
    final hasSelection = side.selected.isNotEmpty;
    final send = NdButton(
      key: ValueKey('file-send-${side.remote}'),
      size: NdButtonSize.sm,
      variant: NdButtonVariant.accent,
      keepAccentWhenDisabled: hasSelection && _hasTransferAccess(side, target),
      onPressed: enabled && hasSelection
          ? () => _send(_selection(side, side.selected), target)
          : null,
      child: Text(side.remote ? '← 发送' : '发送 →'),
    );
    final search = Expanded(child: _searchTool(side));
    return SizedBox(
      height: NdButtonSize.md.height,
      child: Row(
        spacing: NdSpace.xs,
        children: side.remote
            ? [send, search, copy, paste, create]
            : [create, copy, paste, search, send],
      ),
    );
  }

  Widget _searchTool(_Browser side) {
    final align = side.remote ? Alignment.centerRight : Alignment.centerLeft;
    void close() {
      side.searchFocus.unfocus();
      setState(() {
        side.query.clear();
        side.searchOpen = false;
      });
    }

    return Align(
      alignment: align,
      child: AnimatedSize(
        alignment: align,
        duration: NdMotion.feedback,
        curve: NdMotion.slide,
        child: side.searchOpen
            ? ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 216),
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape): close,
                  },
                  child: NdInput(
                    fieldKey: ValueKey('file-search-${side.remote}'),
                    controller: side.query,
                    focusNode: side.searchFocus,
                    hint: '搜索文件',
                    onChanged: (_) => setState(() {}),
                    suffix: NdIconButton(
                      glyph: NdGlyph.close,
                      size: NdButtonSize.sm,
                      tooltip: '关闭搜索',
                      onPressed: close,
                    ),
                  ),
                ),
              )
            : NdIconButton(
                key: ValueKey('file-search-toggle-${side.remote}'),
                glyph: NdGlyph.search,
                size: NdButtonSize.sm,
                tooltip: '搜索',
                onPressed: () {
                  setState(() => side.searchOpen = true);
                  side.searchFocus.requestFocus();
                },
              ),
      ),
    );
  }

  Widget _fileTable(
    _Browser side,
    List<_Entry> entries,
    bool selectable,
    bool enabled,
  ) => LayoutBuilder(
    builder: (context, bounds) {
      final table = Column(
        children: [
          _bar(
            fill: true,
            child: _columns(
              name: Row(
                spacing: NdSpace.xs,
                children: [
                  NdCheckbox(
                    iconOnly: true,
                    label: side.remote ? '全选远端项目' : '全选本机项目',
                    value:
                        entries.isNotEmpty &&
                        entries.every(
                          (entry) => side.selected.contains(entry.name),
                        ),
                    onChanged: !selectable || entries.isEmpty
                        ? null
                        : (value) => setState(() {
                            final names = entries.map((entry) => entry.name);
                            if (value) {
                              side.selected.addAll(names);
                            } else {
                              side.selected.removeAll(names);
                            }
                          }),
                  ),
                  Expanded(child: _sortHeader(side, _FileColumn.name)),
                ],
              ),
              size: _sortHeader(side, _FileColumn.size),
              type: _sortHeader(side, _FileColumn.type),
              modified: _sortHeader(side, _FileColumn.modified),
            ),
          ),
          Expanded(child: _entries(side, entries, selectable, enabled)),
        ],
      );
      const minWidth = 354.0;
      return bounds.maxWidth >= minWidth
          ? table
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: minWidth,
                height: bounds.maxHeight,
                child: table,
              ),
            );
    },
  );

  Widget _sortHeader(_Browser side, _FileColumn column) {
    final active = side.sort == column;
    return NdTappable(
      key: ValueKey('file-sort-${side.remote}-${column.name}'),
      selected: active,
      onPressed: () => setState(() {
        if (active) {
          side.descending = !side.descending;
        } else {
          side.sort = column;
          side.descending = false;
        }
      }),
      builder: (context, states) => SizedBox(
        height: 26,
        child: Row(
          spacing: NdSpace.xs,
          children: [
            Flexible(
              child: Text(
                column.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.tableHeader.copyWith(
                  color: active || states.contains(WidgetState.hovered)
                      ? context.nd.accentText
                      : context.nd.textSecondary,
                ),
              ),
            ),
            if (active)
              NdIcon(
                side.descending ? NdGlyph.chevronDown : NdGlyph.up,
                size: 12,
              ),
          ],
        ),
      ),
    );
  }

  Widget _columns({
    required Widget name,
    required Widget size,
    required Widget type,
    required Widget modified,
    List<Widget> actions = const [],
  }) => Row(
    spacing: NdSpace.xs,
    children: [
      Expanded(flex: 5, child: name),
      Expanded(flex: 2, child: size),
      Expanded(flex: 2, child: type),
      Expanded(
        flex: 6,
        child: Row(
          children: [
            Expanded(child: modified),
            ...actions,
          ],
        ),
      ),
    ],
  );

  Widget _entries(
    _Browser side,
    List<_Entry> entries,
    bool selectable,
    bool enabled,
  ) {
    if (entries.isEmpty && side.cursor == null) {
      return SingleChildScrollView(
        child: NdEmptyState(
          glyph: NdGlyph.folder,
          title: side.query.text.isNotEmpty ? '没有匹配的项目' : '文件夹为空',
        ),
      );
    }
    return Listener(
      onPointerSignal: (event) {
        // At the bottom a wheel event may not move the viewport, especially
        // when filtering has removed all the currently loaded rows.
        if (event is PointerScrollEvent &&
            event.scrollDelta.dy > 0 &&
            side.scroll.hasClients &&
            side.scroll.position.extentAfter == 0) {
          _prefetchAtEnd(side, side.scroll.position);
        }
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (event) {
          if (event.depth == 0 && event.metrics.axis == Axis.vertical) {
            _prefetchAtEnd(side, event.metrics);
          }
          return false;
        },
        child: ListView.builder(
          key: ValueKey('file-entries-${side.remote}'),
          controller: side.scroll,
          primary: false,
          itemCount: entries.length + (side.loadingMore ? 1 : 0),
          itemBuilder: (context, index) => index == entries.length
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: NdSpace.xs),
                  child: Text(
                    '正在加载更多…',
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    style: NdTextStyle.caption.copyWith(
                      color: context.nd.textMuted,
                    ),
                  ),
                )
              : _entry(side, entries, index, selectable, enabled),
        ),
      ),
    );
  }

  void _prefetchAtEnd(_Browser side, ScrollMetrics metrics) {
    if (metrics.extentAfter >= _scrollPrefetchDistance ||
        side.cursor == null ||
        side.loadingMore ||
        side.loading) {
      return;
    }
    final revision = side.revision;
    scheduleMicrotask(() {
      if (revision == side.revision) unawaited(_loadMore(side));
    });
  }

  void _select(_Browser side, List<_Entry> entries, int index) {
    final key = HardwareKeyboard.instance;
    final name = entries[index].name;
    final anchor = entries.indexWhere((entry) => entry.name == side.anchor);
    final append = key.isControlPressed || key.isMetaPressed;
    setState(() {
      if (key.isShiftPressed && anchor >= 0) {
        if (!append) side.selected.clear();
        side.selected.addAll(
          entries
              .getRange(math.min(index, anchor), math.max(index, anchor) + 1)
              .map((entry) => entry.name),
        );
      } else {
        if (!append) side.selected.clear();
        if (append && side.selected.contains(name)) {
          side.selected.remove(name);
        } else {
          side.selected.add(name);
        }
        side.anchor = name;
      }
    });
  }

  Widget _entry(
    _Browser side,
    List<_Entry> entries,
    int index,
    bool selectable,
    bool enabled,
  ) {
    final entry = entries[index];
    final selected = side.selected.contains(entry.name);
    void openFolder() => _openEntry(side, entry);
    final row = NdTappable(
      key: ValueKey('file-row-${side.remote}-${entry.name}'),
      selected: selected,
      onPressed: selectable
          ? () => _select(side, entries, index)
          : (entry.folder ? openFolder : null),
      onDoubleTap: entry.folder && selectable ? openFolder : null,
      onKeyEvent: entry.folder
          ? (_, event) {
              if (event is! KeyDownEvent ||
                  event.logicalKey != LogicalKeyboardKey.enter) {
                return KeyEventResult.ignored;
              }
              openFolder();
              return KeyEventResult.handled;
            }
          : null,
      builder: (context, states) {
        final palette = context.nd;
        final hovering = states.contains(WidgetState.hovered);
        final showActions = selected || hovering || side.openMenu == entry.name;
        Widget cell(String value) => Tooltip(
          message: value,
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyle.caption
                .merge(NdTextStyle.tnum)
                .copyWith(color: palette.textSecondary),
          ),
        );
        return Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: NdSpace.sm),
          decoration: BoxDecoration(
            color: selected
                ? palette.accentSoft
                : hovering
                ? palette.bgHover
                : palette.bgCard,
            border: Border.all(
              color: states.contains(WidgetState.focused)
                  ? palette.borderFocus
                  : NexDeskPalette.clear,
            ),
          ),
          child: _columns(
            name: Row(
              spacing: NdSpace.xs,
              children: [
                NdFileIcon(entry.icon, size: NdSpace.lg),
                Expanded(
                  child: Tooltip(
                    message: entry.title,
                    child: Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
            size: cell(entry.folder ? '—' : formatByteSize(entry.size)),
            type: cell(entry.type),
            modified: cell(entry.modifiedLabel),
            actions: showActions
                ? [
                    if (!side.virtualRoot)
                      _navButton(
                        side.remote ? NdGlyph.download : NdGlyph.upload,
                        side.remote ? '← 下载' : '上传 →',
                        enabled
                            ? () => _send(
                                _selection(side, [entry.name]),
                                side.remote ? _local : _remote,
                              )
                            : null,
                      ),
                    if (_canManage(side))
                      NdMenu(
                        width: 128,
                        onOpenChanged: (open) => setState(() {
                          side.openMenu = open ? entry.name : null;
                        }),
                        anchor: (menu) => _navButton(
                          NdGlyph.more,
                          '管理 ${entry.title}',
                          menu.toggle,
                        ),
                        items: [
                          NdMenuItem(
                            '重命名',
                            glyph: NdGlyph.edit,
                            onPressed: () =>
                                _manage(side, entry, deleting: false),
                          ),
                          NdMenuItem(
                            '删除',
                            glyph: NdGlyph.delete,
                            danger: true,
                            onPressed: () =>
                                _manage(side, entry, deleting: true),
                          ),
                        ],
                      ),
                  ]
                : const [],
          ),
        );
      },
    );
    return !enabled
        ? row
        : Draggable<_Selection>(
            data: _selection(side, selected ? side.selected : [entry.name]),
            feedback: NdGlassChip(
              label: selected ? '${side.selected.length} 项' : entry.name,
            ),
            child: row,
          );
  }
}

enum _FileColumn {
  name('名称'),
  size('大小'),
  type('类型'),
  modified('修改时间');

  const _FileColumn(this.label);
  final String label;
}

typedef _Location = ({String? root, List<String> path, bool computer});
typedef _DirectoryPage = ({
  FileAccessScope scope,
  bool management,
  String? next,
  List<_Entry> entries,
});

class _Browser {
  _Browser({required this.remote});
  final bool remote;
  final query = TextEditingController();
  final searchFocus = FocusNode();
  final tableFocus = FocusNode();
  final scroll = ScrollController(keepScrollOffset: false);
  final entries = <_Entry>[];
  final selected = <String>{};
  final mounts = <String, _Entry>{};
  final history = <_Location>[];
  List<String> path = const [];
  String? cursor, issue, anchor, openMenu;
  bool loading = false, descending = false, showHidden = false;
  bool loadingMore = false, showProgress = false;
  Timer? progressTimer;
  bool computer = false, searchOpen = false;
  bool listed = false;
  _FileColumn sort = _FileColumn.name;
  bool management = false;
  FileAccessScope scope = FileAccessScope.shareRoot;
  bool get fullSystem => scope == FileAccessScope.fullSystem;
  bool get virtualRoot => remote ? fullSystem && path.isEmpty : computer;
  Map<String, String> get mountLabels => {
    for (final entry in mounts.values) entry.name: entry.title,
  };
  Map<String, String> get mountPaths => {
    for (final entry in mounts.values) entry.name: ?entry.remotePath,
  };
  int revision = 0;

  List<_Entry> get filtered {
    final search = query.text.trim().toLowerCase();
    return (virtualRoot ? mounts.values : entries)
        .where(
          (entry) =>
              (showHidden || !entry.name.startsWith('.')) &&
              entry.title.toLowerCase().contains(search),
        )
        .toList()
      ..sort((a, b) {
        if (virtualRoot) {
          final drive = a.icon == NdFileKind.drive;
          if (drive != (b.icon == NdFileKind.drive)) return drive ? -1 : 1;
        }
        if (a.folder != b.folder) return a.folder ? -1 : 1;
        final name = a.title.toLowerCase().compareTo(b.title.toLowerCase());
        final order = switch (sort) {
          _FileColumn.name => name,
          _FileColumn.size => a.size.compareTo(b.size),
          _FileColumn.type => a.type.compareTo(b.type),
          _FileColumn.modified => (a.modified ?? -1).compareTo(
            b.modified ?? -1,
          ),
        };
        final result = order == 0 ? name : order;
        return descending ? -result : result;
      });
  }

  void remember(_Location previous) {
    if (history.length == 64) history.removeAt(0);
    history.add(previous);
  }

  void reset() {
    revision++;
    entries.clear();
    selected.clear();
    finishOpening();
    loadingMore = computer = listed = false;
    cursor = issue = anchor = openMenu = null;
    path = const [];
    scrollToStart();
  }

  void clearScope() {
    mounts.clear();
    history.clear();
    query.clear();
    showHidden = searchOpen = management = false;
    scope = FileAccessScope.shareRoot;
  }

  void scrollToStart() {
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void finishOpening() {
    progressTimer?.cancel();
    progressTimer = null;
    loading = showProgress = false;
  }

  void dispose() {
    progressTimer?.cancel();
    scroll.dispose();
    query.dispose();
    searchFocus.dispose();
    tableFocus.dispose();
  }
}

class _Entry {
  const _Entry(
    this.name,
    this.size,
    this.folder,
    this.label,
    this.modified, {
    this.mountKind,
    this.localPath,
    this.remotePath,
  });
  factory _Entry.fromJson(Map json, {bool mount = false, Map? mountPaths}) =>
      _Entry(
        json['name'] as String,
        json['size'] as int,
        json['kind'] == 'directory',
        json['label'] as String?,
        json['modified_secs'] as int?,
        mountKind: mount ? fileMountKind(json['name'] as String) : null,
        remotePath: mount && mountPaths?[json['name']] is String
            ? mountPaths![json['name']] as String
            : null,
      );
  final String name;
  final int size;
  final bool folder;
  final String? label, localPath, remotePath;
  final int? modified;
  final NdFileKind? mountKind;
  NdFileKind get icon =>
      mountKind ?? (folder ? NdFileKind.folder : NdFileKind.forFile(name));
  String get title => label ?? name;

  String get type {
    if (mountKind == NdFileKind.drive) return '磁盘';
    if (folder) return '文件夹';
    final dot = name.lastIndexOf('.');
    return dot <= 0 || dot + 1 == name.length
        ? '文件'
        : '${name.substring(dot + 1).toUpperCase()} 文件';
  }

  String get modifiedLabel {
    final time = modified;
    if (time == null || time < 0 || time > 8640000000000) return '—';
    final date = DateTime.fromMillisecondsSinceEpoch(time * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} ${two(date.hour)}:${two(date.minute)}';
  }
}

class _Selection {
  const _Selection(this.remote, this.revision, this.path, this.items)
    : localFiles = null;
  _Selection.files(List<String> files)
    : localFiles = List.unmodifiable(files),
      items = files.map(fileName).toList(),
      remote = false,
      revision = null,
      path = const [];
  final List<String>? localFiles;
  final bool remote;
  final int? revision;
  final List<String> path, items;
}

class _FolderDialog extends StatefulWidget {
  const _FolderDialog({this.originalName});
  final String? originalName;

  @override
  State<_FolderDialog> createState() => _FolderDialogState();
}

class _FolderDialogState extends State<_FolderDialog> {
  late final _name = TextEditingController(text: widget.originalName);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  bool get _valid {
    final name = _name.text.trim();
    return name.isNotEmpty &&
        name != widget.originalName &&
        name != '.' &&
        !name.endsWith('.') &&
        !RegExp(r'[<>:"/\\|?*]').hasMatch(name);
  }

  void _submit() {
    if (_valid) Navigator.pop(context, _name.text.trim());
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: widget.originalName == null ? '新建文件夹' : '重命名',
    width: NdModal.sm,
    actions: [
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: _valid ? _submit : null,
        child: Text(widget.originalName == null ? '创建' : '保存名称'),
      ),
    ],
    child: NdInput(
      controller: _name,
      label: widget.originalName == null ? '文件夹名称' : '新名称',
      autofocus: true,
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => _submit(),
    ),
  );
}
