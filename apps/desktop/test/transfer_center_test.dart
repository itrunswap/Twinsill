import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';

void main() {
  testWidgets('capacity counts only new paths on reusable authorized viewers', (
    tester,
  ) async {
    final center = TransferCenter.withTransport(
      (_, _) async => {
        'ok': {'task': 1},
      },
      (_) => const {},
    );
    addTearDown(center.dispose);
    final targets = [
      for (var i = 1; i <= 5; i++) (viewer: i, label: 'device $i'),
    ];
    center.setSessions(center, targets);
    var allowed = true;
    center.uploadPaths(['/a'], [targets.first], authorized: () => allowed);
    expect(center.planUploads(['/a', '/a', '/b'], [1, 1, null, null]), (
      added: 5,
      available: 127,
    ));
    allowed = false;
    expect(center.planUploads(['/a', '/b'], [1]), (added: 2, available: 127));
    final paths = List.generate(32, (i) => '/batch/$i');
    expect(center.planUploads(paths, [null, null, null]), (
      added: 96,
      available: 127,
    ));
    center.uploadPaths(paths, targets.take(3));
    // Another sender used the advertised capacity during approval.
    expect(center.planUploads(paths, [null]), (added: 32, available: 31));
    expect(
      () => center.uploadPaths(paths, [targets.last]),
      throwsA(
        isA<CollaborationIssue>().having(
          (error) => error.code,
          'code',
          'limit',
        ),
      ),
    );
    expect(center.tasksFor(targets.last.viewer), isEmpty);
    center.setSessions(center, const []);
    await tester.pump();
  });

  testWidgets(
    'pane path confirmations preserve unrelated names and explicit center policy',
    (tester) async {
      final calls = <Map<String, Object?>>[];
      final center = TransferCenter.withTransport((_, command) async {
        calls.add(command);
        return {
          'ok': {'task': calls.length},
        };
      }, (_) => {'tasks': []});
      addTearDown(center.dispose);
      const target = (viewer: 1, label: 'peer');
      center.setSessions(center, [target]);
      center.uploadPaths(
        ['/one', '/two'],
        [target],
        conflict: 'replace',
        replaceNames: {'one'},
      );
      center.uploadPaths(['/three'], [target], conflict: 'replace');
      await tester.pump();
      expect(calls.single['conflict'], 'replace');
      expect(
        {for (final task in center.tasks) task.uploadPath: task.conflict},
        {'/one': 'replace', '/two': 'keep_both', '/three': 'replace'},
      );
      center.setSessions(center, const []);
    },
  );

  testWidgets('selection preflight checks the encoded command and item count', (
    tester,
  ) async {
    final submitted = <Map<String, Object?>>[];
    final center = TransferCenter.withTransport((_, command) async {
      submitted.add(command);
      return {
        'ok': {'task': 1},
      };
    }, (_) => {'tasks': []});
    addTearDown(center.dispose);
    const target = (viewer: 1, label: 'peer');
    center.setSessions(center, [target]);
    Future<void> send(List<String> items) => center.downloadSelection(
      target,
      source: [],
      destination: [],
      items: items,
      conflict: 'keep_both',
    );
    final limit = throwsA(
      isA<CollaborationIssue>().having((issue) => issue.code, 'code', 'limit'),
    );
    await expectLater(send(List.generate(129, (i) => '$i')), limit);
    await expectLater(send(List.generate(64, (i) => '${'名' * 72}$i')), limit);
    expect(submitted, isEmpty);
    await send(List.generate(128, (i) => '$i'));
    expect(submitted, hasLength(1));
    center.setSessions(center, const []);
  });
  testWidgets(
    'late submissions from three retired viewers leave a slot for the fourth',
    (tester) async {
      final delayed = Completer<Map<String, Object?>>();
      final calls = <int>[];
      final center = TransferCenter.withTransport((viewer, _) {
        calls.add(viewer);
        return delayed.future;
      }, (_) => {'tasks': []});
      addTearDown(center.dispose);
      final retired = [for (var i = 1; i <= 3; i++) (viewer: i, label: '设备$i')];
      const next = (viewer: 4, label: '设备4');
      center.setSessions(center, [...retired, next]);
      center.uploadPaths(['a'], retired);
      expect(calls, [1, 2, 3]);
      center.setSessions(center, [next]);
      center.setSessions(center, [...retired, next]);
      delayed.complete({
        'ok': {'task': 7},
      });
      await tester.pump();
      expect(center.tasks.map((task) => task.phase), everyElement('failed'));
      expect(center.activeCount, 0);
      center.uploadPaths(['b'], [next]);
      await tester.pump();
      expect(calls, [1, 2, 3, 4]);
      expect(center.activeCount, 1);
      center.setSessions(center, const []);
    },
  );

  testWidgets(
    'panel selection and retry cannot register on a replacement session',
    (tester) async {
      final delayed = Completer<Map<String, Object?>>();
      final rows = [
        {'id': 1, 'phase': 'failed'},
      ];
      final center = TransferCenter.withTransport(
        (_, _) => delayed.future,
        (_) => {'tasks': rows},
      );
      addTearDown(center.dispose);
      const target = (viewer: 1, label: 'old');
      center.setSessions(center, [target]);
      final pending = [
        center.retryTask(center.tasks.single),
        center.downloadSelection(
          target,
          source: [],
          destination: [],
          items: ['item'],
          conflict: 'skip',
        ),
      ];
      rows.clear();
      center.setSessions(center, const [(viewer: 1, label: 'new')]);
      delayed.complete({
        'ok': {'task': 3},
      });
      await Future.wait(pending);
      expect(center.activeCount, 0);
      expect(center.tasks.single.phase, 'failed');
      center.setSessions(center, const []);
    },
  );

  testWidgets(
    'selection retry hides the old ID and missing snapshots keep unresolved results',
    (tester) async {
      final rows = <Map<String, Object?>>[
        {'id': 1, 'phase': 'failed'},
      ];
      final center = TransferCenter.withTransport(
        (_, _) async => {
          'ok': {'task': 2},
        },
        (_) => {'tasks': rows},
      );
      addTearDown(center.dispose);
      center.setSessions(center, const [(viewer: 1, label: '设备')]);
      await center.retryTask(center.tasks.single);
      expect(center.tasks.single.phase, 'queued');
      rows.add({'id': 2, 'phase': 'transferring', 'commit_unconfirmed': true});
      await tester.pump(TransferCenter.pollInterval);
      expect(center.tasks.single.phase, 'transferring');
      rows.clear();
      for (var i = 0; i < 3; i++) {
        await tester.pump(TransferCenter.pollInterval);
      }
      expect(center.tasks.single.needsReview, isTrue);
      expect(center.tasks.single.retryLabel, '核对后重试');
      center.setSessions(center, const []);
    },
  );

  testWidgets(
    'canceling a queued drag retry keeps review and native retry ID',
    (tester) async {
      final rows = <Map<String, Object?>>[];
      final calls = <Map<String, Object?>>[];
      final center = TransferCenter.withTransport((_, request) async {
        calls.add(request);
        return {
          'ok': {'task': calls.length},
        };
      }, (_) => {'tasks': rows});
      addTearDown(center.dispose);
      const target = (viewer: 1, label: '设备');
      center.setSessions(center, [target]);
      center.uploadPaths(['x', 'y'], [target]);
      await tester.pump();
      rows.addAll([
        {'id': 1, 'phase': 'failed', 'commit_unconfirmed': true},
        {'id': 3, 'phase': 'complete'},
        {'id': 4, 'phase': 'canceled'},
      ]);
      await tester.pump(TransferCenter.pollInterval);
      rows.add({'id': 2, 'phase': 'transferring'});
      final task = center.tasks.first;
      await center.retryTask(task);
      expect(task.phase, 'queued');
      await center.cancelTask(task);
      expect(task.needsReview, isTrue);
      expect(task.retryLabel, '核对后重试');
      await center.retryTask(task);
      center.clearFinished();
      expect(calls.last, {
        'operation': 'clear_finished',
        'complete_only': true,
      });
      rows.last['phase'] = 'complete';
      await tester.pump(TransferCenter.pollInterval);
      expect(calls.last, {'operation': 'retry', 'task': 1});
      expect(task.commitUnconfirmed, isTrue);
      center.setSessions(center, const []);
    },
  );

  testWidgets('disconnect never confirms cancellation of a pending commit', (
    tester,
  ) async {
    for (final direction in ['upload', 'download']) {
      final center = TransferCenter.withTransport(
        (_, _) async => const {'ok': null},
        (_) => {
          'tasks': [
            for (final id in [1, 2])
              {
                'id': id,
                'phase': 'transferring',
                'direction': direction,
                'commit_unconfirmed': id == 1,
                'bytes': 3,
                'size': 3,
              },
          ],
        },
      );
      addTearDown(center.dispose);
      center.setSessions(center, const [(viewer: 1, label: '设备')]);
      final pending = center.tasks.first;
      final ordinary = center.tasks.last;
      await center.cancelTask(pending);
      await center.cancelTask(ordinary);
      expect(pending.canceling, isTrue);
      center.setSessions(center, const []);
      expect(pending.phase, 'failed');
      expect(pending.commitUnconfirmed, isTrue);
      expect(pending.error, 'disconnected');
      expect(pending.canceling, isFalse);
      expect(pending.retryLabel, '核对后重试');
      expect(ordinary.phase, 'canceled');
    }
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('parked transfers fill only their own native queue', (
    tester,
  ) async {
    final started = <int, int>{};
    final canceled = <int>{};
    final center = TransferCenter.withTransport(
      (viewer, request) async {
        if (request['control'] == 'cancel') {
          canceled.add(request['task'] as int);
          return const {'ok': null};
        }
        final count = (started[viewer] ?? 0) + 1;
        started[viewer] = count;
        if (viewer == 1 && count - canceled.length > 12) {
          throw const CollaborationIssue('limit');
        }
        return {
          'ok': {'task': count},
        };
      },
      (viewer) => {
        'tasks': [
          for (var id = 1; id <= (started[viewer] ?? 0); id++)
            if (viewer == 2)
              {'id': id, 'phase': 'complete', 'label': 'data (2).txt'}
            else
              {
                'id': id,
                'phase': canceled.contains(id) ? 'canceled' : 'paused',
              },
        ],
      },
    );
    addTearDown(center.dispose);
    const first = (viewer: 1, label: 'A');
    const other = (viewer: 2, label: 'B');
    center.setSessions(center, [first, other]);
    center.uploadPaths(List.generate(20, (i) => 'file$i'), [first]);
    await tester.pump();
    for (var i = 0; i < 13; i++) {
      await tester.pump(TransferCenter.pollInterval);
    }
    int count(String phase) =>
        center.tasksFor(1).where((t) => t.phase == phase).length;
    expect(started[1], 12);
    expect(count('paused'), 12);
    expect(count('queued'), 8);
    expect(count('failed'), 0);
    center.uploadPaths(['data.txt'], [other]);
    await tester.pump(TransferCenter.pollInterval);
    expect(started[2], 1);
    expect(center.tasksFor(2).single.name, 'data (2).txt');
    await center.cancelTask(center.tasksFor(1).first);
    await tester.pump(TransferCenter.pollInterval);
    await tester.pump(TransferCenter.pollInterval);
    expect(started[1], 13);
    expect(count('queued'), 7);
    expect(count('paused'), 12);
    expect(count('failed'), 0);
    center.setSessions(center, const []);
  });

  test(
    'skips are terminal, partial results never claim full verification',
    () async {
      final requests = <String>[];
      final center = TransferCenter.withTransport(
        (_, request) async {
          requests.add(request['operation'] as String);
          return const {'ok': null};
        },
        (_) => const {
          'tasks': [
            {'id': 1, 'phase': 'skipped', 'size': 10, 'skipped': 1},
            {
              'id': 2,
              'phase': 'complete',
              'bytes': 2,
              'skipped': 2,
              'verified_files': 1,
            },
            {
              'id': 3,
              'phase': 'complete',
              'bytes': 0,
              'skipped': 0,
              'verified_files': 1,
            },
            {'id': 4, 'phase': 'complete', 'verified_files': 0},
            {'id': 5, 'phase': 'complete'},
            {'id': 6, 'phase': 'failed'},
            {'id': 7, 'phase': 'complete', 'omitted': 1, 'verified_files': 1},
            {
              'id': 8,
              'phase': 'complete',
              'skipped': 2,
              'omitted': 3,
              'verified_files': 1,
            },
          ],
        },
      );
      addTearDown(center.dispose);
      center.setSessions(center, [(viewer: 1, label: '设备')]);
      final tasks = center.tasks.toList();
      expect(center.activeCount, 0);
      expect(tasks.first.terminal, isTrue);
      expect(tasks.first.retryable, isFalse);
      await center.retryTask(tasks.first);
      expect(requests, isEmpty);
      expect(tasks.first.completionLabel(showChecksum: true), '已跳过');
      expect(tasks[1].completionLabel(showChecksum: true), '已完成（跳过 2 项）');
      expect(tasks[1].verified, isFalse);
      expect(tasks[2].completionLabel(showChecksum: true), '已完成 · SHA-256 已校验');
      expect(tasks[3].completionLabel(showChecksum: true), '已完成');
      expect(tasks[4].completionLabel(showChecksum: true), '已完成');
      expect(tasks[6].completionLabel(showChecksum: true), '已完成（遗漏 1 项）');
      expect(tasks[6].verified, isFalse);
      expect(tasks[7].completionLabel(), '已完成（跳过 2 项，遗漏 3 项）');
      center.clearFinished(completeOnly: true);
      expect(center.tasks.single.phase, 'failed');
      expect(requests, ['clear_finished']);
    },
  );

  testWidgets('a paused native upload yields the viewer to the next path', (
    tester,
  ) async {
    final started = <String>[];
    final center = TransferCenter.withTransport(
      (_, request) async {
        started.add(request['path'] as String);
        return {
          'ok': {'task': started.length},
        };
      },
      (_) => {
        'tasks': [
          if (started.isNotEmpty) {'id': 1, 'phase': 'paused'},
        ],
      },
    );
    addTearDown(center.dispose);
    const target = (viewer: 1, label: '设备');
    center.setSessions(center, [target]);
    center.uploadPaths(['first', 'second'], [target]);
    await tester.pump();
    expect(started, ['first']);
    await tester.pump(TransferCenter.pollInterval);
    expect(started, ['first', 'second']);
    center.setSessions(center, const []);
  });

  test('byte sizes, speed and ETA use consistent units', () {
    expect(formatByteSize(0), '0 B');
    expect(formatByteSize(999), '999 B');
    expect(formatByteSize(1000), '1 KB');
    expect(formatByteSize(1540), '1.54 KB');
    expect(formatByteSize(1000000), '1 MB');
    expect(formatByteSize(2700000000), '2.7 GB');
    expect(formatByteSize(1000000000000), '1 TB');
    expect(formatTransferSpeed(2500000), '2.5 MB/s');
    expect(formatTransferSpeed(double.infinity), '0 B/s');
    expect(formatTransferEta(null), '—');
    expect(formatTransferEta(19), '19 秒');
    expect(formatTransferEta(64), '1 分 4 秒');
    expect(formatTransferEta(3600), '1 小时 0 分');
  });

  test('file windows share only recent navigation hints bound to a verified peer and origin', () async {
    var now = Duration.zero;
    TransferCenter window(bool workspace) => TransferCenter.withTransport(
      (_, _) async => const {},
      (_) => const {},
      workspace: workspace,
      elapsed: () => now,
    );
    const key = (identity: 'peer-key', origin: 'service');
    final main = window(true);
    final first = window(false);
    final reopened = window(false);
    try {
      first.setSessions(first, [(viewer: 1, label: 'Mac')]);
      first.rememberRemoteDirectory(1, key, ['filesystem', 'private']);
      expect(await first.lastRemoteDirectory(1, key), [
        'filesystem',
        'private',
      ]);
      first.setSessions(first, []);
      expect(await first.lastRemoteDirectory(1, key), isNull);
      reopened.setSessions(reopened, [(viewer: 2, label: 'Mac')]);
      expect(
        await reopened.lastRemoteDirectory(2, (
          identity: 'other-key',
          origin: 'service',
        )),
        isNull,
      );
      expect(
        await reopened.lastRemoteDirectory(2, (
          identity: key.identity,
          origin: null,
        )),
        isNull,
      );
      expect(await reopened.lastRemoteDirectory(2, key), [
        'filesystem',
        'private',
      ]);
      now += const Duration(minutes: 30);
      expect(await reopened.lastRemoteDirectory(2, key), isNull);
    } finally {
      reopened.dispose();
      first.dispose();
      main.dispose();
    }
  });

  test(
    'detached viewers share the workspace poller and sidebar count',
    () async {
      var mainReads = 0;
      var remoteReads = 0;
      final main = TransferCenter.withTransport((_, _) async => const {}, (_) {
        mainReads++;
        return const {
          'tasks': [
            {
              'id': 1,
              'label': '窗口下载',
              'direction': 'download',
              'phase': 'paused',
            },
          ],
        };
      }, workspace: true);
      final remote = TransferCenter.withTransport((_, _) async => const {}, (
        _,
      ) {
        remoteReads++;
        return const {};
      }, workspace: false);
      try {
        final visible = Completer<void>();
        remote.addListener(() {
          if (remote.activeCount == 1 && !visible.isCompleted) {
            visible.complete();
          }
        });
        remote.setSessions(remote, [(viewer: 42, label: '独立窗口')]);
        await visible.future.timeout(const Duration(seconds: 3));
        expect(main.activeCount, 1);
        expect(main.tasks.single.name, '窗口下载');
        expect(remote.tasks.single.target.viewer, 42);
        expect(mainReads, greaterThan(0));
        expect(remoteReads, 0);
        final idle = Completer<void>();
        main.activeCountChanges.addListener(() {
          if (main.activeCount == 0 && !idle.isCompleted) idle.complete();
        });
        remote.setSessions(remote, const []);
        await idle.future.timeout(const Duration(seconds: 3));
        expect(main.tracks(42), isFalse);
      } finally {
        remote.dispose();
        main.dispose();
      }
    },
  );

  testWidgets(
    'samples each authorized viewer once, smooths rates and clears ETA across pauses',
    (tester) async {
      var now = Duration.zero;
      var reads = 0;
      var phase = 'transferring';
      var bytes = 0;
      final requests = <Map<String, Object?>>[];
      final center = TransferCenter.withTransport(
        (_, request) async {
          requests.add(request);
          return request['operation'] == 'directory'
              ? const {
                  'ok': {'name': '分享'},
                }
              : const {'ok': null};
        },
        (_) {
          reads++;
          return {
            'tasks': [
              {
                'id': 2,
                'direction': 'download',
                'label': '示例',
                'phase': phase,
                'bytes': bytes,
                'size': 38500,
              },
            ],
          };
        },
        elapsed: () => now,
      );
      addTearDown(center.dispose);
      const target = (viewer: 7, label: '示例电脑');
      final owner = Object();
      final otherView = Object();
      Future<void> window() async {
        now += TransferCenter.pollInterval;
        await tester.pump(TransferCenter.pollInterval);
      }

      await window();
      expect(reads, 0);
      center.setSessions(owner, [target]);
      center.setSessions(otherView, [target]);
      final before = reads;
      bytes = 3500;
      await window();
      final task = center.tasks.single;
      expect(reads - before, 1);
      expect(center.activeCount, 1);
      expect(task.bytesPerSecond, closeTo(10000, 0.001));
      expect(task.etaSeconds, 4);
      expect(center.downloadBytesPerSecond, task.bytesPerSecond);
      expect(center.uploadBytesPerSecond, 0);

      bytes = 10500;
      await window();
      expect(task.bytesPerSecond, inExclusiveRange(10000, 20000));
      await center.pauseTask(task);
      expect(requests.last, {
        'operation': 'task',
        'task': 2,
        'control': 'pause',
      });
      phase = 'paused';
      await window();
      expect(task.bytesPerSecond, 0);
      expect(task.etaSeconds, isNull);
      await center.resumeTask(task);
      expect(requests.last['control'], 'resume');
      phase = 'reconnecting';
      await window();
      expect(task.etaSeconds, isNull);
      expect(center.activeCount, 1);

      expect(await center.createRemoteDirectory(7, ['现有目录', '分享']), '分享');
      expect(requests.last, {
        'operation': 'directory',
        'path': ['现有目录', '分享'],
        'conflict': 'keep_both',
      });
      phase = 'complete';
      await window();
      expect(center.activeCount, 0);
      center.clearFinished();
      await window();
      expect(center.tasks, isEmpty);
      center.setSessions(owner, const []);
      center.setSessions(otherView, const []);
      final ended = reads;
      await window();
      expect(reads, ended);
    },
  );

  testWidgets(
    'bulk selection runs serially per viewer and uses three concurrent viewers',
    (tester) async {
      final starts = <(int, String)>[];
      final native = <int, Map<String, Object?>>{};
      var nextId = 0;
      final center = TransferCenter.withTransport(
        (viewer, request) async {
          expectSync(request['operation'], 'upload_path');
          final path = request['path'] as String;
          starts.add((viewer, path));
          final id = ++nextId;
          native[viewer] = {
            'id': id,
            'phase': 'transferring',
            'direction': 'upload',
          };
          return {
            'ok': {'task': id},
          };
        },
        (viewer) => {
          'tasks': [?native[viewer]],
        },
      );
      addTearDown(center.dispose);
      final targets = [
        for (var index = 1; index <= 4; index++)
          (viewer: index, label: '设备 $index'),
      ];
      center.setSessions(center, targets);
      center.uploadPaths(['first', 'second'], targets);
      expect(center.activeCount, 8);
      expect(starts, [(1, 'first'), (2, 'first'), (3, 'first')]);
      await tester.pump();
      native[2]!['phase'] = 'complete';
      await tester.pump(TransferCenter.pollInterval);
      expect(starts.last, (2, 'second'));
      expect(starts.length, 4);
      await tester.pump();
      native[2]!['phase'] = 'complete';
      await tester.pump(TransferCenter.pollInterval);
      expect(starts.last, (4, 'first'));
      expect(center.activeCount, 6);
      center.setSessions(center, const []);
    },
  );

  testWidgets('terminal uploads free space without clearing history', (
    tester,
  ) async {
    var nextId = 0;
    final center = TransferCenter.withTransport((_, _) async {
      return {
        'ok': {'task': ++nextId},
      };
    }, (_) => const {});
    addTearDown(center.dispose);
    final targets = [
      for (
        var id = 1;
        id <= TransferCenter.maxJobs ~/ TransferCenter.maxFiles;
        id++
      )
        (viewer: id, label: '设备 $id'),
    ];
    center.setSessions(center, targets);
    center.uploadPaths(
      List.generate(TransferCenter.maxFiles, (i) => 'file-$i.txt'),
      targets,
    );
    final limit = throwsA(
      isA<CollaborationIssue>().having((issue) => issue.code, 'code', 'limit'),
    );
    expect(center.activeCount, TransferCenter.maxJobs);
    expect(() => center.uploadPaths(['next.txt'], [targets.first]), limit);

    final canceled = center.tasks.firstWhere((task) => task.phase == 'queued');
    await center.cancelTask(canceled);
    expect(canceled.phase, 'canceled');
    center.uploadPaths(['next.txt'], [targets.first]);
    expect(center.tasks, hasLength(TransferCenter.maxJobs + 1));
    expect(center.activeCount, TransferCenter.maxJobs);
    await expectLater(center.retryTask(canceled), limit);
    expect(canceled.phase, 'canceled');
    center.setSessions(center, const []);
  });

  testWidgets('bulk uploads name directories with trailing separators', (
    tester,
  ) async {
    final sent = <String>[];
    final center = TransferCenter.withTransport((_, request) async {
      sent.add(request['path'] as String);
      return const {
        'ok': {'task': 1},
      };
    }, (_) => const {});
    addTearDown(center.dispose);
    const target = (viewer: 1, label: '设备');
    const windowsFolder = r'C:\Users\Example\Pictures\';
    const unixFolder = '/tmp/Reports//';
    center.setSessions(center, [target]);
    center.uploadPaths([windowsFolder, unixFolder], [target]);

    expect(center.tasks.map((task) => task.name), ['Pictures', 'Reports']);
    expect(center.tasks.map((task) => task.uploadPath), [
      windowsFolder,
      unixFolder,
    ]);
    expect(sent, [windowsFolder]);
    await tester.pump();
    center.setSessions(center, const []);
  });
}
