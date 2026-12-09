import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart'
    show ValueListenable, listEquals, mapEquals;
import 'package:flutter/widgets.dart';

import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';

typedef TransferTarget = ({int viewer, String label});
typedef TransferRequest = Future<Map<String, Object?>> Function(
  int viewer,
  Map<String, Object?> request,
);
typedef TransferInspect = Map<String, Object?> Function(int viewer);

String fileName(String path) =>
    path.split(RegExp(r'[/\\]')).where((part) => part.isNotEmpty).lastOrNull ??
    path;

final class TransferTask {
  TransferTask._(
    this.target,
    this.name, {
    this.uploadPath,
    this.destination = const [],
    this.conflict = 'keep_both',
  });

  final TransferTarget target;
  final String name;
  final String? uploadPath;
  final List<String> destination;
  final String conflict;
  String phase = 'queued';
  String? error;
  String? localDirectory;
  int bytes = 0, size = 0;
  int elapsedSeconds = 0;
  String direction = 'upload';
  bool canceling = false;
  int? _nativeId;
  int _missing = 0;
  Duration? _sampledAt;
  double bytesPerSecond = 0;

  bool get terminal => const {'complete', 'failed', 'canceled'}.contains(phase);
  bool get downloading => direction == 'download';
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
    Duration Function()? elapsed,
    bool? workspace,
  }) : this._(request, inspect, elapsed: elapsed, workspace: workspace);

  TransferCenter._(
    this._request,
    this._inspect, {
    Duration Function()? elapsed,
    this._readDownloadRoot,
    Stream<String>? downloadRootChanges,
    bool? workspace,
  }) : _clock = elapsed ?? _monotonicClock() {
    _rootEvents = downloadRootChanges?.listen(setDownloadRoot);
    if (available && workspace != null) _connectWindows(workspace);
  }

  static const maxFiles = 32;
  static const maxJobs = 128;
  static const parallelSends = 3;
  static const pollInterval = Duration(milliseconds: 350);
  static const _windowPortName = 'dev.nexdesk.transfer_center';
  final TransferRequest? _request;
  final TransferInspect? _inspect;
  final Duration Function() _clock;
  final Future<String?> Function()? _readDownloadRoot;
  late final StreamSubscription<String>? _rootEvents;
  final _downloadRoot = ValueNotifier<String?>(null);
  final _activeCount = ValueNotifier(0);
  int _rootRevision = 0;
  final _owners = <Object, Map<int, TransferTarget>>{};
  final _sessions = <int, TransferTarget>{};
  final _localRoots = <int, String>{};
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
      }
    });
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
    _sessions
      ..clear()
      ..addEntries(_owners.values.expand((targets) => targets.entries));
    _localRoots.removeWhere((viewer, _) => !tracks(viewer));
    _hidden.removeWhere((key) => !tracks(key.$1));
    for (final task in _tasks) {
      if (!tracks(task.target.viewer) && !task.terminal) {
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
      final info = _inspect!(target.viewer);
      snapshots[target.viewer] = {
        'tasks': info['tasks'],
        'local_root': info['local_root'],
      };
    }
    for (final MapEntry(key: owner, value: targets) in _owners.entries) {
      if (owner is SendPort) {
        owner.send({
          for (final viewer in targets.keys) viewer: snapshots[viewer],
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
          task
            ..direction = row['direction'] as String? ?? task.direction
            ..localDirectory = row['local_directory'] as String?
            ..error = row['error'] as String?
            ..size = row['size'] as int? ?? 0
            ..elapsedSeconds = row['elapsed_secs'] as int? ?? 0
            .._missing = 0
            .._sample(
              row['phase'] as String? ?? 'failed',
              row['bytes'] as int? ?? 0,
              now,
            );
          if (task.terminal) task.canceling = false;
        }
        for (final task in tasksFor(target.viewer)) {
          if (task._nativeId case final id?
              when !task.terminal && !seen.contains(id)) {
            if (++task._missing >= 2) _fail(task, 'disconnected');
          }
        }
        _tasks.removeWhere(
          (task) =>
              task.target.viewer == target.viewer &&
              task.terminal &&
              task._nativeId != null &&
              !seen.contains(task._nativeId),
        );
        _hidden.removeWhere(
          (key) => key.$1 == target.viewer && !seen.contains(key.$2),
        );
      }
    }
    _advance();
  }

  TransferTask? _find(int viewer, int id) =>
      tasksFor(viewer).where((task) => task._nativeId == id).firstOrNull;

  TransferTask _insert(TransferTarget target, int id, String name) {
    final task = TransferTask._(target, name).._nativeId = id;
    _tasks.add(task);
    return task;
  }

  void uploadPaths(
    Iterable<String> paths,
    Iterable<TransferTarget> targets, {
    List<String> destination = const [],
    String conflict = 'keep_both',
  }) {
    final files = paths.toSet();
    final folder = List<String>.unmodifiable(destination);
    final peers = {for (final target in targets) target.viewer: target};
    if (files.isEmpty || peers.isEmpty || !available) return;
    if (files.length > maxFiles) throw const CollaborationIssue('limit');
    if (!peers.keys.every(tracks)) {
      throw const CollaborationIssue('disconnected');
    }
    final added = [
      for (final target in peers.values)
        for (final file in files)
          if (!tasksFor(target.viewer).any(
            (task) =>
                !task.terminal &&
                task.uploadPath == file &&
                listEquals(task.destination, folder),
          ))
            TransferTask._(
              target,
              fileName(file),
              uploadPath: file,
              destination: folder,
              conflict: conflict,
            ),
    ];
    if (_activeUploads + added.length > maxJobs) {
      throw const CollaborationIssue('limit');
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
  }) => _selection(target, 'upload', source, destination, items, conflict);

  Future<void> downloadSelection(
    TransferTarget target, {
    required List<String> source,
    required List<String> destination,
    required List<String> items,
    required String conflict,
  }) => _selection(target, 'download', source, destination, items, conflict);

  Future<void> _selection(
    TransferTarget target,
    String direction,
    List<String> source,
    List<String> destination,
    List<String> items,
    String conflict,
  ) async {
    final id = await _submit(target.viewer, {
      'operation': 'transfer',
      'transfer': {
        'direction': direction,
        'source': source,
        'destination': destination,
        'items': items,
        'conflict': conflict,
      },
    });
    if (_disposed || _find(target.viewer, id) != null) return;
    _insert(target, id, items.first).direction = direction;
    _advance();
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
    final busy = {
      for (final task in _tasks)
        if (!task.terminal &&
            task.uploadPath != null &&
            (task._nativeId != null || task.phase == 'starting'))
          task.target.viewer,
    };
    for (final task in _tasks) {
      if (busy.length >= parallelSends) break;
      if (task.uploadPath != null &&
          task.phase == 'queued' &&
          task._nativeId == null &&
          tracks(task.target.viewer) &&
          busy.add(task.target.viewer)) {
        task.phase = 'starting';
        unawaited(_startPath(task));
      }
    }
    _activeCount.value = _tasks.where((task) => !task.terminal).length;
    notifyListeners();
  }

  Future<void> _startPath(TransferTask task) async {
    try {
      final viewer = task.target.viewer;
      final id = await _submit(viewer, {
        'operation': 'upload_path',
        'path': task.uploadPath,
        if (task.destination.isNotEmpty) 'destination': task.destination,
        if (task.conflict != 'keep_both') 'conflict': task.conflict,
      });
      if (_disposed) return;
      if (_find(viewer, id) case final other?) _tasks.remove(other);
      task
        .._nativeId = id
        ..phase = 'scanning';
      if (task.canceling) await _control(task, 'cancel');
    } on CollaborationIssue catch (error) {
      if (task._nativeId == null) {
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
      ..phase = task.canceling ? 'canceled' : 'failed'
      ..bytesPerSecond = 0
      ..error = code
      ..canceling = false;
  }

  Future<void> _control(TransferTask task, String action) async {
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
      task.phase = 'canceled';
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

  Future<void> retryTask(TransferTask task) async {
    if (!task.terminal || task.phase == 'complete') return;
    if (!tracks(task.target.viewer)) {
      throw const CollaborationIssue('disconnected');
    }
    if (task.uploadPath != null) {
      if (_activeUploads >= maxJobs) throw const CollaborationIssue('limit');
      if (task._nativeId case final id?) _hidden.add((task.target.viewer, id));
      task
        ..phase = 'queued'
        ..error = null
        ..bytes = 0
        ..size = 0
        .._nativeId = null;
      _advance();
    } else if (task._nativeId case final id?) {
      final retry = await _submit(task.target.viewer, {
        'operation': 'retry',
        'task': id,
      });
      if (_disposed) return;
      if (_find(task.target.viewer, retry) == null) {
        _insert(task.target, retry, task.name).direction = task.direction;
      }
      _advance();
    }
  }

  void clearFinished({int? viewer, bool completeOnly = false}) {
    final viewers = <int>{};
    bool belongs(TransferTask task) =>
        (completeOnly ? task.phase == 'complete' : task.terminal) &&
        (viewer == null || task.target.viewer == viewer);
    for (final task in _tasks.where(belongs)) {
      if (task._nativeId case final id? when tracks(task.target.viewer)) {
        _hidden.add((task.target.viewer, id));
        viewers.add(task.target.viewer);
      }
    }
    _tasks.removeWhere(belongs);
    _advance();
    for (final viewer in viewers) {
      unawaited(_clearNative(viewer, completeOnly));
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
