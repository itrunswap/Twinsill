import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/session/quick_transfer_pill.dart';
import 'package:twinsill_desktop/session/session_clipboard.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

const _target = (viewer: 7, label: '办公电脑');
const _tick = TransferCenter.pollInterval;

class _Session extends Fake implements SessionDisplayController {
  @override
  final clipboard = SessionClipboard();
  @override
  int viewer = 7;
  @override
  DesktopInfo info = const DesktopInfo(generation: 12, quickFiles: 3);
  @override
  bool canControl = true;
}

class _Transfers {
  final calls = <Map<String, Object?>>[];
  final rows = <Map<String, Object?>>[];
  bool allowed = true;
  int _id = 0;
  late final TransferCenter center = TransferCenter.withTransport((
    viewer,
    request,
  ) async {
    calls.add(request);
    if (request['operation'] == 'task') return {'ok': true};
    return {
      'ok': {'task': ++_id},
    };
  }, (_) => {'tasks': rows})..setSessions(this, [_target]);

  void upload(List<String> paths) =>
      center.uploadPaths(paths, [_target], authorized: () => allowed);
  Future<void> mount(WidgetTester tester, {double width = 440}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: Scaffold(
          body: SizedBox(
            width: width,
            height: 230,
            child: QuickTransferPill(transfers: center, viewer: 7),
          ),
        ),
      ),
    );
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    center.dispose();
  }

  void row(
    int id,
    String phase, {
    int bytes = 0,
    int size = 0,
    String? error,
    bool review = false,
    int omitted = 0,
  }) {
    rows.removeWhere((e) => e['id'] == id);
    rows.add({
      'id': id,
      'phase': phase,
      'size': size,
      'bytes': bytes,
      'error': error,
      'commit_unconfirmed': review,
      'omitted': omitted,
    });
  }
}

void main() {
  testWidgets('a short drop shows only its completion and retires once', (
    tester,
  ) async {
    final h = _Transfers();
    await h.mount(tester);
    h.upload(['a']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 125));
    expect(find.byTooltip('取消整批传输'), findsNothing);
    h.row(1, 'complete', size: 8, bytes: 8);
    // A fresh viewer snapshot may observe a fast completion before the next poll.
    h.center.setSessions(Object(), [_target]);
    await tester.pump();
    expect(find.text('已发送 1 项'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.pump(const Duration(milliseconds: 2900));
    expect(find.text('已发送 1 项'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 101));
    expect(find.text('已发送 1 项'), findsNothing);
    await tester.pump(_tick);
    expect(find.text('已发送 1 项'), findsNothing);
    expect(h.center.tracks(7), isTrue);
    await h.close(tester);
  });

  testWidgets(
    'minimizing keeps the queue, cancel stops all queued paths of the chosen batch only',
    (tester) async {
      final h = _Transfers();
      await h.mount(tester);
      h.upload(['a', 'b', 'c']);
      h.upload(['d']);
      await tester.pump();
      h.row(1, 'scanning');
      await tester.pump(_tick);
      expect(find.text('正在准备 3 项'), findsOneWidget);
      expect(find.byTooltip('下一批 · 1/2'), findsOneWidget);
      await tester.tap(find.byTooltip('隐藏传输提示'));
      await tester.pump();
      expect(h.calls, hasLength(1));
      expect(h.center.activeCount, 4);
      await tester.tap(find.byTooltip('查看文件传输进度'));
      await tester.pump();
      expect(find.text('发往办公电脑'), findsOneWidget);
      await tester.tap(find.byTooltip('取消整批传输'));
      await tester.pump();
      expect(h.calls.last, {
        'operation': 'task',
        'task': 1,
        'control': 'cancel',
      });
      expect(h.center.tasks.where((t) => t.phase == 'canceled'), hasLength(2));
      h.row(1, 'canceled');
      await tester.pump(_tick);
      expect(h.calls.map((e) => e['path']).whereType<String>(), ['a', 'd']);
      await h.close(tester);
    },
  );

  testWidgets(
    'a download shows top-level item count, bytes, saving and partial results',
    (tester) async {
      final h = _Transfers();
      await h.mount(tester);
      await h.center.stageSelection(
        _target,
        source: ['copy-8'],
        items: ['a', 'b', 'c'],
        stage: '/chosen',
        authorized: () => true,
      );
      h.row(1, 'transferring', size: 36, bytes: 12);
      await tester.pump(_tick);
      expect(find.text('正在接收 3 项'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        closeTo(1 / 3, 0.001),
      );
      await tester.tap(find.byTooltip('展开传输详情'));
      await tester.pump();
      expect(find.text('来自办公电脑'), findsOneWidget);
      expect(find.textContaining('12 B / 36 B'), findsOneWidget);
      h.row(1, 'transferring', size: 36, bytes: 36);
      await tester.pump(_tick);
      expect(find.text('正在保存 3 项'), findsOneWidget);
      h.row(1, 'complete', omitted: 1);
      await tester.pump(const Duration(seconds: 4));
      expect(find.textContaining('遗漏 1 项'), findsOneWidget);
      expect(find.text('已接收 3 项'), findsNothing);
      expect(find.text('重试失败项'), findsNothing);
      await h.close(tester);
    },
  );

  testWidgets(
    'uncertain commits require review, ordinary failures stay visible and can retry',
    (tester) async {
      final h = _Transfers();
      await h.mount(tester);
      h.upload(['a', 'b']);
      await tester.pump();
      h.row(1, 'complete');
      await tester.pump(_tick);
      h.row(2, 'failed', review: true);
      await tester.pump(_tick);
      expect(find.textContaining('先检查对方目录'), findsOneWidget);
      expect(find.text('重试失败项'), findsNothing);
      h.row(2, 'failed', error: 'full');
      await tester.pump(const Duration(seconds: 5));
      expect(find.textContaining('磁盘空间不足'), findsOneWidget);
      expect(find.text('已完成 1 项，未完成 1 项'), findsOneWidget);
      await tester.tap(find.text('重试失败项'));
      await tester.pump();
      expect(h.calls.last, {'operation': 'retry', 'task': 2});
      await h.close(tester);
    },
  );

  testWidgets(
    'a background tab keeps its grant, a reconnected viewer cannot receive old paths',
    (tester) async {
      final h = _Transfers();
      final s = _Session();
      final permitted = s.clipboard.quickAuthorization(s);
      h.center.uploadPaths(['a', 'b', 'c'], [_target], authorized: permitted);
      await tester.pump();
      s.canControl = false;
      h.row(1, 'complete');
      await tester.pump(_tick);
      expect(h.calls.last['path'], 'b');
      s.info = const DesktopInfo(generation: 13, quickFiles: 3);
      s.canControl = true;
      h.row(2, 'complete');
      await tester.pump(_tick);
      expect(h.calls, hasLength(2));
      final last = h.center.tasks.last;
      expect(last.phase, 'failed');
      await expectLater(
        h.center.retryTask(last),
        throwsA(isA<CollaborationIssue>()),
      );
      h.center.uploadPaths(
        ['fresh'],
        [_target],
        authorized: s.clipboard.quickAuthorization(s),
      );
      await tester.pump();
      expect(h.calls.last['path'], 'fresh');
      s.clipboard.dispose();
      h.center.dispose();
    },
  );
}
