import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/connection_mode_menu.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/transfer/file_session_manager.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/transfer/transfer_page.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/wall/synchronized_input.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  test('group input uses the selected viewers and their active display generations', () {
    final sent = <(int, DesktopAction, int, int, bool)>[];
    final sync = SynchronizedInput((
      viewer,
      action, {
      generation = 0,
      x = 0,
      y = 0,
      code = 0,
      down = false,
    }) {
      sent.add((viewer, action, generation, x, down));
      return true;
    });
    bool press(int generation, Map<int, int> eligible) => sync.dispatch(
      4,
      DesktopAction.button,
      eligible: eligible,
      generation: generation,
      x: 2048,
      y: 1024,
      code: 1,
      down: true,
    );

    expect(press(9, {4: 9, 8: 17}), isTrue);
    expect(sent, [
      (4, DesktopAction.button, 9, 2048, true),
      (8, DesktopAction.button, 17, 2048, true),
    ]);

    sent.clear();
    sync.reconcile({4: 9}); // The second viewer lost its grant.
    expect(sent, [
      (4, DesktopAction.release, 0, 0, false),
      (8, DesktopAction.release, 0, 0, false),
    ]);
    sent.clear();
    expect(press(9, {4: 10}), isFalse);
    expect(sent, isEmpty);
    expect(press(10, {4: 10}), isTrue);
    sync.release(); // The surface lost focus.
    expect(sent, [
      (4, DesktopAction.button, 10, 2048, true),
      (4, DesktopAction.release, 0, 0, false),
    ]);
  });

  test('a group enqueue failure releases already pressed targets', () {
    final released = <int>[];
    final sync = SynchronizedInput((
      viewer,
      action, {
      generation = 0,
      x = 0,
      y = 0,
      code = 0,
      down = false,
    }) {
      if (action == DesktopAction.release) {
        released.add(viewer);
        return true;
      }
      return viewer != 2;
    });
    expect(
      sync.dispatch(
        1,
        DesktopAction.key,
        eligible: {1: 1, 2: 4, 3: 2},
        generation: 1,
        x: 0,
        y: 0,
        code: 0x700e0,
        down: true,
      ),
      isFalse,
    );
    expect(released, [2, 1]);
  });

  testWidgets(
    'the file center shows background progress and failures without embedding a browser',
    (tester) async {
      final native = MenuDesktopFixture();
      native.collaboration.grant =
          CollaborationCapability.fileRead.bit |
          CollaborationCapability.fileWrite.bit;
      var phase = 'transferring';
      var commitUnconfirmed = false;
      var taskId = 0;
      final center = TransferCenter.withTransport(
        (_, request) async => {
          'ok': request['operation'] == 'upload_path'
              ? {'task': ++taskId}
              : true,
        },
        (viewer) => {
          'tasks': [
            if (taskId != 0 && viewer == 3)
              {
                'id': taskId,
                'phase': phase,
                'size': 100,
                'bytes': phase == 'complete' ? 100 : 25,
                'verified_files': phase == 'complete' ? 1 : 0,
                'error': 'disconnected',
                if (commitUnconfirmed) 'commit_unconfirmed': true,
                'local_directory': r'C:\fixture',
              },
          ],
        },
      );
      final files = FileSessionManager(
        native,
        center,
        onEnded: (_) {},
        localIdentity: () => (name: null, code: null),
      );
      await tester.binding.setSurfaceSize(const Size(960, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: nexdeskTheme(Brightness.dark),
            home: Scaffold(
              body: TransferPage(
                files: files,
                transfers: center,
                devices: const [],
                connectDevice: (_, {required openWindow, batch}) async => null,
                connectAddress: (_, _) async => null,
              ),
            ),
          ),
        );
        expect(find.byType(DualPaneFileBrowser), findsNothing);
        expect(find.text('暂无设备'), findsOneWidget);
        final chip = find.byKey(const ValueKey('file-center-live-chip'));
        final drawer = find.byKey(const ValueKey('transfer-queue-drawer'));
        final send = find.byKey(const ValueKey('file-center-confirm-send'));
        final track = find.byKey(const ValueKey('file-center-progress'));
        expect(chip, findsNothing);

        const target = (viewer: 3, label: '工作站 3');
        center.setSessions(center, [target]);
        center.uploadPaths(['example.txt'], [target]);
        await tester.pump();
        await tester.pump(TransferCenter.pollInterval);
        expect(find.text('example.txt'), findsNothing);
        expect(find.text('传输中 1 项 · 25%'), findsOneWidget);
        expect(tester.widget<LinearProgressIndicator>(track).value, .25);
        expect(tester.getSize(track).height, 2);
        final footerPosition = tester.getRect(send);
        await tester.tap(chip);
        await tester.pump();
        expect(drawer, findsOneWidget);
        expect(tester.getRect(send), footerPosition);
        expect(tester.getBottomLeft(drawer).dy, lessThan(footerPosition.top));
        await tester.tap(chip);
        await tester.pump();
        expect(drawer, findsNothing);
        await tester.tap(chip);
        await tester.pump();
        expect(find.text('example.txt'), findsOneWidget);
        final bar = tester.widget<LinearProgressIndicator>(
          find.descendant(
            of: drawer,
            matching: find.byType(LinearProgressIndicator),
          ),
        );
        expect(bar.value, .25);
        expect(bar.minHeight, 6);
        phase = 'complete';
        await tester.pump(TransferCenter.pollInterval);
        expect(track, findsNothing);
        expect(find.text('本次已完成 1 项'), findsOneWidget);
        expect(find.text('已完成 · SHA-256 已校验'), findsOneWidget);
        expect(find.text('打开目录'), findsOneWidget);
        await tester.tap(find.text('清空已完成'));
        await tester.pumpAndSettle();
        expect(chip, findsNothing);
        expect(drawer, findsNothing);
        phase = 'failed';
        center.uploadPaths(['other.txt'], [target]);
        await tester.pump();
        await tester.pump(TransferCenter.pollInterval);
        expect(drawer, findsNothing);
        await tester.tap(chip);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('异常'));
        await tester.tap(find.text('异常'));
        await tester.pumpAndSettle();
        expect(find.text('example.txt'), findsNothing);
        expect(find.text('other.txt'), findsOneWidget);
        final failure = find.text(
          const CollaborationIssue('disconnected').message,
        );
        expect(
          tester.widget<Text>(failure).style?.color,
          tester.element(failure).nd.dangerText,
        );
        commitUnconfirmed = true;
        await tester.pump(TransferCenter.pollInterval);
        expect(find.text('提交结果未确认，请核对远端目录后再重试。'), findsOneWidget);

        await tester.binding.setSurfaceSize(const Size(420, 730));
        await tester.pumpAndSettle();
        expect(find.text('本次已结束 1 项'), findsOneWidget);
        await tester.tap(find.byTooltip('关闭传输队列'));
        await tester.pumpAndSettle();
        expect(drawer, findsNothing);
        await tester.tap(chip);
        await tester.pumpAndSettle();
        await tester.tap(find.text('全部记录'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('file-history-search')),
          findsOneWidget,
        );
        expect(drawer, findsNothing);
        expect(chip, findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        files.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'the live chip weights active bytes and never marks omissions green',
    (tester) async {
      final native = MenuDesktopFixture();
      var finished = false;
      final center = TransferCenter.withTransport(
        (_, _) async => const {},
        (_) => {
          'tasks': [
            {
              'id': 1,
              'phase': finished ? 'complete' : 'transferring',
              'bytes': 50,
              'size': 100,
            },
            {
              'id': 2,
              'phase': finished ? 'complete' : 'paused',
              'bytes': 30,
              'size': 300,
            },
            {
              'id': 3,
              'phase': 'complete',
              'bytes': 600,
              'size': 600,
              'omitted': 1,
            },
          ],
        },
      );
      final files = FileSessionManager(
        native,
        center,
        onEnded: (_) {},
        localIdentity: () => (name: null, code: null),
      );
      try {
        center.setSessions(center, [(viewer: 1, label: '工作站')]);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TransferPage(
                files: files,
                transfers: center,
                devices: const [],
                connectDevice: (_, {required openWindow, batch}) async => null,
                connectAddress: (_, _) async => null,
              ),
            ),
          ),
        );
        final track = find.byKey(const ValueKey('file-center-progress'));
        expect(tester.widget<LinearProgressIndicator>(track).value, .20);
        expect(find.text('传输中 2 项 · 20%'), findsOneWidget);
        finished = true;
        await tester.pump(TransferCenter.pollInterval);
        expect(track, findsNothing);
        expect(find.text('本次已结束 3 项'), findsOneWidget);
        expect(find.text('本次已完成 3 项'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        files.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'bulk transfers use an independent task per viewer and a bounded queue',
    (tester) async {
      const file = r'C:\fixture\test.txt';
      final starts = <int>[];
      final canceled = <int>[];
      final phases = <int, String>{};
      final nativeIds = <int, int>{};
      final center = TransferCenter.withTransport(
        (viewer, request) async {
          if (request['operation'] == 'clear_finished') {
            return const {'ok': null};
          }
          if (request['operation'] == 'task') {
            canceled.add(viewer);
            phases[viewer] = 'canceled';
            return const {'ok': null};
          }
          if (nativeIds[viewer] case final previous?) {
            expectSync(request, {'operation': 'retry', 'task': previous});
          } else {
            expectSync(request, {'operation': 'upload_path', 'path': file});
          }
          starts.add(viewer);
          nativeIds[viewer] = starts.length;
          return {
            'ok': {'task': nativeIds[viewer]},
          };
        },
        (viewer) => {
          'tasks': [
            if (nativeIds[viewer] case final id?)
              {
                'id': id,
                'phase': phases[viewer] ?? 'transferring',
                'bytes': 12,
                'size': 42,
                'elapsed_secs': 17,
              },
          ],
        },
      );
      addTearDown(center.dispose);
      final targets = [
        for (var id = 1; id <= 5; id++) (viewer: id, label: 'Device $id'),
      ];
      center.setSessions(center, targets);
      center.uploadPaths([file, file], targets);
      expect(center.tasks.length, 5);
      expect(center.tasks.first.name, 'test.txt');
      expect(starts, [1, 2, 3]);
      await tester.pump();
      phases[2] = 'complete';
      await tester.pump(TransferCenter.pollInterval);
      expect(starts, [1, 2, 3, 4]);

      await center.cancelTask(center.tasks.first);
      await tester.pump();
      await tester.pump(TransferCenter.pollInterval);
      expect(canceled, [1]);
      expect(center.tasks.first.phase, 'canceled');
      expect(starts, [1, 2, 3, 4, 5]);
      expect(center.tasks.first.elapsedSeconds, 17);
      await center.retryTask(center.tasks.first);
      expect(center.tasks.first.phase, 'queued');
      expect(center.tasks.first.elapsedSeconds, 0);
      phases[3] = phases[4] = phases[5] = 'complete';
      await tester.pump(TransferCenter.pollInterval);
      expect(starts, [1, 2, 3, 4, 5, 1]);
      phases[1] = 'complete';
      await tester.pump(TransferCenter.pollInterval);
      center.clearFinished();
      expect(center.tasks, isEmpty);
      center.setSessions(center, const []);
    },
  );

  testWidgets('security password dialog requires confirmation before sending', (
    tester,
  ) async {
    String? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => SecurityPasswordDialog(
                directory: true,
                onSave: (password) async {
                  saved = password;
                  return null;
                },
              ),
            ),
            child: const Text('配置'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('配置'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.first, 'Fixture!9');
    await tester.enterText(fields.last, 'Mismatch');
    await tester.pump();
    final save = find.widgetWithText(NdButton, '保存');
    expect(tester.widget<NdButton>(save).onPressed, isNull);
    await tester.enterText(fields.last, 'Fixture!9');
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(saved, 'Fixture!9');
    expect(fields, findsNothing);
  });
}
