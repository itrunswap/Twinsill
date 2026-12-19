import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/file_session_manager.dart';
import 'package:twinsill_desktop/transfer/file_transfer_deck_screen.dart';
import 'package:twinsill_desktop/transfer/file_transfer_window.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/wall/wall_controller.dart';

import '../test_support/session_menu_fixture.dart';

const _window = MethodChannel('dev.nexdesk/file_transfer_window');
const _remoteWindow = MethodChannel('dev.nexdesk/session_window');
const _codec = StandardMethodCodec();

Future<void> _runner(WidgetTester tester, String method, [Object? value]) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _window.name,
      _codec.encodeMethodCall(MethodCall(method, value)),
      (_) {},
    );

SessionWindowLaunch _launch(int id, {bool video = false}) =>
    SessionWindowLaunch(
      viewer: id,
      address: id == 8 ? '192.168.0.8' : '192.168.0.7',
      port: 53980,
      origin: null,
      settings: const DesktopSettings(),
      saved: false,
      displayName: id == 8 ? '设备 B' : '设备 A',
      videoEnabled: video,
    );

FileTransferWindowLaunch _fileLaunch(int id) => FileTransferWindowLaunch(
  session: _launch(id),
  localName: '本机测试',
  localDeviceCode: '262 065 167',
);

class _SlowFiles extends _Desktop {
  _SlowFiles(super.backend);
  final gate = Completer<void>();
  bool pending = false;
  @override
  Future<Object?> local(Map<String, Object?> req) async {
    if (req['operation'] == 'recent') {
      pending = true;
      await gate.future;
    }
    return super.local(req);
  }
}

Future<void> _beginFileTest(
  WidgetTester tester,
  _Desktop native,
  _Files backend,
  List<MethodCall> calls,
) async {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_window, (
    call,
  ) async {
    calls.add(call);
    return true;
  });
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _window,
      null,
    ),
  );
  await tester.binding.setSurfaceSize(const Size(1060, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final center = TransferCenter.withTransport(backend.request, backend.inspect);
  addTearDown(center.dispose);
  center.setDownloadRoot(r'C:\Downloads');
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexDeskTheme(Brightness.light),
      home: FileTransferDeckScreen(
        native: native,
        initial: _fileLaunch(7),
        transfers: center,
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.pump(TransferCenter.pollInterval);
}

void main() {
  testWidgets('close all asks again if a file tab arrived while confirming', (
    tester,
  ) async {
    final backend = _Files();
    backend.jobs[7] = [
      {'id': 7, 'label': 'test.txt', 'phase': 'transferring', 'size': 100},
    ];
    final calls = <MethodCall>[];
    await _beginFileTest(tester, _Desktop(backend), backend, calls);
    final close = _runner(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    await _runner(tester, 'addTab', _fileLaunch(8).encode());
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认关闭'));
    await tester.pumpAndSettle();
    expect(find.textContaining('确认关闭当前 2 个标签'), findsOneWidget);
    expect(calls.where((call) => call.method == 'tabClosed'), isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await close;
    expect(calls.where((call) => call.method == 'tabClosed'), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('file deck closing during history read', (tester) async {
    final backend = _Files();
    backend.jobs[7] = [
      {'id': 7, 'label': 'test.txt', 'phase': 'transferring', 'size': 100},
    ];
    final native = _SlowFiles(backend);
    final calls = <MethodCall>[];
    await _beginFileTest(tester, native, backend, calls);
    await tester.tap(find.byKey(const ValueKey('file-deck-add')));
    await tester.pumpAndSettle();
    expect(native.pending, isTrue);
    final closing = _runner(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    expect(find.text('关闭文件传输窗口？'), findsOneWidget);
    native.gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('从近期设备新建文件标签'), findsNothing);
    expect(find.text('确认关闭').hitTestable(), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await closing;
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('source switches while file form is open', (tester) async {
    final backend = _Files();
    final native = _Desktop(backend);
    final calls = <MethodCall>[];
    await _beginFileTest(tester, native, backend, calls);
    await tester.tap(find.byKey(const ValueKey('file-deck-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史设备'));
    await tester.pumpAndSettle();
    await _runner(tester, 'addTab', _fileLaunch(8).encode());
    await tester.pumpAndSettle();

    await tester.tap(find.text('打开文件标签'));
    await tester.pumpAndSettle();
    expect(calls.last.arguments, [7, '192.168.0.9', 53980, null]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('source removal cancels file form', (tester) async {
    final backend = _Files();
    final native = _Desktop(backend);
    final calls = <MethodCall>[];
    await _beginFileTest(tester, native, backend, calls);
    await tester.tap(find.byKey(const ValueKey('file-deck-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史设备'));
    await tester.pumpAndSettle();
    await _runner(tester, 'addTab', _fileLaunch(8).encode());
    await tester.pumpAndSettle();

    await _runner(tester, 'requestCloseTab', 7);
    await tester.pumpAndSettle();
    expect(find.text('打开文件标签'), findsNothing);
    expect(calls.where((c) => c.method == 'quickConnect'), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('picker follows opened and closed file tabs', (tester) async {
    final backend = _Files();
    final native = _Desktop(backend);
    final calls = <MethodCall>[];
    await _beginFileTest(tester, native, backend, calls);
    await tester.tap(find.byKey(const ValueKey('file-deck-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史设备'));
    await tester.pumpAndSettle();

    bool canSubmit() =>
        tester
            .widget<NdButton>(find.widgetWithText(NdButton, '打开文件标签'))
            .onPressed !=
        null;
    expect(canSubmit(), isTrue);
    final recent = FileTransferWindowLaunch(
      session: const SessionWindowLaunch(
        viewer: 9,
        address: '192.168.0.9',
        port: 53980,
        origin: null,
        settings: DesktopSettings(),
        saved: false,
        videoEnabled: false,
      ),
      localName: '本机测试',
    );
    await _runner(tester, 'addTab', recent.encode());
    await tester.pumpAndSettle();
    expect(find.text('标签已开'), findsOneWidget);
    expect(canSubmit(), isFalse);
    await _runner(tester, 'requestCloseTab', 9);
    await tester.pumpAndSettle();
    expect(find.text('标签已开'), findsNothing);
    expect(canSubmit(), isFalse);
    await tester.tap(find.text('历史设备'));
    await tester.pumpAndSettle();
    expect(canSubmit(), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final brightness in Brightness.values) {
    testWidgets('file tabs meet the content edge in ${brightness.name}', (
      tester,
    ) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_window, (_) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
      final backend = _Files();
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      center.setDownloadRoot(r'C:\Downloads');
      await tester.binding.setSurfaceSize(const Size(1060, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(brightness)
                .copyWith(platform: TargetPlatform.macOS),
            home: FileTransferDeckScreen(
              native: _Desktop(backend),
              initial: _fileLaunch(7),
              transfers: center,
            ),
          ),
        );
        await _runner(tester, 'addTab', _fileLaunch(8).encode());
        await _runner(tester, 'addTab', _fileLaunch(9).encode());
        await tester.pumpAndSettle();
        Finder keyed(String id) => find.byKey(ValueKey(id));
        final palette = NexDeskPalette.resolve(brightness);
        final header = keyed('file-deck-header');
        expect(tester.getSize(header).height, 38);
        expect(
          tester.widget<ColoredBox>(keyed('file-deck-tab-strip')).color,
          palette.fileTabStrip,
        );
        final active = keyed('file-deck-active-surface-9');
        final frame = keyed('file-deck-active-frame-9');
        final detail =
            tester.widget<DecoratedBox>(frame).decoration as BoxDecoration;
        expect(detail.color, palette.borderStrong);
        expect(
          detail.borderRadius,
          const BorderRadius.vertical(top: Radius.circular(NdRadius.md)),
        );
        final surface =
            tester.widget<DecoratedBox>(active).decoration as BoxDecoration;
        expect(surface.color, palette.bgCard);
        expect(tester.getRect(active).bottom, tester.getRect(header).bottom);
        for (final viewer in [7, 8, 9]) {
          final dot = find.descendant(
            of: keyed('file-deck-tab-$viewer'),
            matching: find.byType(NdStatusDot),
          );
          expect(tester.widget<NdStatusDot>(dot).color, palette.green);
        }
        expect(
          tester.getRect(keyed('file-deck-tab-7')).left,
          greaterThanOrEqualTo(76),
        );
        expect(tester.getSize(keyed('file-deck-separator-7')).height, 14);
        expect(keyed('file-deck-separator-8'), findsNothing);
        final activeLabel = find.descendant(
          of: active,
          matching: find.byType(Text),
        );
        expect(
          tester.widget<Text>(activeLabel.first).style!.fontWeight,
          FontWeight.w600,
        );
        await tester.tap(keyed('file-deck-tab-8'));
        await tester.pumpAndSettle();
        expect(keyed('file-deck-active-surface-8'), findsOneWidget);
        expect(keyed('file-deck-separator-7'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        center.dispose();
      }
    });
  }

  testWidgets('file deck tabs, task and log views, and confirmed close', (
    tester,
  ) async {
    final backend = _Files();
    final desktop = _Desktop(backend);
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_window, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
    await tester.binding.setSurfaceSize(const Size(1060, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final center = TransferCenter.withTransport(
      backend.request,
      backend.inspect,
    );
    center.setDownloadRoot(r'C:\Downloads');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light)
            .copyWith(platform: TargetPlatform.windows),
        home: FileTransferDeckScreen(
          native: desktop,
          initial: _fileLaunch(7),
          transfers: center,
        ),
      ),
    );
    await tester.pumpAndSettle();
    int visibleViewer() => tester
        .widget<DualPaneFileBrowser>(
          find.byWidgetPredicate(
            (widget) => widget is DualPaneFileBrowser && widget.visible,
          ),
        )
        .target
        .viewer;
    expect(visibleViewer(), 7);
    final prompt = _runner(tester, 'connectionPrompt', {
      'target': '工作站',
      'allowRemember': true,
    });
    await tester.pumpAndSettle();
    expect(find.text('记住密码'), findsOneWidget);
    await _runner(tester, 'savePasswords', false);
    await tester.pumpAndSettle();
    expect(find.text('记住密码'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await prompt;
    expect(find.text('本机测试 (262 065 167)'), findsOneWidget);
    expect(find.text('共享目录 · 下载与新建'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('file-deck-header'))).height,
      38,
    );

    Finder tabLabel(int viewer, String label) => find.descendant(
      of: find.byKey(ValueKey('file-deck-tab-$viewer')),
      matching: find.text(label),
    );
    await _runner(tester, 'tabShowDeviceCode', true);
    await tester.pumpAndSettle();
    expect(tabLabel(7, '192.168.0.7:53980'), findsOneWidget);
    await _runner(tester, 'addTab', _fileLaunch(8).encode());
    await tester.pumpAndSettle();
    expect(visibleViewer(), 8);
    expect(tabLabel(8, '192.168.0.8:53980'), findsOneWidget);
    await _runner(tester, 'tabShowDeviceCode', false);
    await tester.pumpAndSettle();
    expect(tabLabel(7, '设备 A'), findsOneWidget);
    expect(tabLabel(8, '设备 B'), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(480, 320));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('file-deck-add')).hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.binding.setSurfaceSize(const Size(1060, 720));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('file-deck-tab-7')));
    await tester.pumpAndSettle();
    expect(visibleViewer(), 7);
    desktop.hasHistory = false;
    await tester.tap(find.byKey(const ValueKey('file-deck-add')));
    await tester.pumpAndSettle();
    expect(find.text('连接新设备（文件传输）'), findsOneWidget);
    expect(find.text('9 位设备 ID（例如 731 048 295）'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    desktop.hasHistory = true;
    await tester.tap(find.byKey(const ValueKey('file-deck-add')));
    await tester.pumpAndSettle();
    expect(find.text('从近期设备新建文件标签'), findsOneWidget);
    await tester.tap(find.text('通过 ID / IP 添加 →'));
    await tester.pumpAndSettle();
    expect(find.text('连接新设备（文件传输）'), findsOneWidget);
    expect(find.text('记住密码'), findsNothing);
    expect(find.text('分组'), findsNothing);
    await tester.tap(find.text('← 从近期连接选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史设备'));
    await tester.pump();
    await tester.tap(find.text('打开文件标签'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'quickConnect');
    expect(calls.last.arguments, [7, '192.168.0.9', 53980, null]);

    await tester.tap(find.byKey(const ValueKey('file-deck-close-8')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('file-deck-tab-8')), findsNothing);
    expect(visibleViewer(), 7);
    expect(calls.last.arguments, 8);

    backend.jobs[7] = [
      {
        'id': 20,
        'label': '待传输.txt',
        'phase': 'transferring',
        'direction': 'upload',
        'bytes': 400,
        'size': 800,
        'elapsed_secs': 4,
      },
    ];
    await tester.pump(TransferCenter.pollInterval);
    expect(find.text('已传输'), findsOneWidget);
    expect(find.text('待传输.txt'), findsOneWidget);
    expect(find.text('4 秒'), findsOneWidget);
    await tester.tap(find.text('传输日志'));
    await tester.pumpAndSettle();
    expect(find.text('设备 A · 上传开始 · 待传输.txt'), findsOneWidget);
    expect(find.text('设备 B · 断开文件连接'), findsOneWidget);
    backend.jobs[7]!.addAll([
      {
        'id': 21,
        'label': '重复.txt',
        'direction': 'upload',
        'phase': 'skipped',
        'skipped': 1,
      },
      {
        'id': 22,
        'label': '批量',
        'direction': 'download',
        'phase': 'complete',
        'skipped': 2,
      },
      {
        'id': 25,
        'label': '目录',
        'direction': 'upload',
        'phase': 'complete',
        'skipped': 1,
        'omitted': 2,
        'verified_files': 3,
      },
    ]);
    await tester.pump(TransferCenter.pollInterval);
    expect(find.text('设备 A · 上传已跳过 · 重复.txt'), findsOneWidget);
    expect(find.textContaining('开始 · 重复.txt'), findsNothing);
    expect(find.text('设备 A · 下载完成（跳过 2 项） · 批量'), findsOneWidget);
    expect(find.text('设备 A · 上传完成（跳过 1 项，遗漏 2 项） · 目录'), findsOneWidget);
    backend.jobs[7]!.addAll([
      for (final direction in ['upload', 'download'])
        {
          'id': direction == 'upload' ? 23 : 24,
          'label': '$direction.txt',
          'direction': direction,
          'phase': 'failed',
          'error': 'disconnected',
          'commit_unconfirmed': true,
        },
    ]);
    await tester.pump(TransferCenter.pollInterval);
    expect(find.text('设备 A · 上传结果待核对 · upload.txt'), findsOneWidget);
    expect(find.text('设备 A · 下载结果待核对 · download.txt'), findsOneWidget);
    expect(find.textContaining('失败 · upload.txt'), findsNothing);
    expect(find.textContaining('已取消 · download.txt'), findsNothing);
    await tester.tap(find.text('传输列表'));
    await tester.pumpAndSettle();
    final resize = find.byKey(const ValueKey('file-transfer-panel-resize'));
    final before = tester.getTopLeft(resize).dy;
    await tester.drag(resize, const Offset(0, -54));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(resize).dy, lessThan(before));

    final requested = _runner(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    expect(find.text('关闭文件传输窗口？'), findsOneWidget);
    final blocked = _runner(tester, 'connectionPrompt', {
      'target': '工作站',
      'fingerprint': '01-02',
    });
    await tester.pumpAndSettle();
    expect(find.text('核对设备指纹'), findsNothing);
    await blocked;
    expect(find.textContaining('远程协助窗口继续运行'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await requested;
    expect(find.byKey(const ValueKey('file-deck-tab-7')), findsOneWidget);
    final close = _runner(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认关闭'));
    await tester.pumpAndSettle();
    await close;
    expect(
      calls
          .where((call) => call.method == 'tabClosed')
          .map((call) => call.arguments),
      [8, 7],
    );
    expect(find.byKey(const ValueKey('file-deck-tab-7')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    center.dispose();
  });

  testWidgets(
    'disconnected tabs queued during another close bypass confirmation',
    (tester) async {
      final backend = _Files();
      final preview = _ViewerPreview();
      final native = _Desktop(backend, preview: preview);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final closed = <int>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_window, (call) async {
        if (call.method == 'tabClosed') closed.add(call.arguments as int);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
      await tester.binding.setSurfaceSize(const Size(1060, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      center.setDownloadRoot(r'C:\Downloads');
      for (final viewer in [7, 8, 9]) {
        backend.jobs[viewer] = [
          {
            'id': viewer,
            'label': '任务 $viewer',
            'phase': 'transferring',
            'size': 100,
          },
        ];
      }
      await tester.pumpWidget(
        MaterialApp(
          home: FileTransferDeckScreen(
            native: native,
            initial: _fileLaunch(7),
            transfers: center,
          ),
        ),
      );
      await _runner(tester, 'addTab', _fileLaunch(8).encode());
      await _runner(tester, 'addTab', _fileLaunch(9).encode());
      await tester.pumpAndSettle();
      final first = _runner(tester, 'requestCloseTab', 7);
      await tester.pumpAndSettle();
      expect(find.text('关闭文件传输标签页？'), findsOneWidget);

      preview.statuses.addAll({8: 3, 9: 13});
      await _runner(tester, 'requestCloseTab', 9);
      await _runner(tester, 'requestCloseTab', 8);
      await _runner(tester, 'requestCloseTab', 9);
      expect(center.tasksFor(8).single.terminal, isFalse);
      expect(closed, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await first;

      expect(closed, [9, 8]);
      expect(find.byKey(const ValueKey('file-deck-tab-7')), findsOneWidget);
      expect(find.byKey(const ValueKey('file-deck-tab-8')), findsNothing);
      expect(find.byKey(const ValueKey('file-deck-tab-9')), findsNothing);
      expect(find.text('关闭文件传输标签页？'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      center.dispose();
    },
  );

  test('endpoint reuse requires a live manager with the same authenticated identity', () async {
    final backend = _Files();
    final preview = _ViewerPreview();
    final desktop = _Desktop(backend, preview: preview);
    final center = TransferCenter.withTransport(
      backend.request,
      backend.inspect,
    );
    final manager = FileSessionManager(
      desktop,
      center,
      onEnded: (_) {},
      localIdentity: () => (name: null, code: null),
    );
    addTearDown(center.dispose);
    addTearDown(manager.dispose);
    final session = (await manager.add(_launch(7)))!;
    FileSession? matching(String? key) =>
        manager.reusableSessionFor(session.target, identity: key);
    expect(matching(null), isNull);
    expect(matching('different'), isNull);
    expect(matching('verified'), same(session));
    desktop.identities[77] = 'different';
    final result = await manager.companionResult(_launch(77, video: true), 77);
    expect(result.issue, contains('设备身份'));
    expect(result.session, isNull);
    expect(desktop.companionRequests, isEmpty);
    desktop.identities[9] = 'different';
    expect(await manager.add(_launch(9)), isNull);
    expect(preview.stopped, [9]);
    expect(manager.sessionFor(session.target), same(session));
    preview.statuses[7] = 11;
    expect(matching('verified'), isNull);
    preview.statuses[7] = 2;
    backend.grant = CollaborationCapability.fileRead.bit;
    expect(
      matching('verified')?.capabilities,
      CollaborationCapability.fileRead.bit,
    );
    backend.grant = 0;
    expect(matching('verified'), isNull);
    expect(await manager.show(session), isFalse);
  });

  test('linked manager merges opens, survives closing the tab and expires with its parent', () async {
    final backend = _Files()..grant |= 0x200;
    final preview = _ViewerPreview()..statuses[7] = 9;
    final desktop = _Desktop(backend, preview: preview);
    final center = TransferCenter.withTransport(
      backend.request,
      backend.inspect,
    );
    final manager = FileSessionManager(
      desktop,
      center,
      onEnded: (_) {},
      localIdentity: () => (name: null, code: null),
    );
    addTearDown(center.dispose);
    addTearDown(manager.dispose);
    final source = _launch(77, video: true);
    final first = manager.companion(source, 77);
    final second = manager.companion(source, 77);
    expect(manager.availableSessions, FileSessionManager.maxSessions - 1);
    preview.statuses[7] = 2;
    final linked = (await first)!;
    expect(manager.availableSessions, FileSessionManager.maxSessions - 1);
    expect(await second, same(linked));
    linked.inWindow = true;
    manager.windowClosed(7);
    expect(await manager.companion(source, 77), same(linked));
    expect(desktop.companionRequests, [77]);
    expect(preview.stopped, isEmpty);
    desktop.identities[77] = 'another-peer';
    expect(
      manager.reusableSessionFor(linked.target, identity: 'verified'),
      isNull,
    );
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(preview.stopped, [7]);
    expect(manager.sessionFor(linked.target), isNull);
  });

  test('file center borrows only a live authenticated desktop generation and never stops it', () async {
    final backend = _Files();
    final preview = _ViewerPreview();
    final desktop = _Desktop(backend, preview: preview)..quick = 1;
    final center = TransferCenter.withTransport(
      backend.request,
      backend.inspect,
    );
    final manager = FileSessionManager(
      desktop,
      center,
      onEnded: (_) {},
      localIdentity: () => (name: null, code: null),
    );
    addTearDown(center.dispose);
    final source = _launch(77, video: true);
    expect(manager.quickDelivery(source, 77, 'different'), isNull);
    final borrowed = manager.quickDelivery(source, 77, 'verified')!;
    expect(manager.quickDelivery(source, 77, 'verified'), same(borrowed));
    expect(manager.availableSessions, FileSessionManager.maxSessions);
    expect(borrowed.quickAuthorization!(), isTrue);
    desktop.generation++;
    expect(borrowed.quickAuthorization!(), isFalse);
    desktop.quick = 0;
    expect(manager.quickDelivery(source, 77, 'verified'), isNull);
    manager.dispose();
    expect(preview.stopped, isEmpty);
  });

  test('pending file approval cannot be joined by a different peer using the same address', () async {
    final backend = _Files();
    final preview = _ViewerPreview()..statuses[7] = 9;
    final desktop = _Desktop(backend, preview: preview)
      ..identities[78] = 'another-peer';
    final center = TransferCenter.withTransport(
      backend.request,
      backend.inspect,
    );
    final manager = FileSessionManager(
      desktop,
      center,
      onEnded: (_) {},
      localIdentity: () => (name: null, code: null),
    );
    addTearDown(center.dispose);
    addTearDown(manager.dispose);
    final first = manager.companionResult(_launch(77, video: true), 77);
    final second = manager.companionResult(_launch(78, video: true), 78);
    preview.statuses[7] = 2;
    expect((await first).session?.viewer, 7);
    expect((await second).session, isNull);
    expect(desktop.companionRequests, [77]);
  });

  test(
    'a failed explicit request leaves the desktop intact and can be retried',
    () async {
      final backend = _Files();
      final preview = _ViewerPreview();
      final native = _Desktop(backend, preview: preview);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final manager = FileSessionManager(
        native,
        center,
        onEnded: (_) {},
        localIdentity: () => (name: null, code: null),
      );
      addTearDown(center.dispose);
      addTearDown(manager.dispose);
      final desktop = _launch(77, video: true);
      Future<CompanionConnectResult> request() => manager.companionResult(
        desktop,
        77,
        notify: false,
        requestAccess: true,
      );
      preview.statuses[7] = 49;
      final denied = await request();
      expect(denied.session, isNull);
      expect(denied.issue, contains('拒绝'));
      expect(preview.stopped, [7]);
      expect(manager.sessions, isEmpty);
      preview.statuses[7] = 2;
      backend.grant = CollaborationCapability.fileRead.bit;
      final approved = await request();
      expect(
        approved.session?.capabilities,
        CollaborationCapability.fileRead.bit,
      );
      expect(approved.session?.launch.videoEnabled, isFalse);
      expect((await request()).session, same(approved.session));
      expect(native.explicitRequests, [77, 77]);
      expect(native.companionRequests, isEmpty);
      expect(preview.stopped, [7]);
    },
  );

  test('a full viewer pool reports a connection issue and releases the pending slot', () async {
    final backend = _Files();
    final native = _Desktop(backend)..full = true;
    final center = TransferCenter.withTransport(
      backend.request,
      backend.inspect,
    );
    final notices = <String?>[];
    final manager = FileSessionManager(
      native,
      center,
      onEnded: notices.add,
      localIdentity: () => (name: null, code: null),
    );
    addTearDown(center.dispose);
    addTearDown(manager.dispose);
    for (var i = 0; i < 2; i++) {
      expect(await manager.companion(_launch(77, video: true), 77), isNull);
    }
    expect(notices, [
      NativeDesktop.viewerLimitMessage,
      NativeDesktop.viewerLimitMessage,
    ]);
    expect(native.companionRequests, [77, 77]);
    expect(manager.sessions, isEmpty);
    notices.clear();
    final remote = _launch(77, video: true);
    final failed = await manager.companionResult(remote, 77, notify: false);
    expect(failed.session, isNull);
    expect(failed.issue, NativeDesktop.viewerLimitMessage);
    expect(notices, isEmpty);
    native.full = false;
    final connected = await manager.companionResult(remote, 77);
    expect(connected.session, isNotNull);
    expect(connected.issue, isNull);
    expect(notices, isEmpty);
  });

  test(
    'a concurrent reuse cannot clear another file connection failure',
    () async {
      final backend = _Files();
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final notices = <String?>[];
      final manager = FileSessionManager(
        _Desktop(backend),
        center,
        onEnded: notices.add,
        localIdentity: () => (name: null, code: null),
      );
      addTearDown(center.dispose);
      addTearDown(manager.dispose);
      SessionWindowLaunch launch(int id, {bool video = false}) =>
          SessionWindowLaunch(
            viewer: id,
            address: '192.0.2.$id',
            port: 53980,
            origin: null,
            settings: const DesktopSettings(),
            saved: false,
            videoEnabled: video,
          );
      for (var id = 1; id <= 16; id++) {
        expect(await manager.add(launch(id)), isNotNull);
      }
      final results = await Future.wait([
        manager.companionResult(launch(17, video: true), 17, notify: false),
        manager.companionResult(launch(1, video: true), 1, notify: false),
      ]);
      expect(results.first.session, isNull);
      expect(results.first.issue, '文件连接数已达上限，请先断开一项。');
      expect(results.last.session?.viewer, 1);
      expect(results.last.issue, isNull);
      expect(notices, isEmpty);
    },
  );

  testWidgets(
    'file manager reopens after stale focus and clears a failed reopen',
    (tester) async {
      final backend = _Files();
      final native = _Desktop(backend);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final manager = FileSessionManager(
        native,
        center,
        onEnded: (_) {},
        localIdentity: () => (name: null, code: null),
      );
      final calls = <String>[];
      var canOpen = true;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_window, (call) async {
        calls.add(call.method);
        return call.method == 'open' && canOpen;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
      try {
        final session = (await manager.add(_launch(7)))!;
        expect(await manager.show(session), isTrue);
        expect(await manager.show(session), isTrue);
        expect(session.inWindow, isTrue);
        expect(calls, ['open', 'focus', 'open']);

        canOpen = false;
        expect(await manager.show(session), isFalse);
        expect(session.inWindow, isFalse);
        expect(calls, ['open', 'focus', 'open', 'focus', 'open']);
        canOpen = true;
        expect(await manager.show(session), isTrue);
        expect(calls.skip(5), ['open']);
      } finally {
        manager.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'four columns sort, hidden files are opt-in, and Shift selects a range',
    (tester) async {
      final native = _Files();
      final center = TransferCenter.withTransport(
        native.request,
        native.inspect,
      );
      center.setDownloadRoot(r'C:\Downloads');
      await tester.binding.setSurfaceSize(const Size(1060, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DualPaneFileBrowser(
              native: native,
              transfers: center,
              target: (viewer: 7, label: '设备 A'),
              capabilities: native.grant,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final label in ['名称', '大小', '类型', '修改时间']) {
        expect(find.text(label), findsNWidgets(2));
      }
      Finder row(String name) => find.byKey(ValueKey('file-row-true-$name'));
      double top(String name) => tester.getTopLeft(row(name)).dy;
      expect(row('.hidden.txt'), findsNothing);
      expect(top('a.txt'), lessThan(top('b.png')));
      await tester.tap(find.byKey(const ValueKey('file-sort-true-size')));
      await tester.pumpAndSettle();
      expect(top('b.png'), lessThan(top('a.txt')));
      await tester.tap(find.byKey(const ValueKey('file-sort-true-modified')));
      await tester.pumpAndSettle();
      expect(top('c.pdf'), lessThan(top('b.png')));
      await tester.tap(find.byKey(const ValueKey('file-sort-true-type')));
      await tester.pumpAndSettle();
      expect(top('c.pdf'), lessThan(top('a.txt')));
      await tester.tap(find.byKey(const ValueKey('file-sort-true-name')));
      await tester.pumpAndSettle();
      await tester.tapAt(
        tester.getTopLeft(row('a.txt')) + const Offset(28, 16),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(
        tester.getTopLeft(row('c.pdf')) + const Offset(28, 16),
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.textContaining('已选 3 个对象'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(
        tester.getTopLeft(row('b.png')) + const Offset(28, 16),
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.textContaining('已选 2 个对象'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('file-hidden-true')));
      await tester.pumpAndSettle();
      expect(row('.hidden.txt'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      center.dispose();
    },
  );

  testWidgets(
    'closing either session leaves the other viewer and its tasks alone',
    (tester) async {
      final backend = _Files();
      final native = _Desktop(backend);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final wall = WallController(native, onEnded: (_) {});
      final manager = FileSessionManager(
        native,
        center,
        onEnded: (_) {},
        localIdentity: () => (name: '本机测试', code: null),
      );
      final calls = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_window, (call) async {
        calls.add(call);
        if (call.method == 'requestClose') {
          manager.windowClosed(call.arguments as int);
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
      final remoteCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(_remoteWindow, (call) async {
        remoteCalls.add(call);
        return true;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(_remoteWindow, null),
      );
      try {
        final remote = _launch(77, video: true);
        wall.add(remote);
        final sibling = await manager.companion(remote, remote.viewer);
        expect(sibling?.viewer, 7);
        expect(native.companionRequests, [77]);
        await manager.show(sibling!);
        await manager.show(sibling);
        expect(calls.map((call) => call.method), ['open', 'focus']);
        final handoff = FileTransferWindowLaunch.decode(
          (calls.first.arguments as Map)['launch'] as String,
        );
        expect(handoff.session.videoEnabled, isFalse);
        expect(handoff.viewer, 7);
        backend.jobs[7] = [
          {'id': 20, 'label': '继续传输.txt', 'phase': 'transferring', 'size': 900},
        ];
        await tester.pump(TransferCenter.pollInterval);
        await wall.disconnect(wall.sessions.single);
        expect(native.preview.stopped, [77]);
        expect(center.tasksFor(7).single.terminal, isFalse);
        expect(manager.sessions.single.viewer, 7);

        wall.add(_launch(79, video: true));
        await manager.disconnect(sibling);
        expect(native.preview.stopped, [77, 7]);
        expect(wall.sessions.single.viewer, 79);
        expect(manager.sessions, isEmpty);
        expect(remoteCalls, isEmpty);
      } finally {
        wall.dispose();
        manager.dispose();
        center.dispose();
      }
    },
  );
}

class _Desktop extends MenuDesktopFixture {
  _Desktop(_Files backend, {super.preview}) : super(collaboration: backend);

  int generation = 0, quick = 0;
  final identities = <int, String>{};
  @override
  DesktopInfo inspect(int viewer) => DesktopInfo(
    identity: identities[viewer] ?? 'verified',
    generation: generation,
    quickFiles: quick,
  );

  final companionRequests = <int>[];
  final explicitRequests = <int>[];
  @override
  int requestCompanionFiles(int viewer) {
    explicitRequests.add(viewer);
    return 7;
  }

  bool full = false;
  bool hasHistory = true;
  @override
  bool get viewerPoolFull => full;

  @override
  bool get supportsDirectory => false;

  @override
  Future<Object?> local(Map<String, Object?> request) async =>
      request['operation'] == 'recent'
      ? [
          if (hasHistory)
            const {
              'label': '历史设备',
              'endpoint': '192.168.0.9:53980',
              'address': '192.168.0.9',
              'port': 53980,
            },
        ]
      : super.local(request);

  @override
  int connectCompanionFiles(int viewer) {
    companionRequests.add(viewer);
    return full ? 0 : 7;
  }
}

class _ViewerPreview extends MenuPreviewFixture {
  final statuses = <int, int>{};

  @override
  PreviewState inspect(int viewer) {
    final status = statuses[viewer];
    return status == null
        ? super.inspect(viewer)
        : PreviewState(status: status);
  }
}

class _Files extends MenuCollaborationFixture {
  _Files() {
    grant =
        CollaborationCapability.fileRead.bit |
        CollaborationCapability.fileWrite.bit;
  }

  final jobs = <int, List<Map<String, Object?>>>{};

  @override
  Map<String, Object?> inspect(int viewer) => {'tasks': jobs[viewer] ?? []};

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async => switch (request) {
    {'operation': 'list', 'remote': true} => {
      'ok': {
        'management': true,
        'entries': [
          for (final (name, size, time) in [
            ('a.txt', 320, 1700000200),
            ('b.png', 10, 1700000300),
            ('c.pdf', 50, 1700000100),
            ('.hidden.txt', 17, 1700000400),
          ])
            {'name': name, 'kind': 'file', 'size': size, 'modified_secs': time},
        ],
      },
    },
    {'operation': 'list', 'remote': false} => {
      'ok': {'entries': []},
    },
    _ => {'ok': null},
  };
}
