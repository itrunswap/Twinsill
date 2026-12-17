import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/settings/settings_page.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/transfer/host_transfer_notice.dart';
import 'package:twinsill_desktop/transfer/host_transfer_notice_window.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

import '../test_support/session_menu_fixture.dart';

const _path = r'E:\desk';
const _channel = MethodChannel('dev.nexdesk/host_notice_window');
const _progress = ValueKey('host-file-progress');
const _noticeSetting = '传输文件时显示桌面通知';

HostTransferActivity _event(
  String phase, {
  int transfer = 1,
  String direction = 'incoming',
  String file = '21Life.zip',
  String directory = _path,
}) => HostTransferActivity.tryParse({
  'event': 'file_transfer_activity',
  'session': 12,
  'transfer': transfer,
  'direction': direction,
  'phase': phase,
  'peer': 'Workstation',
  'peer_code': '817715272',
  'file_name': file,
  'host_path': '$directory\\$file',
  'host_directory': directory,
  'bytes': phase == 'complete' ? 100 : 37,
  'size': 100,
})!;

Future<void> _mount(
  WidgetTester tester,
  HostTransferNoticeController controller, {
  Brightness brightness = Brightness.light,
  VoidCallback? onBody,
}) async {
  final mode = ValueNotifier(
    brightness == Brightness.light ? ThemeMode.light : ThemeMode.dark,
  );
  addTearDown(mode.dispose);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexDeskTheme(brightness),
      home: Scaffold(
        body: HostTransferNoticeHost(
          controller: controller,
          themeMode: mode,
          child: Align(
            alignment: Alignment.topLeft,
            child: NdButton(onPressed: onBody, child: const Text('主窗口操作')),
          ),
        ),
      ),
    ),
  );
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets(
      'progress colors and non-blocking controls in ${brightness.name}',
      (tester) async {
        final aborted = <int>[];
        var bodyClicks = 0;
        final controller = HostTransferNoticeController(abort: aborted.add);
        await _mount(
          tester,
          controller,
          brightness: brightness,
          onBody: () => bodyClicks++,
        );

        controller.receive(_event('open'));
        await tester.pump();
        final bar = find.byType(LinearProgressIndicator);
        final p = tester.element(bar).nd;
        expect(tester.widget<LinearProgressIndicator>(bar).color, p.accent);
        expect(find.text('Workstation 正在传入：21Life.zip'), findsOneWidget);
        expect(find.text('37%'), findsOneWidget);
        expect(find.text(r'路径：E:\desk\21Life.zip'), findsOneWidget);
        await tester.tap(find.text('主窗口操作'));
        expect(bodyClicks, 1);

        await tester.tap(find.byTooltip('隐藏传输进度'));
        await tester.pump();
        expect(find.byKey(_progress), findsNothing);
        expect(aborted, isEmpty);
        controller.receive(_event('progress'));
        await tester.pump();
        expect(find.byKey(_progress), findsNothing);

        controller.receive(_event('open', transfer: 2, direction: 'outgoing'));
        await tester.pump();
        expect(tester.widget<LinearProgressIndicator>(bar).color, p.amber);
        expect(find.text('Workstation 正在传出：21Life.zip'), findsOneWidget);
        await tester.tap(find.text('中止'));
        expect(aborted, [12]);
        controller.receive(
          _event('canceled', transfer: 2, direction: 'outgoing'),
        );
        await tester.pump();
        expect(find.byKey(_progress), findsNothing);
        expect(find.textContaining('已接收'), findsNothing);
      },
    );
  }

  testWidgets('receive completions aggregate and open the reported directory', (
    tester,
  ) async {
    final opened = <String>[];
    final controller = HostTransferNoticeController(
      abort: (_) {},
      openDirectory: (path) async {
        opened.add(path);
        return true;
      },
    );
    await _mount(tester, controller);
    controller.receive(_event('complete'));
    await tester.pump();
    expect(find.text('已接收 1 个文件'), findsOneWidget);
    controller.receive(_event('complete', transfer: 2, file: 'notes.txt'));
    controller.receive(_event('complete', transfer: 2, file: 'notes.txt'));
    await tester.pump();
    expect(find.text('已接收 2 个文件'), findsOneWidget);
    expect(find.text('文件来源：Workstation'), findsOneWidget);
    expect(find.text('设备代码：817 715 272'), findsOneWidget);
    expect(find.text('存放路径：$_path'), findsOneWidget);
    const nested = r'E:\desk\reports';
    controller.receive(_event('complete', transfer: 3, directory: nested));
    await tester.pump();
    expect(find.text('已接收 3 个文件'), findsOneWidget);
    expect(find.text('最近存放路径：$nested'), findsOneWidget);
    await tester.tap(find.text('打开文件夹'));
    await tester.pump();
    expect(opened, [nested]);
    expect(find.textContaining('已接收'), findsNothing);

    controller.receive(_event('complete', transfer: 4));
    await tester.pump();
    expect(find.text('已接收 1 个文件'), findsOneWidget);
    await tester.tap(find.text('好的'));
    await tester.pump();
    expect(find.textContaining('已接收'), findsNothing);
  });

  testWidgets('outgoing completion fades after 3.5 seconds', (tester) async {
    final controller = HostTransferNoticeController(abort: (_) {});
    await _mount(tester, controller);
    controller.receive(_event('complete', direction: 'outgoing'));
    await tester.pump();
    final sent = find.text('已向 Workstation 传出「21Life.zip」');
    expect(sent, findsOneWidget);
    expect(find.text('好的'), findsNothing);
    await tester.pump(const Duration(milliseconds: 3499));
    expect(
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity,
      1,
    );
    await tester.pump(const Duration(milliseconds: 1));
    expect(
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity,
      0,
    );
    await tester.pump(NdMotion.feedback);
    expect(sent, findsNothing);
  });

  testWidgets('hidden popup measures its content and sends window actions', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    await tester.binding.setSurfaceSize(const Size(356, 1));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const HostTransferNoticeWindow());
    expect(calls.single.method, 'ready');

    final file = _event('complete');
    final notices = HostTransferNotices(
      received: file,
      receivedCount: 1,
      receivedDirectory: file.hostDirectory,
    );
    const codec = StandardMethodCodec();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await messenger.handlePlatformMessage(
      _channel.name,
      codec.encodeMethodCall(
        MethodCall('snapshot', {
          'revision': 1,
          'theme': 'dark',
          'notices': notices.toJson(),
        }),
      ),
      null,
    );
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    final size = calls.last;
    expect(size.method, 'size');
    expect(size.arguments['revision'], 1);
    final height = size.arguments['height'] as int;
    expect(height, greaterThan(100));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.binding.setSurfaceSize(Size(356, height.toDouble()));
    await tester.pump();
    await tester.tap(find.text('打开文件夹'));
    expect(calls.last.method, 'action');
    expect(calls.last.arguments, {'action': 'openDirectory', 'id': file.id});
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'disabled notices neither update the window nor render a fallback',
    (tester) async {
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      final controller = HostTransferNoticeController(
        abort: (_) {},
        enabled: false,
      );
      await _mount(tester, controller);
      controller.receive(_event('open'));
      controller.receive(_event('complete'));
      await tester.pump();
      expect(calls, isEmpty);
      expect(find.byKey(_progress), findsNothing);

      controller.enabled = true;
      controller.receive(_event('open', transfer: 2));
      await tester.pump();
      expect(calls.single.method, 'present');
      expect(calls.single.arguments['notices']['progress']['session'], 12);
      expect(find.byKey(_progress), findsNothing);
      controller.enabled = false;
      await tester.pump();
      expect(calls.last.arguments['notices'], isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('host rebuilds only resend the notice when a source changes', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    final controller = HostTransferNoticeController(abort: (_) {})
      ..receive(_event('open'));
    final replacement = HostTransferNoticeController(abort: (_) {})
      ..receive(_event('open', transfer: 2));
    final theme = ValueNotifier(ThemeMode.light);
    addTearDown(controller.dispose);
    addTearDown(replacement.dispose);
    addTearDown(theme.dispose);

    Future<void> rebuild(HostTransferNoticeController source, String label) =>
        tester.pumpWidget(
          MaterialApp(
            home: HostTransferNoticeHost(
              controller: source,
              themeMode: theme,
              child: Text(label),
            ),
          ),
        );

    await rebuild(controller, 'original');
    expect(calls.single.method, 'present');
    await rebuild(controller, 'rebuild');
    expect(calls, hasLength(1));

    theme.value = ThemeMode.dark;
    await tester.pump();
    expect(calls, hasLength(2));
    expect(calls.last.arguments['theme'], 'dark');

    await rebuild(replacement, 'replacement');
    expect(calls, hasLength(3));
    expect(calls.last.arguments['notices']['progress']['transfer'], 2);
    controller.receive(_event('progress'));
    await tester.pump();
    expect(calls, hasLength(3));

    replacement.receive(_event('progress', transfer: 2));
    await tester.pump();
    expect(calls, hasLength(4));
    expect(calls.last.arguments['revision'], 4);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('security settings save and reload the host notice switch', (
    tester,
  ) async {
    var preferences = const WorkspacePreferences();
    final saved = <Map<String, Object?>>[];
    final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
      ..loading = false;
    addTearDown(host.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, update) => SettingsPage(
              category: SettingsCategory.security,
              onCategory: (_) {},
              preferences: preferences,
              host: host,
              saving: false,
              onSave: (value) async {
                saved.add(value.toJson());
                update(
                  () => preferences = WorkspacePreferences.fromJson(
                    value.toJson(),
                  ),
                );
              },
              onReceiverChanged: (_) async {},
              onResetPresets: () {},
              onSaveProxy: (_, _) async => false,
              onTemporaryPassword: () {},
            ),
          ),
        ),
      ),
    );
    final toggle = find.byWidgetPredicate(
      (widget) => widget is NdSwitch && widget.label == _noticeSetting,
    );
    final privacy = find.byWidgetPredicate(
      (widget) => widget is NdSectionCard && widget.title == '隐私与防护',
    );
    expect(find.descendant(of: privacy, matching: toggle), findsOneWidget);
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<NdSwitch>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(
      saved.single[WorkspacePreferences.hostFileTransferNoticeKey],
      isFalse,
    );
    expect(tester.widget<NdSwitch>(toggle).value, isFalse);
  });
}
