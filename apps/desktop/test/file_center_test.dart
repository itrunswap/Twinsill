import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/transfer/file_session_manager.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/transfer/transfer_page.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  testWidgets('file center fits its complete navigation in a 500 px window', (
    tester,
  ) async {
    final desktop = _HistoryDesktop();
    final center = TransferCenter(desktop);
    final files = _files(desktop, center);
    addTearDown(() async {
      files.dispose();
      center.dispose();
      await desktop.changes.close();
    });
    await tester.binding.setSurfaceSize(const Size(500, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    desktop.entries.add(_entry(1, '项目资料.zip'));
    const device = RecentDevice(
      endpoint: '192.168.2.25:53980',
      address: '192.168.2.25',
      port: 53980,
      label: '办公室电脑',
      remembered: true,
    );
    RecentDevice? opened;
    await tester.pumpWidget(
      _app(
        files,
        center,
        devices: const [FileCenterDevice(device, online: true)],
        connectDevice: (item, {required openWindow}) async {
          expect(openWindow, isTrue);
          opened = item;
          return null;
        },
      ),
    );
    await tester.pumpAndSettle();
    final history = find.byKey(const ValueKey('file-center-history'));
    final label = find.descendant(of: history, matching: find.text('传输记录'));
    expect(label.hitTestable(), findsOneWidget);
    expect(
      tester.renderObject<RenderParagraph>(label).didExceedMaxLines,
      isFalse,
    );
    await tester.tap(history);
    await tester.pumpAndSettle();
    expect(find.text('项目资料.zip'), findsOneWidget);
    await tester.tap(find.text('设备列表'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('file-center-device-search')),
      findsOneWidget,
    );
    await tester.tap(find.text(device.label));
    expect(opened, device);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'file center reads prior records and refreshes after another window commits',
    (tester) async {
      final desktop = _HistoryDesktop();
      final center = TransferCenter(desktop);
      final files = _files(desktop, center);
      addTearDown(() async {
        files.dispose();
        center.dispose();
        await desktop.changes.close();
      });
      await tester.binding.setSurfaceSize(const Size(1160, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      desktop.entries.add(_entry(1, '项目资料.zip'));

      await tester.pumpWidget(_app(files, center));
      await tester.pumpAndSettle();
      final history = find.byKey(const ValueKey('file-center-history'));
      expect(
        find.descendant(of: history, matching: find.text('1')),
        findsOneWidget,
      );
      await tester.tap(find.text('查看发送记录'));
      await tester.pumpAndSettle();
      for (final value in [
        '文件名',
        '设备',
        '大小',
        '状态',
        '操作',
        '项目资料.zip',
        '工作站',
        '2 KB',
        '传输成功',
      ]) {
        expect(find.text(value), findsOneWidget);
      }
      expect(find.byTooltip('下载'), findsOneWidget);
      expect(find.widgetWithText(NdButton, '打开目录'), findsOneWidget);

      desktop.entries.insert(
        0,
        _entry(
          2,
          '刚发送的报告.txt',
          direction: 'upload',
          status: 'failed',
          directory: 'unavailable-source',
        ),
      );
      desktop.changes.add(1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pumpAndSettle();
      expect(find.text('刚发送的报告.txt'), findsOneWidget);
      expect(find.text('传输失败'), findsOneWidget);
      expect(find.byTooltip('上传'), findsOneWidget);
      expect(
        find.descendant(of: history, matching: find.text('2')),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(NdButton, '打开目录').first);
      await tester.pumpAndSettle();
      expect(find.text('无法打开文件所在目录。'), findsOneWidget);
      expect(find.text('无法打开接收文件夹。'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(_app(files, center));
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(find.text('刚发送的报告.txt'), findsOneWidget);
      final clear = find.byKey(const ValueKey('file-history-clear'));
      await tester.tap(clear);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(desktop.cleared, 0);
      await tester.tap(clear);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('file-history-confirm-clear')),
      );
      await tester.pumpAndSettle();
      expect(desktop.cleared, 1);
      expect(find.text('暂无传输记录'), findsOneWidget);
      expect(
        find.descendant(of: history, matching: find.text('0')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('history distinguishes skipped and partial transfers', (
    tester,
  ) async {
    final desktop = _HistoryDesktop();
    final center = TransferCenter(desktop);
    final files = _files(desktop, center);
    addTearDown(() async {
      files.dispose();
      center.dispose();
      await desktop.changes.close();
    });
    desktop.entries.addAll([
      _entry(2, 'skipped.txt', status: 'skipped'),
      _entry(1, 'partial.txt', status: 'partial'),
    ]);
    await tester.binding.setSurfaceSize(const Size(1160, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_app(files, center));
    await tester.tap(find.byKey(const ValueKey('file-center-history')));
    await tester.pumpAndSettle();
    expect(find.text('传输成功'), findsNothing);
    final badges = tester.widgetList<NdBadge>(find.byType(NdBadge));
    expect(
      badges.singleWhere((b) => b.label == '已跳过').tone,
      NdBadgeTone.neutral,
    );
    expect(
      badges.singleWhere((b) => b.label == '部分完成').tone,
      NdBadgeTone.amber,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'offline and read-only recipients are unchecked before clearing a sent draft',
    (tester) async {
      final desktop = MenuDesktopFixture(
        collaboration: _RecipientPermissions(),
      );
      final sent = <int>[];
      final center = TransferCenter.withTransport((viewer, request) async {
        if (request['operation'] == 'upload_path') sent.add(viewer);
        return {
          'ok': {'task': viewer},
        };
      }, (_) => const {});
      final files = _files(desktop, center);
      final devices = [
        for (final id in [1, 2, 3])
          RecentDevice(
            endpoint: '192.168.0.$id:53980',
            address: '192.168.0.$id',
            port: 53980,
            label: '工作站 $id',
            remembered: false,
          ),
      ];
      final field = [
        for (final device in devices)
          find.widgetWithText(NdCheckbox, device.label),
      ];
      Widget screen({bool firstOnline = true}) => _app(
        files,
        center,
        devices: [
          for (final (index, device) in devices.indexed)
            FileCenterDevice(device, online: index != 0 || firstOnline),
        ],
        connectDevice: (device, {required openWindow}) => files.add(
          SessionWindowLaunch(
            viewer: devices.indexOf(device) + 1,
            address: device.address,
            port: device.port,
            origin: null,
            settings: const DesktopSettings(),
            saved: false,
            videoEnabled: false,
          ),
        ),
      );
      const channel = MethodChannel('dev.nexdesk/m1_texture');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async =>
            call.method == 'selectFiles' ? [r'C:\report.txt'] : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.binding.setSurfaceSize(const Size(1160, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(screen());
        await tester.tap(find.text('添加文件'));
        await tester.pumpAndSettle();
        for (final checkbox in field) {
          await tester.tap(checkbox);
        }
        await tester.pumpAndSettle();
        expect(find.text('已选中 3 项'), findsOneWidget);

        await tester.pumpWidget(screen(firstOnline: false));
        final offline = tester.widget<NdCheckbox>(field.first);
        expect(offline.onChanged, isNull);
        expect(offline.value, isFalse);
        expect(find.text('已选中 2 项'), findsOneWidget);

        final send = find.byKey(const ValueKey('file-center-confirm-send'));
        await tester.ensureVisible(send);
        await tester.tap(send);
        await tester.pumpAndSettle();
        expect(sent, [3]);
        expect(tester.widget<NdCheckbox>(field[1]).value, isFalse);
        expect(find.text('已选中 0 项'), findsOneWidget);
        expect(
          find.byKey(const ValueKey(('file-center-path', r'C:\report.txt'))),
          findsNothing,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        files.dispose();
        center.dispose();
      }
    },
  );

  testWidgets('system drops stage both files and folders and stay editable', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync(
      'twinsill-file-center-',
    );
    final folder = Directory('${directory.path}/送出目录')..createSync();
    final file = File('${directory.path}/送出文本.txt')
      ..writeAsStringSync('sample');
    final center = TransferCenter(null);
    final files = _files(null, center);
    addTearDown(() {
      files.dispose();
      center.dispose();
      directory.deleteSync(recursive: true);
    });
    await tester.binding.setSurfaceSize(const Size(620, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const channel = MethodChannel('dev.nexdesk/m1_texture');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(_app(files, center, brightness: Brightness.dark));
    await tester.pumpAndSettle();
    final zone = find.byType(NdDropZone);
    final position = tester.getCenter(zone);
    Future<void> event(String method, Object? args) =>
        messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, args),
          ),
          (_) {},
        );
    final point = [position.dx, position.dy];
    await event('fileDrag', point);
    await tester.pump();
    expect(tester.widget<NdDropZone>(zone).highlighted, isTrue);
    await tester.runAsync(() async {
      await event('filesDropped', {
        'position': point,
        'paths': [file.path, folder.path],
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(tester.widget<NdDropZone>(zone).highlighted, isFalse);
    final stagedFolder = find.widgetWithText(NdButton, '送出目录');
    expect(tester.widget<NdButton>(stagedFolder).glyph, NdGlyph.folder);
    expect(find.text('送出文本.txt'), findsOneWidget);
    await tester.tap(stagedFolder);
    await tester.pump();
    expect(find.text('送出目录'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

Widget _app(
  FileSessionManager files,
  TransferCenter center, {
  Brightness brightness = Brightness.light,
  List<FileCenterDevice> devices = const [],
  FileCenterConnect? connectDevice,
}) => MaterialApp(
  theme: nexdeskTheme(brightness),
  home: Scaffold(
    body: TransferPage(
      files: files,
      transfers: center,
      devices: devices,
      connectDevice: connectDevice ?? (_, {required openWindow}) async => null,
      connectAddress: (_) async => null,
    ),
  ),
);

FileSessionManager _files(NativeDesktop? native, TransferCenter center) =>
    FileSessionManager(
      native,
      center,
      onEnded: (_) {},
      localIdentity: () => (name: null, code: null),
    );

Map<String, Object?> _entry(
  int id,
  String name, {
  String direction = 'download',
  String status = 'complete',
  String directory = r'C:\Downloads',
}) => {
  'id': id,
  'file_name': name,
  'device_id': '123456789',
  'device_label': '工作站',
  'direction': direction,
  'size_bytes': 2000,
  'status': status,
  'local_path': directory,
};

class _RecipientPermissions extends MenuCollaborationFixture {
  @override
  ToolbarState toolbarState(int viewer) => (
    grant:
        CollaborationCapability.fileRead.bit |
        (viewer == 2 ? 0 : CollaborationCapability.fileWrite.bit),
    volume: 0,
  );
}

class _HistoryDesktop extends MenuDesktopFixture {
  final entries = <Map<String, Object?>>[];
  final changes = StreamController<int>.broadcast();
  int cleared = 0;

  @override
  Stream<int> transferHistoryChanges() => changes.stream;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    final before = request['before_id'] as int?;
    switch (request['operation']) {
      case 'transfer_history_count':
        return entries.length;
      case 'list_transfer_history':
        return entries
            .where((entry) => before == null || (entry['id'] as int) < before)
            .take(request['limit'] as int)
            .toList();
      case 'clear_transfer_history':
        cleared++;
        entries.clear();
        return null;
      default:
        return super.local(request);
    }
  }
}
