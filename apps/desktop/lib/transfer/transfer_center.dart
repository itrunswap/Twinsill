import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart'
    show ValueListenable, listEquals, mapEquals;
import 'package:flutter/widgets.dart';

import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';

typedef TransferTarget = ({int viewer, String label});

/// A verified host key and the authority that authenticated it. A device
/// number, label or LAN address by itself may be reassigned.
typedef RemoteFilePeer = ({String identity, String? origin});
typedef TransferRequest = Future<Map<String, Object?>> Function(
  int viewer,
  Map<String, Object?> request,
);
typedef TransferInspect = Map<String, Object?> Function(int viewer);

String fileName(String path) =>
    path.split(RegExp(r'[/\\]')).where((part) => part.isNotEmpty).lastOrNull ??
    path;

/// A single drop or paste can create multiple native tasks. Keep its identity
/// local to the viewer, never infer membership from neighboring task IDs.
final class QuickTransferBatch {
  QuickTransferBatch._(this.authorized, {this.temporary = false});
  final bool Function() authorized;
  final bool temporary;
  bool dismissed = false;
}

final class TransferTask {
  TransferTask._(
    this.target,
    this._epoch,
    this._name, {
    this.uploadPath,
    this.destination = const [],
    this.conflict = 'keep_both',
    this.quickBatch,
  });

  final TransferTarget target;
  final int _epoch;
  String _name;
  String get name => _name;
  final String? uploadPath;
  final List<String> destination;
  final String conflict;
  QuickTransferBatch? quickBatch;
  int itemCount = 1;
  String phase = 'queued';
  String? error;
  String? localDirectory;
  int bytes = 0, size = 0;
  int skipped = 0, omitted = 0, verifiedFiles = 0;
  int elapsedSeconds = 0;
  String direction = 'upload';
  bool canceling = false;
  bool commitUnconfirmed = false;
  int? _nativeId;
  int? _retryFrom;
  int _missing = 0;
  Duration? _sampledAt;
  double bytesPerSecond = 0;

  bool get finished => phase == 'complete' || phase == 'skipped';
  bool get retryable => phase == 'failed' || phase == 'canceled';
  bool get terminal => finished || retryable;
  bool get verified =>
      phase == 'complete' && skipped == 0 && omitted == 0 && verifiedFiles > 0;
  static String exclusions(int skipped, int omitted) => [
    if (skipped > 0) '跳过 $skipped 项',
    if (omitted > 0) '遗漏 $omitted 项',
  ].join('，');

  String completionLabel({bool showChecksum = false}) {
    if (phase == 'skipped') return '已跳过';
    if (skipped > 0 || omitted > 0) {
      return '已完成（${exclusions(skipped, omitted)}）';
    }
    if (!verified) return '已完成';
    return showChecksum ? '已完成 · SHA-256 已校验' : '传输成功';
  }

  bool get downloading => direction == 'download';
  bool get needsReview => phase == 'failed' && commitUnconfirmed;
  String get reviewHint =>
      downloading ? '落盘结果未确认，请核对本地目录后再重试。' : '提交结果未确认，请核对远端目录后再重试。';
  String get retryLabel => needsReview ? '核对后重试' : '断点重试';
  int? get etaSeconds => phase == 'transferring' && bytesPerSecond >= 1
      ? ((size - bytes).clamp(0, size) / bytesPerSecond).ceil()
      : null;

  void _sample(String nextPhase, int nextBytes, Duration now) {
    final previous = _sampledAt;
    if (phase != 'transferring' ||
        nextPhase != 'transferring' ||
        nextBytes < bytes ||
        previous == null) {
      bytesPerSecond = 0;
    } else if (now > previous) {
      final seconds =
          (now - previous).inMicroseconds / Duration.microsecondsPerSecond;
      final rate = (nextBytes - bytes) / seconds;
      final weight = 1 - math.exp(-seconds);
      bytesPerSecond = bytesPerSecond == 0
          ? rate
          : bytesPerSecond + weight * (rate - bytesPerSecond);
    }
    phase = nextPhase;
    bytes = nextBytes;
    _sampledAt = now;
  }
}

/// The workspace polls the native tasks for every window in the process.
/// Remote windows subscribe to their viewers over isolate ports.
final class TransferCenter extends ChangeNotifier {
  TransferCenter(NativeDesktop? desktop, {bool workspace = false})
    : this._(
        desktop?.collaboration?.request,
        desktop?.collaboration?.inspect,
        revision: desktop?.infoRevision,
        readDownloadRoot: desktop == null
            ? null
            : () async {
                final config = await desktop.local({
                  'operation': 'desktop_preferences',
                });
                return config is Map
                    ? config['download_root'] as String?
                    : null;
              },
        downloadRootChanges: desktop?.downloadRootChanges(),
        workspace: workspace,
      );

  TransferCenter.withTransport(
    TransferRequest request,
    TransferInspect inspect, {
    int? Function(int)? revision,
    Duration Function()? elapsed,
    bool? workspace,
  }) : this._(
         request,
         inspect,
         revision: revision,
         elapsed: elapsed,
         workspace: workspace,
       );

  TransferCenter._(
    this._request,
    this._inspect, {
    this._revision,
    Duration Function()? elapsed,
    this._readDownloadRoot,
    Stream<String>? downloadRootChanges,
    bool? workspace,
  }) : _clock = elapsed ?? _monotonicClock() {
    _rootEvents = downloadRootChanges?.listen(setDownloadRoot);
    if (available && workspace != null) _connectWindows(workspace);
  }

  static const maxFiles = 32;
  static const maxSelection = 128;
  static const _commandBytes = 12 * 1024;
  static const maxJobs = 128;
  static const parallelSends = 3;
  // Mirrors nexdesk_files::MAX_TRANSFER_TASKS, including parked transfers.
  static const _maxNativeTasks = 12;
  static const pollInterval = Duration(milliseconds: 350);
  static const _windowPortName = 'dev.nexdesk.transfer_center';
  final TransferRequest? _request;
  final TransferInspect? _inspect;
  final int? Function(int)? _revision;
  final _revisions = <int, int>{};
  final _confirmMissing = <int, Map<String, Object?>>{};
  final Duration Function() _clock;
  final Future<String?> Function()? _readDownloadRoot;
  late final StreamSubscription<String>? _rootEvents;
  final _downloadRoot = ValueNotifier<String?>(null);
  final _activeCount = ValueNotifier(0);
  int _rootRevision = 0;
  final _owners = <Object, Map<int, TransferTarget>>{};
  final _sessions = <int, TransferTarget>{};
  final _sessionEpoch = <int, int>{};
  final _localRoots = <int, String>{};
  // The workspace outlives individual file windows. Keep navigation hints
  // here only, never file listings, approvals or persisted device metadata.
  final _recentDirectories =
      <RemoteFilePeer, ({Duration time, List<String> path})>{};
  final _tasks = <TransferTask>[];
  final _hidden = <(int, int)>{};
  ReceivePort? _windowPort;
  SendPort? _workspace;
  Timer? _timer;
  bool _disposed = false;

  ValueListenable<String?> get downloadRoot => _downloadRoot;
  bool get available => _request != null;
  Iterable<TransferTask> get tasks => _tasks;
  Iterable<TransferTask> tasksFor(int viewer) =>
      _tasks.where((task) => task.target.viewer == viewer);
  String? localRoot(int viewer) => _localRoots[viewer];
  bool tracks(int viewer) => _sessions.containsKey(viewer);
  int _epoch(int viewer) => _sessionEpoch[viewer] ?? 0;
  bool _current(int viewer, int epoch) =>
      !_disposed && tracks(viewer) && _epoch(viewer) == epoch;
  int get activeCount => _activeCount.value;
  int get _activeUploads =>
      _tasks.where((task) => !task.terminal && task.uploadPath != null).length;
  ValueListenable<int> get activeCountChanges => _activeCount;
  double get uploadBytesPerSecond => _rate(downloading: false);
  double get downloadBytesPerSecond => _rate(downloading: true);
  double _rate({required bool downloading}) => _tasks
      .where(
        (task) =>
            task.downloading == downloading && task.phase == 'transferring',
      )
      .fold(0, (rate, task) => rate + task.bytesPerSecond);

  void setDownloadRoot(String path) {
    if (_disposed) return;
    _rootRevision++;
    _downloadRoot.value = path;
  }

  Future<void> refreshDownloadRoot() async {
    final revision = _rootRevision;
    try {
      final path = await _readDownloadRoot?.call();
      if (!_disposed && revision == _rootRevision && path != null) {
        setDownloadRoot(path);
      }
    } on Exception {
      // A temporarily unavailable settings store leaves the existing root.
    } on StateError {
      // Older native builds can lack the local preferences operation.
    }
  }

  void _connectWindows(bool workspace) {
    _workspace = IsolateNameServer.lookupPortByName(_windowPortName);
    if (_workspace == null && !workspace) return;
    final port = ReceivePort();
    if (_workspace == null &&
        !IsolateNameServer.registerPortWithName(
          port.sendPort,
          _windowPortName,
        )) {
      port.close();
      return;
    }
    _windowPort = port;
    port.listen((message) {
      if (_workspace != null) {
        if (message is Map) _applySnapshots(message);
      } else if (message case [final SendPort sender, final List viewers]) {
        setSessions(sender, [
          for (final viewer in viewers)
            if (viewer case [final int id, final String label])
              (viewer: id, label: label),
        ]);
      } else if (message
          case [
            final SendPort sender,
            final int viewer,
            final String identity,
            final String? origin,
            final value,
          ]
          when _owners[sender]?.containsKey(viewer) == true) {
        final peer = (identity: identity, origin: origin);
        if (value is SendPort) {
          value.send(_recentDirectory(peer));
        } else if (value is List && value.every((part) => part is String)) {
          rememberRemoteDirectory(viewer, peer, value.cast<String>());
        }
      }
    });
  }

  List<String>? _recentDirectory(RemoteFilePeer peer) {
    final now = _clock();
    _recentDirectories.removeWhere(
      (_, item) => now - item.time >= const Duration(minutes: 30),
    );
    return _recentDirectories[peer]?.path;
  }

  /// Only called after the peer returned an authorized system mount list.
  /// The browser must list the remembered directory again before using it.
  Future<List<String>?> lastRemoteDirectory(
    int viewer,
    RemoteFilePeer peer,
  ) async {
    if (_disposed || !tracks(viewer) || peer.identity.isEmpty) return null;
    final workspace = _workspace;
    if (workspace == null) return _recentDirectory(peer);
    final epoch = _epoch(viewer);
    final reply = ReceivePort();
    try {
      workspace.send([
        _windowPort!.sendPort,
        viewer,
        peer.identity,
        peer.origin,
        reply.sendPort,
      ]);
      final value = await reply.first.timeout(
        const Duration(milliseconds: 250),
        onTimeout: () => null,
      );
      if (!_current(viewer, epoch) || value is! List) return null;
      return List<String>.unmodifiable(value);
    } finally {
      reply.close();
    }
  }

  void rememberRemoteDirectory(
    int viewer,
    RemoteFilePeer peer,
    List<String> path,
  ) {
    if (_disposed || !tracks(viewer) || peer.identity.isEmpty) return;
    if (_workspace case final workspace?) {
      workspace.send([
        _windowPort!.sendPort,
        viewer,
        peer.identity,
        peer.origin,
        path,
      ]);
      return;
    }
    _recentDirectories.remove(peer);
    if (path.isEmpty) return;
    if (_recentDirectories.length >= 32) {
      _recentDirectories.remove(_recentDirectories.keys.first);
    }
    _recentDirectories[peer] = (time: _clock(), path: List.unmodifiable(path));
  }

  void setSessions(Object owner, Iterable<TransferTarget> targets) {
    if (_disposed || !available) return;
    final next = {for (final target in targets) target.viewer: target};
    if (mapEquals(_owners[owner] ?? const {}, next)) return;
    if (next.isEmpty) {
      _owners.remove(owner);
    } else {
      _owners[owner] = next;
    }
    // A new subscriber also needs the current snapshot for existing viewers.
    _revisions.clear();
    _confirmMissing.clear();
    final previous = Map.of(_sessions);
    _sessions
      ..clear()
      ..addEntries(_owners.values.expand((targets) => targets.entries));
    for (final viewer in previous.keys) {
      if (_sessions[viewer] == previous[viewer]) continue;
      _sessionEpoch[viewer] = _epoch(viewer) + 1;
      _localRoots.remove(viewer);
      _hidden.removeWhere((key) => key.$1 == viewer);
    }
    for (final task in _tasks) {
      if (!_current(task.target.viewer, task._epoch) && !task.terminal) {
        _fail(task, 'disconnected');
      }
    }
    if (_workspace case final workspace?) {
      workspace.send([
        _windowPort!.sendPort,
        [
          for (final target in _sessions.values) [target.viewer, target.label],
        ],
      ]);
      _advance();
      return;
    }
    if (_sessions.isEmpty) {
      _timer?.cancel();
      _timer = null;
    } else {
      _timer ??= Timer.periodic(pollInterval, (_) => _poll());
    }
    _poll();
  }

  void _poll() {
    final snapshots = <int, Map<String, Object?>>{};
    for (final target in _sessions.values) {
      final revision = _revision?.call(target.viewer);
      final confirmation = _confirmMissing.remove(target.viewer);
      if (revision != null && _revisions[target.viewer] == revision) {
        // A disappearing job needs two observations. A stable revision
        // confirms the last snapshot without another FFI allocation.
        if (confirmation != null) snapshots[target.viewer] = confirmation;
        continue;
      }
      final info = _inspect!(target.viewer);
      if (revision != null && info.isNotEmpty) {
        _revisions[target.viewer] = revision;
      }
      snapshots[target.viewer] = {
        'tasks': info['tasks'],
        'local_root': info['local_root'],
      };
    }
    if (snapshots.isEmpty && _sessions.isNotEmpty) return;
    for (final MapEntry(key: owner, value: targets) in _owners.entries) {
      if (owner is SendPort && targets.keys.any(snapshots.containsKey)) {
        owner.send({
          for (final viewer in targets.keys)
            if (snapshots.containsKey(viewer)) viewer: snapshots[viewer],
        });
      }
    }
    _applySnapshots(snapshots);
  }

  void _applySnapshots(Map snapshots) {
    final now = _clock();
    for (final target in _sessions.values) {
      final snapshot = snapshots[target.viewer];
      if (snapshot is! Map) continue;
      if (snapshot['local_root'] case final String root) {
        _localRoots[target.viewer] = root;
      }
      if (snapshot['tasks'] case final List rows) {
        final seen = <int>{};
        for (final row in rows.whereType<Map>()) {
          final id = row['id'];
          if (id is! int ||
              !seen.add(id) ||
              _hidden.contains((target.viewer, id))) {
            continue;
          }
          final task =
              _find(target.viewer, id) ??
              _insert(target, id, row['label'] as String? ?? '');
          if (row['label'] case final String label when label.isNotEmpty) {
            task._name = label;
          }
          task
            ..direction = row['direction'] as String? ?? task.direction
            ..localDirectory = row['local_directory'] as String?
            ..error = row['error'] as String?
            ..commitUnconfirmed = row['commit_unconfirmed'] == true
            ..size = row['size'] as int? ?? 0
            ..skipped = row['skipped'] as int? ?? 0
            ..omitted = row['omitted'] as int? ?? 0
            ..verifiedFiles = row['verified_files'] as int? ?? 0
            ..elapsedSeconds = row['elapsed_secs'] as int? ?? 0
            .._missing = 0
            .._sample(
              row['phase'] as String? ?? 'failed',
              row['bytes'] as int? ?? 0,
              now,
            );
          if (task.terminal) task.canceling = false;
        }
        _tasks.removeWhere(
          (task) =>
              task.target.viewer == target.viewer &&
              task._epoch == _epoch(target.viewer) &&
              task.terminal &&
              !task.needsReview &&
              task._missing < 2 &&
              task._nativeId != null &&
              !seen.contains(task._nativeId),
        );
        for (final task in tasksFor(target.viewer)) {
          if (task._nativeId case final id?
              when !task.terminal && !seen.contains(id)) {
            if (++task._missing >= 2) {
              _fail(task, 'disconnected');
            } else if (_revisions.containsKey(target.viewer)) {
              _confirmMissing[target.viewer] = snapshot.cast<String, Object?>();
            }
          }
        }
        _hidden.removeWhere(
          (key) => key.$1 == target.viewer && !seen.contains(key.$2),
        );
      }
    }
    _advance();
  }

  TransferTask? _find(int viewer, int id) => tasksFor(viewer)
      .where((task) => task._epoch == _epoch(viewer) && task._nativeId == id)
      .firstOrNull;

  TransferTask _insert(TransferTarget target, int id, String name) {
    final task = TransferTask._(target, _epoch(target.viewer), name)
      .._nativeId = id;
    _tasks.add(task);
    return task;
  }

  bool _uploadPending(int viewer, String file, List<String> folder) =>
      tasksFor(viewer).any(
        (task) =>
            !task.terminal &&
            task.uploadPath == file &&
            listEquals(task.destination, folder) &&
            task.quickBatch?.authorized() != false,
      );

  // A null viewer needs a dedicated consent and cannot share any prior job.
  // This is an estimate only. uploadPaths validates the final batch atomically.
  ({int added, int available}) planUploads(
    Iterable<String> paths,
    Iterable<int?> viewers,
  ) {
    final files = paths.toSet();
    final seen = <int>{};
    final available = maxJobs - _activeUploads;
    var added = 0;
    if (files.isEmpty) return (added: 0, available: available);
    for (final viewer in viewers) {
      if (viewer == null) {
        added += files.length;
      } else if (seen.add(viewer)) {
        added += files
            .where((file) => !_uploadPending(viewer, file, const []))
            .length;
      }
    }
    return (added: added, available: available);
  }

  void uploadPaths(
    Iterable<String> paths,
    Iterable<TransferTarget> targets, {
    List<String> destination = const [],
    String conflict = 'keep_both',
    Map<int, bool Function()> quickGuards = const {},
    // The file center explicitly chooses one policy for the entire batch.
    // A pane confirmation instead supplies the exact destinations shown.
    Set<String>? replaceNames,
    bool Function()? authorized,
  }) {
    final files = paths.toSet();
    final folder = List<String>.unmodifiable(destination);
    final peers = {for (final target in targets) target.viewer: target};
    if (files.isEmpty || peers.isEmpty || !available) return;
    if (files.length > maxFiles) throw const CollaborationIssue('limit');
    if (!peers.keys.every(tracks)) {
      throw const CollaborationIssue('disconnected');
    }
    if (authorized != null && !authorized()) {
      throw const CollaborationIssue('denied');
    }
    final batch = authorized == null ? null : QuickTransferBatch._(authorized);
    final quick = {
      for (final entry in quickGuards.entries)
        entry.key: QuickTransferBatch._(entry.value),
    };
    if (quick.isNotEmpty && conflict != 'keep_both' ||
        quick.values.any((batch) => !batch.authorized())) {
      throw const CollaborationIssue('denied');
    }
    final added = [
      for (final target in peers.values)
        for (final file in files)
          if (!_uploadPending(target.viewer, file, folder))
            TransferTask._(
              target,
              _epoch(target.viewer),
              fileName(file),
              uploadPath: file,
              quickBatch: quick[target.viewer] ?? batch,
              destination: folder,
              conflict:
                  conflict == 'replace' &&
                      replaceNames != null &&
                      !replaceNames.contains(fileName(file))
                  ? 'keep_both'
                  : conflict,
            ),
    ];
    if (_activeUploads + added.length > maxJobs) {
      throw const CollaborationIssue('limit');
    }
    for (final task in added) {
      _checkSize(_uploadCommand(task));
    }
    _tasks.addAll(added);
    _advance();
  }

  Future<void> uploadSelection(
    TransferTarget target, {
    required List<String> source,
    required List<String> destination,
    required List<String> items,
    required String conflict,
    Set<String> replaceNames = const {},
  }) => _selection(
    target,
    'upload',
    source,
    destination,
    items,
    conflict,
    replaceNames,
  );

  Future<void> downloadSelection(
    TransferTarget target, {
    required List<String> source,
    required List<String> destination,
    required List<String> items,
    required String conflict,
    Set<String> replaceNames = const {},
    bool Function()? authorized,
  }) => _selection(
    target,
    'download',
    source,
    destination,
    items,
    conflict,
    replaceNames,
    authorized: authorized,
  );

  static void _checkSize(Map<String, Object?> command) {
    if (utf8.encode(jsonEncode(command)).length > _commandBytes) {
      throw const CollaborationIssue('limit');
    }
  }

  static Map<String, Object?> _uploadCommand(TransferTask task) => {
    'operation': 'upload_path',
    'path': task.uploadPath,
    if (task.destination.isNotEmpty) 'destination': task.destination,
    if (task.conflict != 'keep_both') 'conflict': task.conflict,
  };

  /// A native paste needs the exact submitted job, including when polling
  /// has already observed it while the submit future was pending.
  Future<TransferTask?> stageSelection(
    TransferTarget target, {
    required List<String> source,
    required List<String> items,
    required String stage,
    required bool Function() authorized,
    bool temporary = false,
  }) => _selection(
    target,
    'download',
    source,
    const [],
    items,
    'keep_both',
    const {},
    stage: stage,
    authorized: authorized,
    temporary: temporary,
  );

  Future<TransferTask?> _selection(
    TransferTarget target,
    String direction,
    List<String> source,
    List<String> destination,
    List<String> items,
    String conflict,
    Set<String> replaceNames, {
    String? stage,
    bool Function()? authorized,
    bool temporary = false,
  }) async {
    if (items.length > maxSelection) throw const CollaborationIssue('limit');
    if (items.isEmpty) throw const CollaborationIssue('invalid');
    final epoch = _epoch(target.viewer);
    final command = {
      'operation': 'transfer',
      'stage': ?stage,
      'transfer': {
        'direction': direction,
        'source': source,
        'destination': destination,
        'items': items,
        'conflict': conflict,
        if (conflict == 'replace')
          'replace_indices': [
            for (var i = 0; i < items.length; i++)
              if (replaceNames.contains(items[i])) i,
          ],
      },
    };
    _checkSize(command);
    if (authorized != null && !authorized()) {
      throw const CollaborationIssue('denied');
    }
    final id = await _submit(target.viewer, command);
    if (!_current(target.viewer, epoch) ||
        _hidden.contains((target.viewer, id))) {
      return null;
    }
    final task = _find(target.viewer, id) ?? _insert(target, id, items.first);
    task
      ..direction = direction
      ..itemCount = items.length;
    if (authorized != null) {
      task.quickBatch = QuickTransferBatch._(authorized, temporary: temporary);
    }
    _advance();
    return task;
  }

  Future<String?> createRemoteDirectory(
    int viewer,
    List<String> path, {
    String conflict = 'keep_both',
  }) => _createDirectory(viewer, path, remote: true, conflict: conflict);

  Future<String?> createLocalDirectory(int viewer, List<String> path) =>
      _createDirectory(viewer, path, remote: false, conflict: 'skip');

  Future<void> renameRemote(
    int viewer,
    List<String> from,
    List<String> to,
  ) async {
    final result = await _send(viewer, {
      'operation': 'rename_remote',
      'from': from,
      'to': to,
    });
    if (!result.containsKey('ok')) throw const CollaborationIssue('invalid');
  }

  Future<void> deleteRemote(int viewer, List<String> path) async {
    final result = await _send(viewer, {
      'operation': 'delete_remote',
      'path': path,
    });
    if (!result.containsKey('ok')) throw const CollaborationIssue('invalid');
  }

  Future<String?> _createDirectory(
    int viewer,
    List<String> path, {
    required bool remote,
    required String conflict,
  }) async {
    final response = await _send(viewer, {
      'operation': 'directory',
      if (!remote) 'remote': false,
      'path': path,
      'conflict': conflict,
    });
    final ok = response['ok'];
    if (ok is! Map) throw const CollaborationIssue('invalid');
    return ok['name'] as String?;
  }

  Future<Map<String, Object?>> _send(int viewer, Map<String, Object?> fields) {
    final request = _request;
    if (_disposed || request == null) {
      throw const CollaborationIssue('disconnected');
    }
    return request(viewer, fields);
  }

  Future<int> _submit(int viewer, Map<String, Object?> fields) async {
    final response = (await _send(viewer, fields))['ok'];
    if (response case {'task': final int id}) return id;
    throw const CollaborationIssue('invalid');
  }

  void _advance() {
    if (_disposed) return;
    final busy = <int>{};
    final submitted = <int, int>{};
    for (final task in _tasks) {
      if (task.terminal ||
          !_current(task.target.viewer, task._epoch) ||
          (task._nativeId == null && task.phase != 'starting')) {
        continue;
      }
      final viewer = task.target.viewer;
      submitted[viewer] = (submitted[viewer] ?? 0) + 1;
      if (task.phase != 'paused' && task.uploadPath != null) busy.add(viewer);
    }
    for (final task in _tasks) {
      // Validate at dispatch, not just at drop time. A viewer can reconnect
      // while earlier files are transferring. Never submit queued paths to
      // its replacement, even if the replacement has also granted access.
      if (task.phase == 'queued' &&
          task._nativeId == null &&
          task.quickBatch?.authorized() == false) {
        _fail(task, 'denied');
        continue;
      }
      if (busy.length >= parallelSends) continue;
      if (task.uploadPath != null &&
          task.phase == 'queued' &&
          task._nativeId == null &&
          _current(task.target.viewer, task._epoch) &&
          (submitted[task.target.viewer] ?? 0) < _maxNativeTasks &&
          busy.add(task.target.viewer)) {
        task.phase = 'starting';
        unawaited(_startPath(task));
      }
    }
    _activeCount.value = _tasks.where((task) => !task.terminal).length;
    notifyListeners();
  }

  Future<void> _startPath(TransferTask task) async {
    final viewer = task.target.viewer;
    final epoch = _epoch(viewer);
    try {
      // Reuse the native selection and its confirmed files, even for drag and drop.
      final previous = task._retryFrom;
      final id = await _submit(
        viewer,
        previous == null
            ? _uploadCommand(task)
            : {'operation': 'retry', 'task': previous},
      );
      if (!_current(viewer, epoch) || task.terminal) return;
      if (_find(viewer, id) case final other?) {
        if (other.terminal) {
          // The native snapshot finished before the submission reply arrived.
          other.quickBatch = task.quickBatch;
          _tasks.remove(task);
          _advance();
          return;
        }
        _tasks.remove(other);
      }
      task
        .._nativeId = id
        .._retryFrom = null
        ..phase = 'scanning';
      if (task.canceling) await _control(task, 'cancel');
    } on CollaborationIssue catch (error) {
      if (!_current(viewer, epoch) || task.terminal) return;
      if (task._nativeId == null) {
        if (error.code == 'missing' && !task.commitUnconfirmed) {
          task._retryFrom = null;
        }
        _fail(task, error.code);
      } else {
        task
          ..canceling = false
          ..error = error.code;
      }
    }
    _advance();
  }

  static void _fail(TransferTask task, String code) {
    task
      ..phase = task.canceling && !task.commitUnconfirmed
          ? 'canceled'
          : 'failed'
      ..bytesPerSecond = 0
      ..error = code
      ..canceling = false;
  }

  Future<void> _control(TransferTask task, String action) async {
    if (!_current(task.target.viewer, task._epoch) ||
        task.quickBatch?.authorized() == false) {
      throw const CollaborationIssue('changed');
    }
    await _send(task.target.viewer, {
      'operation': 'task',
      'task': task._nativeId,
      'control': action,
    });
  }

  bool canPause(TransferTask task) =>
      !task.terminal && task.phase != 'starting';

  Future<void> pauseTask(TransferTask task) async {
    if (!canPause(task)) return;
    if (task._nativeId == null) {
      task.phase = 'paused';
      _advance();
    } else {
      await _control(task, 'pause');
    }
  }

  Future<void> resumeTask(TransferTask task) async {
    if (task.phase != 'paused') return;
    if (task._nativeId == null) {
      task.phase = 'queued';
      _advance();
    } else {
      await _control(task, 'resume');
    }
  }

  Future<void> cancelTask(TransferTask task) async {
    if (task.terminal || task.canceling) return;
    if (task._nativeId == null && task.phase != 'starting') {
      task.phase = task.commitUnconfirmed ? 'failed' : 'canceled';
      _advance();
      return;
    }
    task.canceling = true;
    _advance();
    if (task._nativeId == null) return;
    try {
      await _control(task, 'cancel');
    } on CollaborationIssue {
      task.canceling = false;
      _advance();
      rethrow;
    }
  }

  Future<void> cancelQuickBatch(int viewer, QuickTransferBatch batch) async {
    final tasks = tasksFor(viewer)
        .where((task) => identical(task.quickBatch, batch) && !task.terminal)
        .toList();
    // Retire every queued path before any cancel acknowledgment can advance
    // the queue. Already committed files are never touched.
    for (final task in tasks) {
      if (task._nativeId == null && task.phase != 'starting') {
        task.phase = task.commitUnconfirmed ? 'failed' : 'canceled';
      }
    }
    _advance();
    await Future.wait(tasks.map(cancelTask));
  }

  Future<void> retryTask(TransferTask task) async {
    if (!task.retryable || !_tasks.contains(task)) return;
    final batch = task.quickBatch;
    if (batch != null && (batch.temporary || !batch.authorized())) {
      throw const CollaborationIssue('denied');
    }
    if (batch != null) batch.dismissed = false;
    final viewer = task.target.viewer;
    if (!_current(viewer, task._epoch)) {
      throw const CollaborationIssue('disconnected');
    }
    if (task.uploadPath != null) {
      if (_activeUploads >= maxJobs) throw const CollaborationIssue('limit');
      if (!task.needsReview) task.commitUnconfirmed = false;
      if (task._nativeId case final id?) {
        _hidden.add((task.target.viewer, id));
        task._retryFrom = id;
      }
      task
        ..phase = 'queued'
        ..error = null
        ..bytes = 0
        ..size = 0
        ..elapsedSeconds = 0
        ..skipped = 0
        ..omitted = 0
        ..verifiedFiles = 0
        .._missing = 0
        .._nativeId = null;
      _advance();
    } else if (task._nativeId case final id?) {
      if (task._retryFrom != null) return;
      final epoch = _epoch(viewer);
      task._retryFrom = id;
      final int retry;
      try {
        retry = await _submit(viewer, {'operation': 'retry', 'task': id});
      } finally {
        task._retryFrom = null;
      }
      if (!_current(viewer, epoch) || !task.retryable) return;
      if (retry != id) {
        _hidden.add((viewer, id));
        _tasks.remove(task);
      }
      final next =
          _find(viewer, retry) ?? _insert(task.target, retry, task.name);
      next
        ..direction = task.direction
        ..quickBatch = task.quickBatch
        ..itemCount = task.itemCount;
      if (!next.terminal) next.commitUnconfirmed = task.needsReview;
      _advance();
    }
  }

  void clearFinished({int? viewer, bool completeOnly = false}) {
    final viewers = <int>{};
    final protected = {
      for (final task in _tasks)
        if (task._retryFrom case final id?
            when _current(task.target.viewer, task._epoch))
          (task.target.viewer, id),
    };
    bool belongs(TransferTask task) =>
        (completeOnly ? task.finished : task.terminal) &&
        !protected.contains((task.target.viewer, task._nativeId)) &&
        (viewer == null || task.target.viewer == viewer);
    for (final task in _tasks.where(belongs)) {
      if (task._nativeId case final id?
          when _current(task.target.viewer, task._epoch)) {
        _hidden.add((task.target.viewer, id));
        viewers.add(task.target.viewer);
      }
    }
    _tasks.removeWhere(belongs);
    _advance();
    for (final viewer in viewers) {
      // Native bulk deletion cannot exclude one failed ID. Keep all retry
      // sources for this viewer while a submission still depends on them.
      unawaited(
        _clearNative(
          viewer,
          completeOnly || protected.any((key) => key.$1 == viewer),
        ),
      );
    }
  }

  Future<void> _clearNative(int viewer, bool completeOnly) async {
    try {
      await _send(viewer, {
        'operation': 'clear_finished',
        if (completeOnly) 'complete_only': true,
      });
    } on CollaborationIssue {
      // Older cores can still hide their finished entries in this window.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _recentDirectories.clear();
    _timer?.cancel();
    if (_windowPort case final port?) {
      if (_workspace case final workspace?) {
        workspace.send([port.sendPort, const <Object?>[]]);
      } else {
        IsolateNameServer.removePortNameMapping(_windowPortName);
      }
      port.close();
    }
    unawaited(_rootEvents?.cancel());
    _downloadRoot.dispose();
    _activeCount.dispose();
    super.dispose();
  }
}

Duration Function() _monotonicClock() {
  final clock = Stopwatch()..start();
  return () => clock.elapsed;
}

class TransferScope extends InheritedWidget {
  const TransferScope({super.key, required this.center, required super.child});
  final TransferCenter center;

  static TransferCenter? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<TransferScope>()?.center;

  @override
  bool updateShouldNotify(TransferScope oldWidget) =>
      center != oldWidget.center;
}

String formatByteSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  if (bytes < 1000) return '${math.max(0, bytes)} B';
  var size = bytes.toDouble();
  var unit = 0;
  while (size >= 1000 && unit < units.length - 1) {
    size /= 1000;
    unit++;
  }
  var rounded = (size * 100).round() / 100;
  if (rounded >= 1000 && unit < units.length - 1) {
    rounded /= 1000;
    unit++;
  }
  return '${rounded.toString().replaceFirst(RegExp(r'\.0$'), '')} ${units[unit]}';
}

String formatTransferSpeed(double bps) =>
    '${formatByteSize(bps.isFinite ? bps.round() : 0)}/s';

String formatTransferEta(int? seconds) {
  if (seconds == null) return '—';
  final time = Duration(seconds: math.max(0, seconds));
  if (time.inHours > 0) return '${time.inHours} 小时 ${time.inMinutes % 60} 分';
  if (time.inMinutes > 0) return '${time.inMinutes} 分 ${time.inSeconds % 60} 秒';
  return '${time.inSeconds} 秒';
}
