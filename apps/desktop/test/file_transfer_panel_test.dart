import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/session/transfer_mini_pill.dart';
import 'package:twinsill_desktop/transfer/file_transfer_panel.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/transfer/transfer_queue_drawer.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';

const _target = (viewer: 7, label: '测试设备');

void main() {
  testWidgets('omitted copies never show a verified badge or mini pill', (
    tester,
  ) async {
    final center = TransferCenter.withTransport(
      (_, _) async => const {},
      (_) => {
        'tasks': [
          {
            ..._task(1, '目录', 'complete'),
            'verified_files': 1,
            'omitted': 1,
            'skipped': 2,
          },
        ],
      },
    );
    final log = ValueNotifier<List<FileTransferEvent>>([]);
    addTearDown(log.dispose);
    addTearDown(center.dispose);
    center.setSessions(center, [_target]);
    await _mountPanel(tester, center, log);
    const label = '已完成（跳过 2 项，遗漏 1 项）';
    expect(find.text(label), findsOneWidget);
    expect(find.text('传输成功'), findsNothing);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TransferMiniPill(
            transfers: center,
            viewer: _target.viewer,
            onExpand: () {},
          ),
        ),
      ),
    );
    expect(find.text(label), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    center.setSessions(center, const []);
  });

  testWidgets('drawer clears only finished rows and flags an incomplete copy', (
    tester,
  ) async {
    final calls = <Map<String, Object?>>[];
    final rows = <Map<String, Object?>>[];
    final center = TransferCenter.withTransport((_, request) async {
      calls.add(request);
      return {
        'ok': {'task': calls.length},
      };
    }, (_) => {'tasks': rows});
    addTearDown(center.dispose);
    center.setSessions(center, [_target]);
    center.uploadPaths(['x', 'y'], [_target]);
    await tester.pump();
    rows.addAll([
      _task(1, 'x', 'failed'),
      {..._task(3, 'partial', 'complete'), 'omitted': 1, 'verified_files': 1},
      _task(4, 'other', 'canceled'),
    ]);
    await tester.pump(TransferCenter.pollInterval);
    rows.add(_task(2, 'y', 'transferring'));
    final retry = center.tasks.first;
    await center.retryTask(retry);
    expect(retry.phase, 'queued');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TransferQueueDrawer(
            transfers: center,
            initiallyExpanded: true,
            maxBodyHeight: 440,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    const label = '已完成（遗漏 1 项）';
    final badge = find.ancestor(
      of: find.text(label),
      matching: find.byType(NdBadge),
    );
    expect(tester.widget<NdBadge>(badge).tone, NdBadgeTone.amber);
    expect(find.textContaining('SHA-256'), findsNothing);
    await tester.tap(find.text('清空已完成'));
    await tester.pump();
    expect(calls.last, {'operation': 'clear_finished', 'complete_only': true});
    expect(center.tasks.any((task) => task.phase == 'canceled'), isTrue);
    rows.last['phase'] = 'complete';
    await tester.pump(TransferCenter.pollInterval);
    expect(calls.last, {'operation': 'retry', 'task': 1});
    await tester.pumpWidget(const SizedBox.shrink());
    center.setSessions(center, const []);
  });

  testWidgets(
    'unconfirmed commits use directional review hints across both surfaces',
    (tester) async {
      final center = TransferCenter.withTransport(
        (_, _) async => const {'ok': null},
        (_) => {
          'tasks': [
            for (final id in [1, 2])
              {
                ..._task(
                  id,
                  'file$id.txt',
                  'transferring',
                  downloading: id == 2,
                ),
                'commit_unconfirmed': true,
              },
          ],
        },
      );
      final log = ValueNotifier<List<FileTransferEvent>>([]);
      addTearDown(center.dispose);
      addTearDown(log.dispose);
      center.setSessions(center, [_target]);
      for (final task in center.tasks) {
        await center.cancelTask(task);
      }
      center.setSessions(center, const []);
      await _mountPanel(tester, center, log);
      const upload = '提交结果未确认，请核对远端目录后再重试。';
      const download = '落盘结果未确认，请核对本地目录后再重试。';
      expect(find.text('结果待核对'), findsNWidgets(2));
      expect(find.byTooltip(upload), findsOneWidget);
      expect(find.byTooltip(download), findsOneWidget);
      expect(find.byTooltip('核对后重试'), findsNWidgets(2));
      expect(find.text('已取消'), findsNothing);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TransferQueueDrawer(
              transfers: center,
              initiallyExpanded: true,
              maxBodyHeight: 420,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(upload), findsOneWidget);
      expect(find.text(download), findsOneWidget);
      expect(find.text('核对后重试'), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('queue and panel distinguish skips from verified empty files', (
    tester,
  ) async {
    final center = TransferCenter.withTransport(
      (_, _) async => const {},
      (_) => {
        'tasks': [
          {
            ..._task(1, 'skip.txt', 'skipped', downloading: true),
            'skipped': 1,
            'bytes': 0,
          },
          {
            ..._task(2, 'partial', 'complete'),
            'skipped': 2,
            'verified_files': 1,
          },
          {
            ..._task(3, 'empty.txt', 'complete'),
            'size': 0,
            'bytes': 0,
            'verified_files': 1,
          },
        ],
      },
    );
    final log = ValueNotifier<List<FileTransferEvent>>([]);
    addTearDown(center.dispose);
    addTearDown(log.dispose);
    center.setSessions(center, [_target]);
    await _mountPanel(tester, center, log);
    expect(find.text('已跳过'), findsOneWidget);
    expect(find.text('已完成（跳过 2 项）'), findsOneWidget);
    expect(find.text('传输成功'), findsOneWidget);
    expect(find.byTooltip('断点重试'), findsNothing);
    expect(find.text('打开目录'), findsNothing);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TransferQueueDrawer(
            transfers: center,
            initiallyExpanded: true,
            maxBodyHeight: 420,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已跳过'), findsOneWidget);
    expect(find.text('已完成（跳过 2 项）'), findsOneWidget);
    expect(find.text('已完成 · SHA-256 已校验'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(find.text('打开目录'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    center.setSessions(center, const []);
  });

  testWidgets(
    'completed tasks have no retry and downloads open the configured root',
    (tester) async {
      final center = TransferCenter.withTransport(
        (_, _) async => {'ok': null},
        (_) => {
          'tasks': [
            _task(1, '上传完成.txt', 'complete'),
            _task(2, '下载完成.txt', 'complete', downloading: true),
            _task(3, '上传失败.txt', 'failed'),
          ],
        },
      );
      final log = ValueNotifier<List<FileTransferEvent>>([]);
      center.setSessions(center, [_target]);
      try {
        await _mountPanel(tester, center, log);
        expect(find.text('上传完成.txt'), findsOneWidget);
        expect(find.text('下载完成.txt'), findsOneWidget);
        expect(find.text('上传失败.txt'), findsOneWidget);
        expect(find.byTooltip('断点重试'), findsOneWidget);
        final open = find.widgetWithText(NdButton, '打开目录');
        expect(open, findsOneWidget);

        const downloads = r'C:\接收目录';
        center.setDownloadRoot(downloads);
        final paths = <String>[];
        IOOverrides.runZoned(
          tester.widget<NdButton>(open).onPressed!,
          createDirectory: (path) {
            paths.add(path);
            return _MissingDirectory();
          },
        );
        await tester.pump();
        expect(paths, [downloads]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        log.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'pending cancellation disables pause and resume for their own tasks',
    (tester) async {
      final cancel = Completer<Map<String, Object?>>();
      final controls = <Object?>[];
      final center = TransferCenter.withTransport(
        (_, request) {
          controls.add(request['control']);
          return cancel.future;
        },
        (_) => {
          'tasks': [
            _task(1, '传输中.txt', 'transferring'),
            _task(2, '已暂停.txt', 'paused'),
          ],
        },
      );
      final log = ValueNotifier<List<FileTransferEvent>>([]);
      center.setSessions(center, [_target]);
      try {
        await _mountPanel(tester, center, log);
        VoidCallback? action(String tooltip) => tester
            .widget<NdIconButton>(
              find.byWidgetPredicate(
                (widget) => widget is NdIconButton && widget.tooltip == tooltip,
              ),
            )
            .onPressed;
        expect(action('暂停'), isNotNull);
        expect(action('继续'), isNotNull);
        await tester.tap(find.byTooltip('取消').first);
        await tester.pump();
        expect(action('暂停'), isNull);
        expect(action('继续'), isNotNull);
        await tester.tap(find.byTooltip('取消').last);
        await tester.pump();
        expect(action('继续'), isNull);
        expect(controls, ['cancel', 'cancel']);
      } finally {
        cancel.complete({'ok': null});
        await tester.pumpWidget(const SizedBox.shrink());
        log.dispose();
        center.dispose();
      }
    },
  );
}

Future<void> _mountPanel(
  WidgetTester tester,
  TransferCenter center,
  ValueNotifier<List<FileTransferEvent>> log,
) async {
  await tester.binding.setSurfaceSize(const Size(1060, 540));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: FileTransferPanel(transfers: center, events: log, maxHeight: 420),
      ),
    ),
  );
  await tester.drag(
    find.byKey(const ValueKey('file-transfer-panel-resize')),
    const Offset(0, -100),
  );
  await tester.pumpAndSettle();
}

Map<String, Object?> _task(
  int id,
  String label,
  String phase, {
  bool downloading = false,
}) => {
  'id': id,
  'label': label,
  'phase': phase,
  'direction': downloading ? 'download' : 'upload',
  'size': 100,
  'bytes': phase == 'complete' ? 100 : 10,
};

class _MissingDirectory extends Fake implements Directory {
  @override
  bool get isAbsolute => true;

  @override
  Future<bool> exists() async => false;
}
