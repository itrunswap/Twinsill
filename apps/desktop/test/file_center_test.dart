import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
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
  testWidgets(
    'stable revisions avoid full task polls and new owners get a snapshot',
    (tester) async {
      var revision = 1;
      var reads = 0;
      final center = TransferCenter.withTransport(
        (_, _) async => <String, Object?>{},
        (_) {
          reads++;
          return {'tasks': <Object?>[]};
        },
        revision: (_) => revision,
      );
      const targets = [(viewer: 42, label: 'PC')];
      center.setSessions('one', targets);
      await tester.pump(TransferCenter.pollInterval * 3);
      expect(reads, 1);
      revision++;
      await tester.pump(TransferCenter.pollInterval);
      expect(reads, 2);
      center.setSessions('two', targets);
      expect(reads, 3);
      center.dispose();
    },
  );

  testWidgets(
    'unchanged revision confirms a missing job without a second decode',
    (tester) async {
      var revision = 1;
      var reads = 0;
      final center = TransferCenter.withTransport(
        (_, _) async => <String, Object?>{},
        (_) {
          reads++;
          return {
            'tasks': [
              if (revision == 1) {'id': 1, 'phase': 'transferring'},
            ],
          };
        },
        revision: (_) => revision,
      );
      center.setSessions('one', const [(viewer: 42, label: 'PC')]);
      revision++;
      await tester.pump(TransferCenter.pollInterval);
      expect(center.tasks.single.terminal, isFalse);
      await tester.pump(TransferCenter.pollInterval);
      expect(center.tasks.single.error, 'disconnected');
      expect(reads, 2);
      center.dispose();
    },
  );

  testWidgets(
    'covers and list rows retain offline identity without repeating IDs',
    (tester) async {
      final center = TransferCenter(null);
      final files = _files(null, center);
      addTearDown(() {
        files.dispose();
        center.dispose();
      });
      final devices = [
        for (final (id, name) in [
          ('471572429', 'ThinkPad'),
          ('123456789', null),
        ])
          FileCenterDevice(
            RecentDevice.fromDirectory({
              'device': id,
              'label': id,
              'origin': 'https://example.test',
              'host_name': name,
              'host_os': 'linux',
            }),
            online: false,
          ),
      ];
      await tester.pumpWidget(
        _app(files, center, devices: devices, brightness: Brightness.dark),
      );
      await tester.pumpAndSettle();
      expect(find.byType(NdDeviceCover), findsNWidgets(2));
      expect(find.text('ThinkPad'), findsOneWidget);
      expect(find.text('471 572 429'), findsOneWidget);
      expect(find.text('123 456 789'), findsOneWidget);
      expect(find.text('Linux'), findsNWidgets(2));
      expect(
        tester.widget<Text>(find.text('Linux').first).style?.color,
        const Color(0xFF8E97A8).withValues(alpha: .9),
      );
      expect(find.text('双栏'), findsNWidgets(2));
      await tester.tap(find.text('ThinkPad'));
      await tester.pumpAndSettle();
      expect(find.text('已选'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('file-center-view-list')));
      await tester.pumpAndSettle();
      expect(find.byType(NdDeviceCover), findsNothing);
      expect(find.text('ThinkPad'), findsOneWidget);
      expect(find.text('471 572 429 · 离线'), findsOneWidget);
      expect(find.textContaining('123 456 789'), findsOneWidget);
      expect(find.text('离线'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is NdIcon && w.glyph == NdGlyph.terminal,
        ),
        findsNWidgets(2),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('file center uses the workspace surfaces in $brightness', (
      tester,
    ) async {
      final center = TransferCenter(null);
      final files = _files(null, center);
      addTearDown(() {
        files.dispose();
        center.dispose();
      });
      await tester.pumpWidget(
        _app(files, center, brightness: brightness, devices: _devices(2)),
      );
      await tester.pumpAndSettle();
      final workspace = find.byKey(const ValueKey('file-center-workspace'));
      final context = tester.element(workspace);
      final palette = context.nd;
      final background = Theme.of(context).scaffoldBackgroundColor;
      expect(tester.widget<ColoredBox>(workspace).color, background);
      final surface = find.byKey(const ValueKey('file-center-drop-surface'));
      final drop = tester.widget<NdDropZone>(surface);
      expect(drop.minHeight, 164);
      expect(drop.label, '将文件或文件夹拖放到此处');
      expect(drop.subtitle, '点击选择文件，或一次拖入多个项目');
      expect(
        tester.widget<Text>(find.text(drop.subtitle!)).style?.color,
        palette.textSecondary,
      );
      final address = find.widgetWithText(NdCard, '发送给指定设备');
      final left = tester.getRect(surface);
      final right = tester.getRect(address);
      expect(left.right, lessThan(right.left));
      expect(left.top, right.top);
      expect(left.height, right.height);
      expect(left.width / right.width, closeTo(58 / 42, .001));
      expect(find.byType(NdFilterPill), findsNWidgets(3));

      final all = find.widgetWithText(NdFilterPill, '全部');
      expect(tester.widget<NdFilterPill>(all).selected, isTrue);
      await tester.tap(find.widgetWithText(NdFilterPill, '在线'));
      await tester.pumpAndSettle();
      expect(tester.widget<NdFilterPill>(all).selected, isFalse);
      final history = find.widgetWithText(NdSegmented<String>, '传输记录');
      expect(history, findsOneWidget);
      await tester.tap(find.text('传输记录'));
      await tester.pumpAndSettle();
      expect(tester.widget<ColoredBox>(workspace).color, background);
      expect(tester.widget<NdFilterPill>(all).selected, isTrue);
      expect(find.text('打开本地下载目录'), findsOneWidget);
      expect(find.text('下载目录'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final size in [const Size(1000, 650), const Size(952, 580)]) {
    testWidgets(
      'full-width device workbench keeps staging and send fixed at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final center = TransferCenter.withTransport(
          (_, _) async => const {},
          (_) => const {},
        );
        final files = _files(null, center);
        addTearDown(() {
          files.dispose();
          center.dispose();
        });
        final devices = _devices(32);
        final opened = <RecentDevice>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('dev.nexdesk/m1_texture'),
          (call) async => call.method == 'selectFiles'
              ? [for (var i = 0; i < 8; ++i) 'C:/folder/report-$i.zip']
              : null,
        );
        await tester.pumpWidget(
          _app(
            files,
            center,
            shell: true,
            devices: devices,
            connectDevice: (device, {required openWindow, batch}) async {
              expect(openWindow, isTrue);
              opened.add(device);
              return null;
            },
          ),
        );
        await tester.pumpAndSettle();
        Finder tile(int index) =>
            find.byKey(ValueKey(('file-center-select', devices[index].target)));
        final first = tester.getRect(tile(0));
        final second = tester.getRect(tile(1));
        expect(first.top, second.top);
        expect(first.right, lessThan(second.left));
        final third = tester.getRect(tile(2));
        expect(third.top, first.top);
        expect(third.width, closeTo(first.width, .001));
        expect(second.right, lessThan(third.left));
        expect(tester.getTopLeft(tile(3)).dy, greaterThan(first.bottom));
        expect(find.byType(NdDeviceCollectionToolbar), findsOneWidget);
        expect(find.byType(NdViewModeToggle), findsOneWidget);
        expect(find.byType(NdDeviceCollection), findsOneWidget);
        for (var index = 0; index < 3; index++) {
          final button = find.byKey(
            ValueKey(('file-center-open', devices[index].target)),
          );
          expect(button.hitTestable(), findsOneWidget);
          expect(
            tester.getRect(tile(index)).contains(tester.getBottomRight(button)),
            isTrue,
          );
        }
        expect(find.text('设备列表'), findsNothing);
        expect(find.text(devices.first.label), findsOneWidget);
        final cover = find.descendant(
          of: tile(0),
          matching: find.byType(NdDeviceCover),
        );
        expect(tester.getSize(cover).height, 74);
        expect(tester.widget<NdDeviceCover>(cover).statusLabel, '已连双栏');
        expect(
          tester.widget<NdDeviceCover>(cover).statusTone,
          NdBadgeTone.blue,
        );
        expect(find.text('聚焦'), findsOneWidget);
        expect(find.text('已选'), findsNothing);
        for (final index in [2, 3]) {
          expect(
            tester.widget<Semantics>(tile(index)).properties.enabled,
            isFalse,
          );
          await tester.ensureVisible(tile(index));
          await tester.pumpAndSettle();
          await tester.tap(tile(index));
          await tester.pumpAndSettle();
          expect(
            tester.widget<Semantics>(tile(index)).properties.selected,
            isFalse,
          );
        }
        final open = find.byKey(
          ValueKey(('file-center-open', devices.first.target)),
        );
        await tester.drag(tile(3), const Offset(0, 300));
        await tester.pumpAndSettle();
        await tester.tap(open);
        await tester.pumpAndSettle();
        expect(opened, [devices.first.device]);
        expect(tester.widget<Semantics>(tile(0)).properties.selected, isFalse);
        await tester.tap(tile(0));
        await tester.pumpAndSettle();
        expect(tester.widget<Semantics>(tile(0)).properties.selected, isTrue);
        expect(find.text('已选'), findsOneWidget);
        final card = find
            .descendant(of: tile(0), matching: find.byType(Container))
            .first;
        final decoration =
            tester.widget<Container>(card).foregroundDecoration!
                as BoxDecoration;
        expect((decoration.border! as Border).top.width, 1.5);
        expect(tester.getRect(tile(0)), first);
        await tester.tap(find.text('添加文件'));
        await tester.pumpAndSettle();
        final send = find.byKey(const ValueKey('file-center-confirm-send'));
        final drop = find.byKey(const ValueKey('file-center-drop'));
        final footer = tester.getRect(send);
        final band = tester.getRect(drop);
        expect(send.hitTestable(), findsOneWidget);
        expect(footer.bottom, lessThanOrEqualTo(size.height));
        expect(footer.top, greaterThan(size.height - 64));
        expect(find.text('8 项 → 1 台设备'), findsOneWidget);
        expect(find.text('待发送 · 8 项'), findsOneWidget);
        expect(
          tester.getSize(find.widgetWithText(NdCard, '发送给指定设备')).height,
          band.height,
        );
        await tester.drag(tile(0), const Offset(0, -450));
        await tester.pumpAndSettle();
        expect(tile(0).hitTestable(), findsNothing);
        expect(tester.getRect(send), footer);
        expect(tester.getRect(drop), band);
        await tester.tap(find.widgetWithText(NdFilterPill, '已连双栏'));
        await tester.pumpAndSettle();
        expect(tile(0), findsOneWidget);
        expect(tile(1), findsNothing);
        await tester.tap(find.widgetWithText(NdFilterPill, '在线'));
        await tester.pumpAndSettle();
        expect(tile(1), findsOneWidget);
        expect(tile(2), findsNothing);
        final search = find.byKey(const ValueKey('file-center-device-search'));
        await tester.enterText(search, devices[1].device.address);
        await tester.pumpAndSettle();
        expect(tile(0), findsNothing);
        expect(tile(1), findsOneWidget);
        expect(find.text('8 项 → 1 台设备'), findsOneWidget);
        await tester.enterText(search, 'no match');
        await tester.pumpAndSettle();
        expect(find.text('没有匹配的设备'), findsOneWidget);
        expect(tester.testTextInput.isVisible, isTrue);
        await tester.enterText(search, '');
        await tester.tap(find.byKey(const ValueKey('file-center-view-list')));
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(tile(1)).dy,
          greaterThan(tester.getTopLeft(tile(0)).dy),
        );
        expect(find.text('聚焦双栏'), findsOneWidget);
        expect(find.byType(NdDeviceListRow), findsWidgets);
        expect(find.byTooltip('断开 ${devices[0].label} 的文件连接'), findsOneWidget);
        expect(tester.widget<Semantics>(tile(0)).properties.selected, isTrue);
        await tester.tap(open);
        await tester.pumpAndSettle();
        expect(opened, [devices.first.device, devices.first.device]);
        expect(tester.widget<Semantics>(tile(0)).properties.selected, isTrue);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'history filters and searches loaded pages without hiding load more',
    (tester) async {
      final desktop = _HistoryDesktop();
      final center = TransferCenter(desktop);
      final files = _files(desktop, center);
      addTearDown(() async {
        files.dispose();
        center.dispose();
        await desktop.changes.close();
      });
      desktop.entries.addAll([
        _entry(17, '收到.txt'),
        _entry(16, '部分.txt', status: 'partial'),
        _entry(15, '发送.txt', direction: 'upload', status: 'failed'),
        _entry(14, '取消.txt', status: 'canceled'),
        _entry(13, '略过.txt', status: 'skipped'),
        for (int i = 12; i > 1; i--) _entry(i, '文件$i.txt'),
        _entry(1, 'OLDER.txt', direction: 'upload'),
      ]);
      await tester.pumpWidget(_app(files, center));
      await tester.tap(find.byKey(const ValueKey('file-center-history')));
      await tester.pumpAndSettle();
      Future<void> show(String filter) async {
        await tester.tap(find.text(filter));
        await tester.pumpAndSettle();
      }

      await show('下载');
      expect(find.text('收到.txt'), findsOneWidget);
      expect(find.text('发送.txt'), findsNothing);
      await show('异常');
      expect(find.text('收到.txt'), findsNothing);
      expect(find.text('部分.txt'), findsOneWidget);
      expect(find.text('取消.txt'), findsOneWidget);
      expect(find.text('发送.txt'), findsOneWidget);
      expect(find.text('略过.txt'), findsNothing);
      await show('上传');
      expect(find.text('部分.txt'), findsNothing);
      expect(find.text('发送.txt'), findsOneWidget);
      final search = find.byKey(const ValueKey('file-history-search'));
      await tester.enterText(search, 'older');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的记录'), findsOneWidget);
      await show('加载更多');
      expect(find.text('OLDER.txt'), findsOneWidget);
      expect(find.text('加载更多'), findsNothing);
      await tester.enterText(search, '工作站');
      await tester.pumpAndSettle();
      expect(find.text('发送.txt'), findsOneWidget);
      await show('全部');
      expect(find.text('收到.txt'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'cards stack below 680 content pixels and keep the footer visible',
    (tester) async {
      final center = TransferCenter(null);
      final files = _files(null, center);
      addTearDown(() {
        files.dispose();
        center.dispose();
      });
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_app(files, center));
      for (final size in const [Size(727, 600), Size(360, 480)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpAndSettle();
        final drop = tester.getRect(
          find.byKey(const ValueKey('file-center-drop')),
        );
        final address = tester.getRect(find.widgetWithText(NdCard, '发送给指定设备'));
        expect(drop.bottom, lessThan(address.top));
        expect(drop.left, address.left);
        expect(drop.width, address.width);
        expect(drop.height, greaterThanOrEqualTo(164));
        expect(find.text('可在上方直接输入 9 位设备代码或局域网 IP 发送。'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('file-center-confirm-send')).hitTestable(),
          findsOneWidget,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('larger type keeps three covers and their actions accessible', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(880, 580));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final center = TransferCenter(null);
    final files = _files(null, center);
    addTearDown(() {
      files.dispose();
      center.dispose();
    });
    final devices = _devices(3);
    await tester.pumpWidget(_app(files, center, shell: true, devices: devices));
    await tester.pumpAndSettle();
    expect(find.byType(NdDeviceCard), findsNWidgets(3));
    await tester.ensureVisible(find.byType(NdDeviceCard).first);
    await tester.pumpAndSettle();
    final first = tester.getTopLeft(find.byType(NdDeviceCard).first);
    for (final device in devices) {
      final tile = find.byKey(ValueKey(('file-center-select', device.target)));
      final button = find.byKey(ValueKey(('file-center-open', device.target)));
      expect(tester.getTopLeft(tile).dy, first.dy);
      expect(
        tester.getRect(tile).contains(tester.getBottomRight(button)),
        isTrue,
      );
      expect(button.hitTestable(), findsOneWidget);
    }
    await tester.tap(find.byType(NdDeviceCard).first);
    await tester.pumpAndSettle();
    expect(find.text('已选'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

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
        connectDevice: (item, {required openWindow, batch}) async {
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
    expect(find.text('设备列表'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('file-center-send')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('file-center-device-search')),
      findsOneWidget,
    );
    final target = const FileCenterDevice(device).target;
    final select = find.byKey(ValueKey(('file-center-select', target)));
    final open = find.byKey(ValueKey(('file-center-open', target)));
    bool? selected() => tester.widget<Semantics>(select).properties.selected;
    expect(find.text(device.label), findsOneWidget);
    expect(find.text('双栏'), findsOneWidget);
    await tester.ensureVisible(select);
    await tester.pumpAndSettle();
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(opened, device);
    expect(selected(), isFalse);
    opened = null;
    await tester.tap(select);
    await tester.pumpAndSettle();
    expect(selected(), isTrue);
    expect(opened, isNull);
    await tester.tap(find.byKey(const ValueKey('file-center-view-list')));
    await tester.pumpAndSettle();
    expect(find.text('双栏窗口'), findsOneWidget);
    expect(selected(), isTrue);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(opened, device);
    expect(selected(), isTrue);
    await tester.tap(select);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('file-center-view-grid')));
    await tester.pumpAndSettle();
    expect(selected(), isFalse);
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
      await tester.tap(history);
      await tester.pumpAndSettle();
      for (final value in ['项目资料.zip', '工作站 · 2 KB', '传输成功']) {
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
    'a connected read-only recipient can be opened but not selected',
    (tester) async {
      final center = TransferCenter(null);
      final files = _files(null, center);
      addTearDown(() {
        files.dispose();
        center.dispose();
      });
      final item = FileCenterDevice(
        _devices(1).single.device,
        connected: true,
        online: true,
        writable: false,
      );
      var opened = false;
      await tester.pumpWidget(
        _app(
          files,
          center,
          devices: [item],
          connectDevice: (device, {required openWindow, batch}) async {
            opened = device == item.device && openWindow;
            return null;
          },
        ),
      );
      await tester.pumpAndSettle();
      final cover = tester.widget<NdDeviceCover>(find.byType(NdDeviceCover));
      expect(cover.statusLabel, '仅只读');
      expect(cover.statusTone, NdBadgeTone.neutral);
      expect(find.text('仅只读'), findsOneWidget);
      await tester.tap(find.text(item.label));
      await tester.pumpAndSettle();
      expect(find.text('已选'), findsNothing);
      await tester.tap(find.text('聚焦'));
      expect(opened, isTrue);
      await tester.tap(find.byKey(const ValueKey('file-center-view-list')));
      await tester.pumpAndSettle();
      expect(find.text('${item.address} · 仅只读'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('list status dot border follows the hovered and selected row', (
    tester,
  ) async {
    final center = TransferCenter(null);
    final files = _files(null, center);
    addTearDown(() {
      files.dispose();
      center.dispose();
    });
    final item = _devices(1).single;
    await tester.pumpWidget(_app(files, center, devices: [item]));
    await tester.tap(find.byKey(const ValueKey('file-center-view-list')));
    await tester.pumpAndSettle();
    final row = find.byKey(ValueKey(('file-center-select', item.target)));
    final palette = tester.element(row).nd;
    void checkFill(Color expected) {
      final decorations = tester
          .widgetList<Container>(
            find.descendant(of: row, matching: find.byType(Container)),
          )
          .map((widget) => widget.decoration)
          .whereType<BoxDecoration>();
      final dot = decorations.singleWhere((d) => d.shape == BoxShape.circle);
      expect(decorations.first.color, expected);
      expect((dot.border! as Border).top.color, expected);
    }

    checkFill(palette.bgCard);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    final position = tester.getCenter(find.text(item.label));
    await mouse.moveTo(position);
    await tester.pumpAndSettle();
    checkFill(Color.alphaBlend(palette.bgHover, palette.bgCard));
    await mouse.down(position);
    await mouse.up();
    await tester.pumpAndSettle();
    checkFill(Color.alphaBlend(palette.bgActive, palette.bgCard));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disconnect is disabled while connecting and works when idle', (
    tester,
  ) async {
    final desktop = MenuDesktopFixture(collaboration: _RecipientPermissions());
    final center = TransferCenter(desktop);
    final files = _files(desktop, center);
    final item = _devices(1).single;
    final disconnect = find.byTooltip('断开 ${item.label} 的文件连接');
    final button = find.ancestor(
      of: disconnect,
      matching: find.byType(NdIconButton),
    );
    try {
      final session = await files.add(
        SessionWindowLaunch(
          viewer: 1,
          address: item.device.address,
          port: item.device.port,
          origin: item.device.origin,
          settings: const DesktopSettings(),
          saved: false,
          videoEnabled: false,
        ),
      );
      expect(session, isNotNull);
      await tester.pumpWidget(
        _app(files, center, devices: [item], connecting: true),
      );
      expect(tester.widget<NdIconButton>(button).onPressed, isNull);
      await tester.tap(disconnect);
      await tester.pump();
      expect(files.sessionFor(item.target), same(session));
      expect(desktop.preview.stopped, isEmpty);

      await tester.pumpWidget(_app(files, center, devices: [item]));
      expect(tester.widget<NdIconButton>(button).glyph, NdGlyph.linkOff);
      expect(tester.widget<NdIconButton>(button).onPressed, isNotNull);
      await tester.tap(find.text(item.label));
      await tester.pumpAndSettle();
      expect(find.text('已选'), findsOneWidget);
      await tester.tap(disconnect);
      await tester.pumpAndSettle();
      expect(files.sessionFor(item.target), isNull);
      expect(desktop.preview.stopped, [1]);
      expect(find.text('已选'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      files.dispose();
      center.dispose();
    }
  });

  testWidgets(
    'footer switches from indeterminate to byte progress after scanning',
    (tester) async {
      var size = 0;
      var bytes = 0;
      final center = TransferCenter.withTransport(
        (_, _) async => const {},
        (_) => {
          'tasks': [
            {
              'id': 1,
              'phase': size == 0 ? 'scanning' : 'transferring',
              'size': size,
              'bytes': bytes,
            },
          ],
        },
      );
      final files = _files(null, center);
      final track = find.byKey(const ValueKey('file-center-progress'));
      double? progress() => tester.widget<LinearProgressIndicator>(track).value;
      try {
        center.setSessions(center, [(viewer: 1, label: '工作站')]);
        await tester.pumpWidget(_app(files, center));
        expect(tester.getSize(track).height, 2);
        expect(progress(), isNull);
        expect(find.text('传输中 1 项 · 0%'), findsOneWidget);

        size = 800;
        bytes = 300;
        await tester.pump(TransferCenter.pollInterval);
        expect(progress(), (bytes / size).clamp(0.0, 1.0));
        bytes = size + 1;
        await tester.pump(TransferCenter.pollInterval);
        expect(progress(), 1.0);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        files.dispose();
        center.dispose();
      }
    },
  );

  for (final (count, concurrent) in [(4, false), (5, false), (4, true)]) {
    testWidgets(
      '32 files to $count recipients preflight, concurrent=$concurrent',
      (tester) async {
        final recipients = [
          for (final item in _devices(count)) FileCenterDevice(item.device),
        ];
        final desktop = MenuDesktopFixture();
        desktop.collaboration.grant = CollaborationCapability.fileDrop.bit;
        var calls = 0;
        final uploads = <int>[];
        final center = TransferCenter.withTransport((viewer, command) async {
          uploads.add(viewer);
          return {
            'ok': {'task': uploads.length},
          };
        }, (_) => const {});
        final files = _files(desktop, center);
        const channel = MethodChannel('dev.nexdesk/m1_texture');
        final messenger = tester.binding.defaultBinaryMessenger;
        final paths = List.generate(32, (i) => 'C:/batch/$i.txt');
        messenger.setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'selectFiles' ? [...paths, paths.first] : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.binding.setSurfaceSize(const Size(1580, 970));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        try {
          await tester.pumpWidget(
            _app(
              files,
              center,
              devices: recipients,
              connectDevice: (item, {required openWindow, batch}) async {
                expect(batch?.paths, hasLength(32));
                if (concurrent && calls == count - 1) {
                  const other = (viewer: 50, label: 'other');
                  center.setSessions(center, [other]);
                  center.uploadPaths(['/other'], [other]);
                }
                return files.add(
                  SessionWindowLaunch(
                    viewer: ++calls,
                    origin: item.origin,
                    address: item.address,
                    port: item.port,
                    settings: const DesktopSettings(),
                    saved: false,
                    videoEnabled: false,
                  ),
                  delivery: true,
                );
              },
            ),
          );
          await tester.tap(find.text('添加文件'));
          await tester.pumpAndSettle();
          for (final item in recipients) {
            await tester.tap(
              find.byKey(ValueKey(('file-center-select', item.target))),
            );
          }
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey('file-center-confirm-send')),
          );
          await tester.pump();
          if (count == 5) {
            expect(calls, 0);
            expect(uploads, isEmpty);
            expect(center.tasks, isEmpty);
            expect(files.sessions, isEmpty);
            expect(find.textContaining('分批发送'), findsWidgets);
            expect(find.text('待发送 · 32 项'), findsOneWidget);
          } else if (concurrent) {
            expect(calls, 4);
            expect(uploads, [50]);
            expect(center.tasks.single.uploadPath, '/other');
            expect(find.text('待发送 · 32 项'), findsOneWidget);
            await tester.pump(const Duration(milliseconds: 400));
            expect(files.sessions, isEmpty);
          } else {
            expect(calls, 4);
            expect(center.tasks, hasLength(128));
            expect(center.tasks.map((task) => task.target.viewer).toSet(), {
              1,
              2,
              3,
              4,
            });
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          files.dispose();
          center.dispose();
        }
      },
    );
  }

  group('file center address delivery', () {
    final device = FileCenterDevice(
      RecentDevice.fromDirectory({
        'device': '884201936',
        'label': 'Studio Mac',
        'host_name': 'OfficeMac',
        'origin': 'https://example.test',
      }),
      online: true,
    );
    final tile = find.byKey(ValueKey(('file-center-select', device.target)));
    final input = find.byKey(const ValueKey('file-center-target'));
    final send = find.byKey(const ValueKey('file-center-confirm-send'));
    final staged = find.text('待发送 · 1 项');
    const code = '123 456 789';
    String address(WidgetTester tester) =>
        tester.widget<TextField>(input).controller!.text;

    Future<({List<SessionTarget> calls, List<int> uploads})> stage(
      WidgetTester tester, {
      bool noDevices = false,
      int? rejectOnce,
      List<FileCenterDevice>? recipients,
      Future<void>? firstApproval,
      int? quickViewer,
    }) async {
      final devices =
          recipients ?? (noDevices ? <FileCenterDevice>[] : [device]);
      final calls = <SessionTarget>[];
      final uploads = <int>[];
      final desktop = MenuDesktopFixture();
      desktop.collaboration.grant = CollaborationCapability.fileDrop.bit;
      final center = TransferCenter.withTransport((viewer, request) async {
        if (request['operation'] == 'upload_path') uploads.add(viewer);
        return {
          'ok': {'task': viewer},
        };
      }, (_) => const {});
      final files = _files(desktop, center);
      const channel = MethodChannel('dev.nexdesk/m1_texture');
      final messenger = tester.binding.defaultBinaryMessenger;
      var picks = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'selectFiles') return null;
        picks++;
        return ['C:/report.txt'];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      Future<FileSession?> connect(
        int viewer,
        SessionTarget target,
        FileCenterBatch? batch,
      ) async {
        calls.add(target);
        expect(batch?.paths, {'C:/report.txt': false});
        expect(batch?.conflict, 'keep_both');
        if (viewer == 1 && firstApproval != null) await firstApproval;
        if (rejectOnce == viewer) {
          rejectOnce = null;
          return null;
        }
        return files.add(
          SessionWindowLaunch(
            viewer: viewer,
            address: target.$2,
            port: target.$3,
            origin: target.$1,
            settings: const DesktopSettings(),
            saved: false,
            videoEnabled: false,
          ),
          delivery: true,
        );
      }

      await tester.pumpWidget(
        _app(
          files,
          center,
          devices: devices,
          quickViewer: (_) => quickViewer,
          connectDevice: (item, {required openWindow, batch}) {
            expect(openWindow, isFalse);
            final target = recentTarget(item);
            return connect(
              target == devices.firstOrNull?.target ? 1 : 2,
              target,
              batch,
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      final surface = find.byKey(const ValueKey('file-center-drop-surface'));
      await tester.tapAt(tester.getTopLeft(surface) + const Offset(18, 18));
      await tester.pumpAndSettle();
      expect(picks, 1);
      expect(staged, findsOneWidget);
      return (calls: calls, uploads: uploads);
    }

    Future<void> close(WidgetTester tester) async {
      final page = tester.widget<TransferPage>(find.byType(TransferPage));
      await tester.pumpWidget(const SizedBox.shrink());
      page.files.dispose();
      page.transfers.dispose();
    }

    testWidgets(
      'an active quick transfer is already accounted for before approval',
      (tester) async {
        final result = await stage(tester, quickViewer: 7);
        await tester.tap(tile);
        await tester.pumpAndSettle();
        final center = tester
            .widget<TransferPage>(find.byType(TransferPage))
            .transfers;
        const quick = (viewer: 7, label: 'Studio Mac');
        center.setSessions(center, [quick]);
        center.uploadPaths(['C:/report.txt'], [quick], authorized: () => true);
        await tester.pump();
        expect(find.text('新增 0 · 剩余 127'), findsOneWidget);
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, isEmpty);
        expect(result.uploads, [7]);
        expect(center.tasks, hasLength(1));
        await close(tester);
      },
    );

    final typed = sessionTarget(device.device.origin, '123456789', 0);
    FileCenterDevice lan(String ip, int port) => FileCenterDevice(
      RecentDevice(
        address: ip,
        endpoint: LanTarget(ip, '$port').endpoint,
        port: port,
        label: 'LAN',
        remembered: false,
      ),
    );

    for (final port in [53980, 60000]) {
      const ip = '192.168.1.7';
      final selected = lan(ip, port);
      for (final (text, expectedPort) in [
        (ip, 53980),
        ('$ip:53980', 53980),
        ('$ip:60000', 60000),
        ('$ip：60000', 60000),
      ]) {
        testWidgets('LAN port $port with $text resolves by endpoint', (
          tester,
        ) async {
          final result = await stage(tester, recipients: [selected]);
          await tester.tap(
            find.byKey(ValueKey(('file-center-select', selected.target))),
          );
          await tester.enterText(input, text);
          await tester.pumpAndSettle();
          final expected = {
            selected.target,
            sessionTarget(null, ip, expectedPort),
          };
          expect(find.text('1 项 → ${expected.length} 台设备'), findsOneWidget);
          await tester.tap(send);
          await tester.pump();
          expect(result.calls, expected.toList());
          expect(result.uploads, expected.length == 1 ? [1] : [1, 2]);
          expect(address(tester), isEmpty);
          expect(staged, findsNothing);
          await close(tester);
        });
      }
    }

    testWidgets('bracketed IPv6 and mapped IPv4 use the selected endpoint', (
      tester,
    ) async {
      for (final (ip, text) in [
        ('2001:db8::1', '[2001:db8:0::1]:53980'),
        ('192.168.1.7', '[::ffff:192.168.1.7]:53980'),
      ]) {
        final selected = lan(ip, 53980);
        final result = await stage(tester, recipients: [selected]);
        await tester.tap(
          find.byKey(ValueKey(('file-center-select', selected.target))),
        );
        await tester.enterText(input, text);
        await tester.pumpAndSettle();
        expect(find.text('1 项 → 1 台设备'), findsOneWidget);
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [selected.target]);
        expect(result.uploads, [1]);
        await close(tester);
      }
    });

    final other = FileCenterDevice(
      RecentDevice.fromDirectory({
        'device': device.device.address,
        'label': 'Studio Mac',
        'origin': 'https://other.test',
      }),
    );
    testWidgets('same ID at another directory stays distinct', (tester) async {
      final result = await stage(tester, recipients: [other, device]);
      await tester.tap(
        find.byKey(ValueKey(('file-center-select', other.target))),
      );
      await tester.enterText(input, '884 201 936');
      await tester.pumpAndSettle();
      expect(find.text('1 项 → 2 台设备'), findsOneWidget);
      await tester.tap(send);
      await tester.pump();
      expect(result.calls, [other.target, device.target]);
      expect(result.uploads, [1, 2]);
      await close(tester);
    });

    testWidgets('ambiguous names block the entire delivery before approval', (
      tester,
    ) async {
      final result = await stage(tester, recipients: [device, other]);
      await tester.tap(tile);
      await tester.enterText(input, 'Studio Mac');
      await tester.pumpAndSettle();
      expect(find.textContaining('有多台设备使用这个名称'), findsOneWidget);
      expect(tester.widget<NdButton>(send).onPressed, isNull);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(result.calls, isEmpty);
      expect(staged, findsOneWidget);
      await close(tester);
    });

    testWidgets('spaces in a manual alias distinguish different recipients', (
      tester,
    ) async {
      final compact = FileCenterDevice(
        RecentDevice.fromDirectory({
          'device': '234567890',
          'label': 'StudioMac',
          'origin': 'https://example.test',
        }),
      );
      final result = await stage(tester, recipients: [device, compact]);
      await tester.tap(tile);
      await tester.enterText(input, 'studio mac');
      await tester.pumpAndSettle();
      expect(find.text('1 项 → 1 台设备'), findsOneWidget);
      await tester.enterText(input, 'studiomac');
      await tester.pumpAndSettle();
      expect(find.text('1 项 → 2 台设备'), findsOneWidget);
      await tester.tap(send);
      await tester.pump();
      expect(result.calls, [device.target, compact.target]);
      expect(result.uploads, [1, 2]);
      await close(tester);
    });

    testWidgets(
      'switching the directory while awaiting approval invalidates the typed ID',
      (tester) async {
        final approval = Completer<void>();
        final result = await stage(tester, firstApproval: approval.future);
        await tester.tap(tile);
        await tester.enterText(input, code);
        await tester.pumpAndSettle();
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [device.target]);
        final page = tester.widget<TransferPage>(find.byType(TransferPage));
        await tester.pumpWidget(
          _app(
            page.files,
            page.transfers,
            devices: page.devices,
            connectDevice: page.connectDevice,
            directoryOrigin: 'https://other.test',
          ),
        );
        approval.complete();
        await tester.pump();
        expect(result.calls, [device.target]);
        expect(result.uploads, [1]);
        expect(address(tester), code);
        expect(staged, findsOneWidget);
        expect(find.text('接收设备已变化，请重新输入地址。'), findsOneWidget);
        expect(tester.widget<NdButton>(send).onPressed, isNull);
        await tester.enterText(input, '123456789');
        await tester.pump();
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [
          device.target,
          ('https://other.test', '123456789', 0),
        ]);
        expect(result.uploads, [1, 2]);
        expect(staged, findsNothing);
        await close(tester);
      },
    );

    testWidgets(
      'renaming a different device to a rejected alias cannot redirect the retry',
      (tester) async {
        final result = await stage(tester, rejectOnce: 1);
        await tester.enterText(input, 'Studio Mac');
        await tester.pumpAndSettle();
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [device.target]);
        final page = tester.widget<TransferPage>(find.byType(TransferPage));
        await tester.pumpWidget(
          _app(
            page.files,
            page.transfers,
            devices: [other],
            connectDevice: page.connectDevice,
          ),
        );
        expect(tester.widget<NdButton>(send).onPressed, isNull);
        expect(staged, findsOneWidget);
        expect(result.uploads, isEmpty);
        await close(tester);
      },
    );

    testWidgets(
      'a selected and typed endpoint rejected together retries only once',
      (tester) async {
        final selected = lan('192.168.1.7', 60000);
        final result = await stage(
          tester,
          recipients: [selected],
          rejectOnce: 1,
        );
        await tester.tap(
          find.byKey(ValueKey(('file-center-select', selected.target))),
        );
        await tester.enterText(input, '192.168.1.7：60000');
        await tester.pumpAndSettle();
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [selected.target]);
        expect(result.uploads, isEmpty);
        expect(staged, findsOneWidget);
        expect(find.text('1 项 → 1 台设备'), findsOneWidget);
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [selected.target, selected.target]);
        expect(result.uploads, [1]);
        expect(address(tester), isEmpty);
        expect(staged, findsNothing);
        await close(tester);
      },
    );

    testWidgets(
      'click the empty drop area, paste, clear and submit a code without saved devices',
      (tester) async {
        final result = await stage(tester, noDevices: true);
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.getData') return {'text': '  $code  '};
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await tester.tap(find.byTooltip('粘贴'));
        await tester.pumpAndSettle();
        expect(address(tester), code);
        expect(find.text('1 项 → 1 台设备'), findsOneWidget);
        await tester.tap(find.byTooltip('清空输入'));
        await tester.pumpAndSettle();
        expect(address(tester), isEmpty);
        expect(tester.widget<NdButton>(send).onPressed, isNull);
        await tester.enterText(input, '  $code  ');
        await tester.pump();
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(result.calls, [typed]);
        expect(result.uploads, [2]);
        expect(address(tester), isEmpty);
        expect(staged, findsNothing);
        await close(tester);
      },
    );

    testWidgets('matching name or spaced code shares one device delivery', (
      tester,
    ) async {
      final result = await stage(tester);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      for (final text in [' studio MAC ', 'Office Mac', '884 201 936']) {
        await tester.enterText(input, text);
        await tester.pumpAndSettle();
        expect(find.text('已匹配下方勾选设备，发送时自动去重'), findsOneWidget);
        expect(find.text('1 项 → 1 台设备'), findsOneWidget);
      }
      await tester.tap(send);
      await tester.pump();
      expect(result.calls, [device.target]);
      expect(result.uploads, [1]);
      expect(address(tester), isEmpty);
      expect(staged, findsNothing);
      await close(tester);
    });

    for (final occupied in [14, 15, 16]) {
      testWidgets('two deliveries preflight with $occupied file sessions', (
        tester,
      ) async {
        final second = FileCenterDevice(
          RecentDevice.fromDirectory({
            'device': '774201935',
            'label': 'Office B',
            'origin': 'https://example.test',
          }),
          online: true,
        );
        final result = await stage(tester, recipients: [device, second]);
        final page = tester.widget<TransferPage>(find.byType(TransferPage));
        for (var i = 0; i < occupied; i++) {
          final item = await page.files.add(
            SessionWindowLaunch(
              viewer: 100 + i,
              address: (200000000 + i).toString(),
              port: 0,
              origin: 'https://example.test',
              settings: const DesktopSettings(),
              saved: false,
              videoEnabled: false,
            ),
            delivery: true,
          );
          expect(item, isNotNull);
        }
        await tester.tap(tile);
        await tester.tap(
          find.byKey(ValueKey(('file-center-select', second.target))),
        );
        await tester.pumpAndSettle();
        if (occupied > 14) {
          expect(find.textContaining('需连接 2'), findsOneWidget);
        }
        await tester.tap(send);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 180));
        expect(result.calls.length, occupied == 14 ? 2 : 0);
        expect(result.uploads.length, occupied == 14 ? 2 : 0);
        expect(
          page.files.availableSessions,
          occupied == 14 ? 0 : 16 - occupied,
        );
        if (occupied > 14) expect(staged, findsOneWidget);
        await close(tester);
      });
    }

    for (final refresh in ['online', 'offline', 'removed']) {
      testWidgets('batch retains the rejected draft after $refresh refresh', (
        tester,
      ) async {
        final second = FileCenterDevice(
          RecentDevice.fromDirectory({
            'device': '774201935',
            'label': 'Office B',
            'origin': 'https://example.test',
          }),
          online: true,
        );
        final secondTile = find.byKey(
          ValueKey(('file-center-select', second.target)),
        );
        final approval = Completer<void>();
        final result = await stage(
          tester,
          recipients: [device, second],
          firstApproval: approval.future,
          rejectOnce: 2,
        );
        await tester.tap(tile);
        await tester.tap(secondTile);
        await tester.pumpAndSettle();
        expect(find.text('1 项 → 2 台设备'), findsOneWidget);
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [device.target]);

        final page = tester.widget<TransferPage>(find.byType(TransferPage));
        Future<void> update(FileCenterDevice? recipient) => tester.pumpWidget(
          _app(
            page.files,
            page.transfers,
            devices: [device, ?recipient],
            connectDevice: page.connectDevice,
          ),
        );
        await update(
          refresh == 'removed'
              ? null
              : FileCenterDevice(second.device, online: refresh == 'online'),
        );
        approval.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 180));
        expect(result.calls, [device.target, second.target]);
        expect(result.uploads, [1]);
        expect(find.textContaining('已保留待发项目'), findsOneWidget);
        expect(staged, findsOneWidget);
        ScaffoldMessenger.of(tester.element(send)).removeCurrentSnackBar();
        await tester.pump();
        expect(tester.widget<Semantics>(tile).properties.selected, isFalse);
        if (refresh != 'online') {
          expect(tester.widget<NdButton>(send).onPressed, isNull);
          await update(second);
          await tester.pump();
          expect(tester.widget<NdButton>(send).onPressed, isNull);
          await tester.tap(secondTile);
          await tester.pump();
        }
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [device.target, second.target, second.target]);
        expect(result.uploads, [1, 2]);
        expect(staged, findsNothing);
        await close(tester);
      });
    }

    for (final rejected in [null, 1, 2]) {
      testWidgets('mixed batch only retries the failed recipient ($rejected)', (
        tester,
      ) async {
        final result = await stage(tester, rejectOnce: rejected);
        await tester.tap(tile);
        await tester.enterText(input, code);
        await tester.pumpAndSettle();
        expect(find.text('1 项 → 2 台设备'), findsOneWidget);
        expect(find.text('支持与下方勾选的设备同时发送'), findsOneWidget);
        expect(tile, findsOneWidget);
        expect(
          find.byKey(const ValueKey('file-center-device-search')),
          findsOneWidget,
        );
        expect(find.byType(NdViewModeToggle), findsOneWidget);
        await tester.tap(send);
        await tester.pump();
        expect(result.calls, [device.target, typed]);
        if (rejected != null) {
          expect(result.uploads, [rejected == 1 ? 2 : 1]);
          expect(staged, findsOneWidget);
          expect(find.text('1 项 → 1 台设备'), findsOneWidget);
          expect(
            tester.widget<Semantics>(tile).properties.selected,
            rejected == 1,
          );
          expect(address(tester), rejected == 2 ? code : '');
          await tester.tap(send);
          await tester.pump();
          expect(result.calls, [
            device.target,
            typed,
            rejected == 1 ? device.target : typed,
          ]);
        }
        expect(result.uploads, unorderedEquals([1, 2]));
        expect(tester.widget<Semantics>(tile).properties.selected, isFalse);
        expect(address(tester), isEmpty);
        expect(staged, findsNothing);
        await close(tester);
      });
    }
  });

  testWidgets(
    'offline recipients are unchecked and a rejected delivery retains the draft',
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
          find.byKey(
            ValueKey(('file-center-select', FileCenterDevice(device).target)),
          ),
      ];
      Widget screen({bool firstOnline = true}) => _app(
        files,
        center,
        devices: [
          for (final (index, device) in devices.indexed)
            FileCenterDevice(device, online: index != 0 || firstOnline),
        ],
        connectDevice: (device, {required openWindow, batch}) => files.add(
          SessionWindowLaunch(
            viewer: devices.indexOf(device) + 1,
            address: device.address,
            port: device.port,
            origin: null,
            settings: const DesktopSettings(),
            saved: false,
            videoEnabled: false,
          ),
          delivery: true,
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
        for (final recipient in field) {
          await tester.tap(recipient);
        }
        await tester.pumpAndSettle();
        expect(find.text('1 项 → 3 台设备'), findsOneWidget);

        await tester.pumpWidget(screen(firstOnline: false));
        final offline = tester.widget<Semantics>(field.first).properties;
        expect(offline.enabled, isFalse);
        expect(offline.selected, isFalse);
        expect(find.text('1 项 → 2 台设备'), findsOneWidget);

        final send = find.byKey(const ValueKey('file-center-confirm-send'));
        await tester.ensureVisible(send);
        await tester.tap(send);
        // This transport never reports a size, so the progress track keeps animating.
        await tester.pump();
        expect(sent, [3]);
        // A rejected recipient remains selected for retry. Never send on a manager grant.
        expect(tester.widget<Semantics>(field[1]).properties.selected, isTrue);
        expect(find.text('1 项 → 1 台设备'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('file-center-live-chip')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey(('file-center-path', r'C:\report.txt'))),
          findsOneWidget,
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
    final zone = find.byKey(const ValueKey('file-center-drop'));
    final surface = find.byKey(const ValueKey('file-center-drop-surface'));
    BorderSide outline() {
      final decoration =
          tester.widget<Container>(surface).decoration as BoxDecoration;
      return (decoration.border! as Border).top;
    }

    expect(tester.widget<NdDropZone>(surface).highlighted, isFalse);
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
    expect(tester.widget<NdDropZone>(surface).highlighted, isTrue);
    await tester.runAsync(
      () => event('filesDropped', {
        'position': point,
        'paths': [file.path, folder.path],
      }),
    );
    // The platform reply precedes the real filesystem type checks. Pump
    // frames while allowing those checks to finish outside the fake clock.
    final prepared = find.text('待发送 · 2 项');
    await tester.pump();
    for (
      var attempt = 0;
      attempt < 100 && prepared.evaluate().isEmpty;
      attempt++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(outline().width, 1);
    expect(prepared, findsOneWidget);
    await event('fileDrag', point);
    await tester.pump();
    expect(outline().width, 1.5);
    await event('fileDrag', null);
    await tester.pump();
    expect(outline().width, 1);
    final stagedFolder = find.widgetWithText(NdButton, '送出目录');
    expect(tester.widget<NdButton>(stagedFolder).glyph, NdGlyph.folder);
    expect(find.text('送出文本.txt'), findsOneWidget);
    await tester.tap(stagedFolder);
    await tester.pump();
    expect(find.text('送出目录'), findsNothing);
    await tester.tap(find.text('清空'));
    await tester.pump();
    expect(find.text('送出文本.txt'), findsNothing);
    expect(find.text('将文件或文件夹拖放到此处'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

List<FileCenterDevice> _devices(int count) => [
  for (var id = 1; id <= count; ++id)
    FileCenterDevice(
      RecentDevice(
        endpoint: '192.168.2.$id:53980',
        address: '192.168.2.$id',
        port: 53980,
        label: '工作站 $id',
        remembered: true,
      ),
      connected: id == 1,
      online: id != 3,
      writable: id != 4,
    ),
];

class _Targets implements TargetValidator {
  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkDeviceId(String id) =>
      RegExp(r'^\d{9}$').hasMatch(id) ? null : TargetIssue.deviceId;

  @override
  TargetIssue? checkLan(String address, String port) {
    if (InternetAddress.tryParse(address) == null) return TargetIssue.address;
    final value = int.tryParse(port);
    return value != null && value > 0 && value <= 65535
        ? null
        : TargetIssue.port;
  }
}

Widget _app(
  FileSessionManager files,
  TransferCenter center, {
  Brightness brightness = Brightness.light,
  bool shell = false,
  bool connecting = false,
  List<FileCenterDevice> devices = const [],
  FileCenterConnect? connectDevice,
  int? Function(RecentDevice)? quickViewer,
  String? directoryOrigin = 'https://example.test',
}) => MaterialApp(
  theme: nexdeskTheme(brightness),
  home: Scaffold(
    body: Padding(
      padding: shell
          ? const EdgeInsets.only(left: 224, top: 36)
          : EdgeInsets.zero,
      child: TransferPage(
        files: files,
        transfers: center,
        devices: devices,
        connecting: connecting,
        quickViewer: quickViewer,
        connectDevice:
            connectDevice ?? (_, {required openWindow, batch}) async => null,
        directoryOrigin: directoryOrigin,
        validator: _Targets(),
      ),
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
    grant: viewer == 3
        ? CollaborationCapability.fileDrop.bit
        : CollaborationCapability.fileRead.bit,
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
