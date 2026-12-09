import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
