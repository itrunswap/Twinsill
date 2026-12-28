import 'dart:async';
import 'dart:io' show InternetAddress;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/assist_page.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
import 'package:twinsill_desktop/devices/devices_page.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart'
    show DesktopInfo, RecentDevice;
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/main.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/transfer/transfer_page.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';
import 'package:twinsill_desktop/ui/workspace_sidebar.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  testWidgets(
    'a live file session refreshes all three pages and coalesces history reads',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 650));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final native = _RecentDesktop();
      native.collaboration.grant = CollaborationCapability.fileWrite.bit;
      native.directory.complete([
        {
          'device': '471572429',
          'label': '471572429',
          'origin': 'https://example.test',
          'connected_at': 12,
        },
      ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(Brightness.light),
          home: AppShell(validator: _Targets(), desktop: native),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> go(String name) async {
        await tester.tap(find.byKey(ValueKey('workspace-nav-$name')));
        await tester.pumpAndSettle();
      }

      await go('transfer');
      final files = tester
          .widget<TransferPage>(find.byType(TransferPage))
          .files;
      final session = await files.add(
        const SessionWindowLaunch(
          viewer: 7,
          address: '471572429',
          port: 0,
          origin: 'https://example.test',
          settings: DesktopSettings(),
          saved: false,
          videoEnabled: false,
        ),
      );
      expect(session, isNotNull);
      final reads = native.recentReads;
      native.info = const DesktopInfo(
        hostName: 'Live workstation',
        remoteOs: 'Linux',
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Live workstation'), findsOneWidget);
      expect(find.text('Linux'), findsOneWidget);
      expect(native.recentReads, reads);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      expect(native.recentReads, reads + 1);
      await go('assist');
      expect(find.text('Live workstation'), findsOneWidget);
      expect(find.text('471 572 429'), findsOneWidget);
      await go('devices');
      expect(find.text('Live workstation'), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'file addresses resolve discovery names, host names and aliases',
    (tester) async {
      final native = _NamedDevicesDesktop();
      await _showDevices(tester, native, 'transfer');
      final page = tester.widget<TransferPage>(find.byType(TransferPage));
      for (final (viewer, address, inputs) in [
        (1, '192.0.2.10', [' twinsill-AAbbCCdd ', '192.0.2.10:53980']),
        (2, '192.0.2.11', ['office-PC']),
        (3, '192.0.2.12', ['studio', 'DEV-box']),
      ]) {
        final item = page.devices.singleWhere(
          (d) => d.device.address == address,
        );
        final session = await page.files.add(
          SessionWindowLaunch(
            viewer: viewer,
            address: address,
            port: item.device.port,
            origin: null,
            settings: const DesktopSettings(),
            saved: false,
            videoEnabled: false,
          ),
        );
        expect(session, isNotNull);
        for (final input in inputs) {
          expect(
            await page.connectDevice(
              page.resolveAddress(input).device!,
              openWindow: false,
            ),
            same(session),
            reason: input,
          );
        }
      }
      await tester.enterText(
        find.byKey(const ValueKey('file-center-target')),
        'shared',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('有多台设备使用这个名称'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('rename starts with the alias, host name or an empty field', (
    tester,
  ) async {
    await _showDevices(tester, _NamedDevicesDesktop(), 'devices');
    final page = tester.widget<DevicesPage>(find.byType(DevicesPage));
    for (final (address, expected) in [
      ('192.0.2.12', 'Studio'),
      ('192.0.2.11', 'Office-PC'),
      ('192.0.2.13', ''),
    ]) {
      final device = page.devices.singleWhere((d) => d.address == address);
      page.onAction(device, RecentAction.rename);
      await tester.pumpAndSettle();
      final field = find.descendant(
        of: find.byType(NdModal),
        matching: find.byType(NdInput),
      );
      expect(tester.widget<NdInput>(field).controller.text, expected);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty recents link opens the devices page', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(TwinsillApp(validator: _Targets()));
    await tester.pumpAndSettle();
    expect(find.text('连接过的设备会显示在这里。'), findsOneWidget);
    await tester.tap(find.text('查看全部'));
    await tester.pumpAndSettle();
    expect(find.text('正在访问本机'), findsOneWidget);
  });

  testWidgets(
    'recent connections support mouse double-click, excluding disabled file shortcuts',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 650);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final device = RecentDevice.fromDirectory({
        'device': '123456789',
        'label': '工作站',
        'host_name': '工作站',
        'origin': 'https://example.org',
      });
      final requests = <(RecentDevice, DeviceConnectionMode)>[];
      await tester.pumpWidget(
        _assistSurface(
          devices: [device],
          canRequestFiles: false,
          recentConnected: (entry) => entry == device,
          onConnectRecent: (entry, mode) => requests.add((entry, mode)),
        ),
      );
      expect(find.byTooltip('返回会话'), findsOneWidget);
      expect(find.byTooltip('远程控制'), findsNothing);
      Future<void> doubleClick(Finder target) async {
        await tester.tap(target, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 90));
        await tester.tap(target, kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
      }

      await doubleClick(find.byTooltip('文件传输'));
      expect(requests, isEmpty);
      await doubleClick(find.byType(NdDeviceCover));
      expect(requests, [(device, DeviceConnectionMode.control)]);
    },
  );

  for (final count in [1, 2, 3]) {
    testWidgets('recent cards keep their column width (device count $count)', (
      tester,
    ) async {
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      tester.view.devicePixelRatio = 1;
      final devices = [
        RecentDevice.fromDirectory({
          'device': '123456789',
          'label': '123456789',
          'host_name': '工作站',
          'host_os': 'windows',
          'origin': 'https://example.org',
        }),
        for (final name in ['会议室', '很长的设备名称用于检查紧凑窗口中的文字省略', '第四台'])
          RecentDevice(
            endpoint: '[fd00:abcd:1234:5678::1]:21118',
            address: 'fd00:abcd:1234:5678::1',
            port: 21118,
            label: name,
            remembered: false,
          ),
      ];
      final requests = <(RecentDevice, DeviceConnectionMode)>[];
      final recent = find.byKey(const ValueKey('assist-recent'));
      Finder within(String label) =>
          find.descendant(of: recent, matching: find.text(label));
      for (final size in [
        const Size(1000, 650),
        const Size(1033, 650),
        const Size(1054, 650),
        const Size(880, 580),
        const Size(1160, 740),
        const Size(800, 950),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(
          _assistSurface(
            devices: count == 3 ? devices : devices.take(count).toList(),
            recentOnline: (device) =>
                device == devices[2] ? null : device == devices.first,
            onConnectRecent: (device, mode) => requests.add((device, mode)),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final label in [
          '最近连接',
          '查看全部',
          '工作站',
          '123 456 789',
          '在线',
          if (count >= 2) '离线',
          if (count == 3) '未知',
        ]) {
          expect(within(label), findsOneWidget);
        }
        expect(within('第四台'), findsNothing);
        final control = find.descendant(
          of: recent,
          matching: find.byTooltip('远程控制'),
        );
        final files = find.descendant(
          of: recent,
          matching: find.byTooltip('文件传输'),
        );
        expect(within('远控'), findsNWidgets(count));
        expect(within('Windows'), findsOneWidget);
        expect(control, findsNWidgets(count));
        expect(files, findsNWidgets(count));
        final cards = find.descendant(
          of: recent,
          matching: find.byType(NdDeviceCard),
        );
        expect(cards, findsNWidgets(count));
        final first = tester.getRect(cards.first);
        final last = tester.getRect(cards.last);
        final right = tester
            .getRect(find.byType(NdSegmented<AssistMode>))
            .right;
        expect(first.left, tester.getRect(recent).left);
        if (count >= 2) {
          final second = tester.getRect(cards.at(1));
          expect(first.top, second.top);
          expect(second.left - first.right, closeTo(NdSpace.sm, .001));
        }
        final width = tester.getSize(cards.first).width;
        final columns = size.width == 800 ? 2 : 3;
        expect(
          width * columns + NdSpace.sm * (columns - 1),
          closeTo(right - first.left, .001),
        );
        for (var i = 1; i < count; i++) {
          expect(tester.getSize(cards.at(i)).width, width);
        }
        if (count == 3 && size.width == 800) {
          expect(last.top, greaterThan(first.bottom));
          expect(last.left, first.left);
          expect(tester.getRect(cards.at(1)).right, closeTo(right, .001));
        } else {
          expect(last.top, first.top);
          if (count == columns) {
            expect(last.right, closeTo(right, .001));
          } else {
            expect(last.right, lessThan(right));
          }
        }
        expect(
          tester.getCenter(within('在线')).dy,
          lessThan(tester.getCenter(files.first).dy),
        );
        final cover = find.descendant(
          of: cards.first,
          matching: find.byType(NdDeviceCover),
        );
        expect(tester.getSize(cover).height, size.height < 640 ? 54 : 62);
        expect(
          tester.getCenter(control.first).dy,
          tester.getCenter(files.first).dy,
        );
        expect(tester.getRect(recent).bottom, lessThanOrEqualTo(size.height));
        await tester.tap(control.first);
        await tester.tap(files.last);
        expect(requests, [
          (devices.first, DeviceConnectionMode.control),
          (devices[count - 1], DeviceConnectionMode.files),
        ]);
        requests.clear();
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets(
    'split assistance keeps equal panels and six recents, stacking below 600',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final devices = [
        for (var i = 0; i < 7; i++)
          RecentDevice.fromDirectory({
            'device': '12345678$i',
            'label': '工作站 $i',
            'host_os': 'windows',
            'origin': 'https://example.test',
          }),
      ];
      final local = find.byKey(const ValueKey('assist-local-card'));
      final remote = find.byKey(const ValueKey('assist-remote-card'));
      final cards = find.byType(NdDeviceCard);
      for (final size in [
        const Size(1000, 650),
        const Size(880, 580),
        const Size(872, 650),
        const Size(871, 650),
      ]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          _assistSurface(layout: AssistLayout.split, devices: devices),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final left = tester.getRect(local);
        final right = tester.getRect(remote);
        if (size.width >= 872) {
          expect(left.right, lessThan(right.left));
          expect(left.top, right.top);
          expect(left.height, right.height);
          expect(left.width / right.width, closeTo(42 / 58, .001));
          expect(
            tester.getBottomLeft(cards.last).dy,
            lessThanOrEqualTo(size.height),
          );
          expect(
            tester.getBottomRight(find.byKey(const ValueKey('assist-id'))).dy,
            lessThan(
              tester
                  .getTopLeft(find.byKey(const ValueKey('assist-password')))
                  .dy,
            ),
          );
          expect(
            tester.getTopLeft(find.byKey(const ValueKey('assist-copy'))).dy,
            greaterThan(tester.getBottomRight(find.text('本机识别码')).dy),
          );
        } else {
          expect(left.bottom, lessThan(right.top));
          expect(left.width, right.width);
        }
        expect(cards, findsNWidgets(6));
        expect(find.byType(NdQuickConnectCapsule), findsNWidgets(6));
        expect(
          tester.getTopLeft(cards.at(2)).dy,
          tester.getTopLeft(cards.first).dy,
        );
        expect(
          tester.getTopLeft(cards.at(3)).dy,
          greaterThan(tester.getBottomLeft(cards.first).dy),
        );
        expect(
          tester.getTopLeft(cards.at(5)).dx,
          tester.getTopLeft(cards.at(2)).dx,
        );
      }
      await tester.binding.setSurfaceSize(const Size(880, 580));
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      await tester.pumpAndSettle();
      await tester.tap(find.text('局域网直连'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('assist-password')),
        'Ab12Cd',
      );
      await tester.pumpAndSettle();
      expect(find.text('用安全密码验证'), findsNothing);
      expect(tester.getSize(local).height, tester.getSize(remote).height);
      for (final key in ['assist-connect-files', 'assist-connect']) {
        final button = find.byKey(ValueKey(key));
        await tester.ensureVisible(button);
        expect(button.hitTestable(), findsOneWidget);
        expect(
          tester.getRect(remote).contains(tester.getBottomRight(button)),
          isTrue,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('receiver hints and password choices fit the minimum window', (
    tester,
  ) async {
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(880, 580);
    final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
      ..loading = false
      ..directoryDevice = '482071357'
      ..directoryCode = 'Ko9dQ7';
    addTearDown(host.dispose);
    final devices = [
      for (final id in ['123456789', '234567890', '345678901'])
        RecentDevice.fromDirectory({
          'device': id,
          'label': id,
          'origin': 'https://example.org',
        }),
    ];
    Widget surface(bool active) =>
        _assistSurface(host: host, devices: devices, active: active);
    await tester.pumpWidget(surface(true));
    final local = find.byKey(const ValueKey('assist-local-card'));
    final password = find.byKey(const ValueKey('assist-password'));
    final connect = find.byKey(const ValueKey('assist-connect'));
    final recent = find.byKey(const ValueKey('assist-recent'));
    expect(
      find.descendant(of: local, matching: find.text('尚未配置 ID 服务')),
      findsOneWidget,
    );
    final before = tester.getRect(connect);
    await tester.tap(find.byTooltip('显示识别码'));
    expect(find.textContaining('修改权限'), findsNothing);
    expect(find.textContaining('持有连接密码的人'), findsNothing);
    expect(find.textContaining('临时密码不会自动到期'), findsNothing);
    await tester.tap(find.byTooltip('显示临时密码'));
    await tester.enterText(password, 'Ab12Cd');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('显示对方密码'));
    await tester.pumpAndSettle();
    expect(find.text('用安全密码验证'), findsNothing);
    expect(tester.getRect(connect), before);
    expect(tester.getRect(recent).bottom, lessThanOrEqualTo(580));
    expect(tester.widget<TextField>(password).obscureText, isFalse);
    expect(find.text('482 071 357'), findsOneWidget);
    expect(find.text('Ko9dQ7'), findsOneWidget);
    await tester.pumpWidget(surface(false));
    expect(tester.widget<TextField>(password).controller!.text, isEmpty);
    expect(tester.widget<TextField>(password).obscureText, isTrue);
    expect(find.text('482 *** 357'), findsOneWidget);
    expect(find.text('Ko9dQ7'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'enlarged text leaves both connection actions reachable at narrow widths',
    (tester) async {
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final width in [880.0, 712.0]) {
        tester.view.physicalSize = Size(width, 950);
        await tester.pumpWidget(_assistSurface(devices: const []));
        await tester.enterText(
          find.byKey(const ValueKey('assist-password')),
          'Ab12Cd',
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final card = tester.getRect(
          find.byKey(const ValueKey('assist-remote-card')),
        );
        for (final key in ['assist-connect-files', 'assist-connect']) {
          final bounds = tester.getRect(find.byKey(ValueKey(key)));
          expect(card.contains(bounds.topLeft), isTrue);
          expect(card.contains(bounds.bottomRight), isTrue);
        }
      }
    },
  );

  testWidgets(
    'a LAN address without an alias shows its group and respects file access',
    (tester) async {
      const endpoint = '192.168.1.24:53980';
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(1000, 650));
      await tester.pumpWidget(
        _assistSurface(
          brightness: Brightness.dark,
          canRequestFiles: false,
          onConnectRecent: (_, _) {},
          devices: const [
            RecentDevice(
              endpoint: endpoint,
              address: '192.168.1.24',
              port: 53980,
              label: endpoint,
              remembered: false,
              group: '办公室',
            ),
          ],
        ),
      );
      final title = find.text(endpoint);
      final subtitle = find.text('局域网直连 · 办公室');
      expect(
        tester.getRect(title).bottom,
        lessThanOrEqualTo(tester.getRect(subtitle).top),
      );
      final card = find.ancestor(
        of: title,
        matching: find.byType(NdDeviceCard),
      );
      final files = find.descendant(
        of: find.byTooltip('文件传输'),
        matching: find.byType(NdTappable),
      );
      expect(tester.widget<NdTappable>(files).semanticLabel, '文件');
      expect(tester.widget<NdTappable>(files).onPressed, isNull);
      expect(tester.widget<NdDeviceCard>(card).hovered, isFalse);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(card));
      await tester.pump();
      expect(tester.widget<NdDeviceCard>(card).hovered, isTrue);
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(tester.widget<NdDeviceCard>(card).hovered, isFalse);
    },
  );

  testWidgets(
    'stale directory replies cannot update the file page or a resumed device page',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1060, 730));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final native = _RecentDesktop();
      native.directory.complete([
        {
          'device': '471572429',
          'label': 'Example',
          'origin': 'https://example.test',
          'connected_at': 12,
        },
      ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(
            Brightness.light,
            platform: TargetPlatform.windows,
          ),
          home: AppShell(validator: _Targets(), desktop: native),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> go(String page) async {
        await tester.tap(find.byKey(ValueKey('workspace-nav-$page')));
        await tester.pumpAndSettle();
      }

      DevicesPage page() =>
          tester.widget<DevicesPage>(find.byType(DevicesPage));
      await go('devices');
      final device = page().devices.singleWhere((d) => d.origin != null);
      final first = native.probe = Completer<Object?>();
      page().onAction(device, RecentAction.presence);
      expect(native.presenceChecks, 1);
      await go('transfer');
      first.complete({'online': false});
      await tester.pumpAndSettle();
      final recipient = tester
          .widget<TransferPage>(find.byType(TransferPage))
          .devices
          .singleWhere((d) => d.device.origin != null);
      expect(recipient.online, isNull);
      expect(recipient.canSelect, isTrue);
      await go('devices');
      final second = native.probe = Completer<Object?>();
      page().onAction(device, RecentAction.presence);
      expect(native.presenceChecks, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      native.probe = null;
      page().onAction(device, RecentAction.presence);
      await tester.pumpAndSettle();
      expect(page().presence(device), isTrue);
      second.complete({'online': false});
      await tester.pumpAndSettle();
      expect(page().presence(device), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'recents exclude this host, deduplicate and only poll the active directory',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1033, 650));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final native = _RecentDesktop();
      final periods = <Duration>[];
      await runZoned(
        () async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildNexDeskTheme(
                Brightness.light,
                platform: TargetPlatform.windows,
              ),
              home: AppShell(validator: _Targets(), desktop: native),
            ),
          );
          final page = find.byType(AssistPage);
          tester.widget<AssistPage>(page).host!.identity = 'self';
          native.directory.complete([
            for (final (id, label, time) in [
              ('123456789', '123 456 789', 4),
              ('123456789', '较早记录', 3),
              ('234567890', '第三台', 2),
              ('345678901', '第四台', 1),
            ])
              {
                'origin': 'https://other.example.org',
                'device': id,
                'label': label,
                'connected_at': time,
              },
          ]);
          await tester.pumpAndSettle();
          expect(
            tester.widget<AssistPage>(page).recentDevices.map((d) => d.label),
            ['会议室', '123 456 789', '第三台'],
          );
          final code = find.text('123 456 789');
          expect(code, findsOneWidget);
          final card = find.ancestor(
            of: code,
            matching: find.byType(NdDeviceCard),
          );
          expect(
            find.descendant(of: card, matching: find.text('远程设备')),
            findsOneWidget,
          );
          final subtitle = find.descendant(
            of: card,
            matching: find.text('设备 ID'),
          );
          expect(subtitle, findsOneWidget);
          expect(
            tester.getRect(code).bottom,
            lessThanOrEqualTo(tester.getRect(subtitle).top),
          );
          expect(
            tester.widget<Text>(code).style?.fontSize,
            NdTextStyle.heading.fontSize,
          );
          expect(periods, contains(const Duration(seconds: 15)));
          expect(periods, isNot(contains(const Duration(seconds: 30))));
          await tester.pump(const Duration(seconds: 31));
          expect(native.presenceChecks, 0);
          await tester.pumpWidget(const SizedBox.shrink());
        },
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, duration, callback) {
            periods.add(duration);
            return parent.createPeriodicTimer(zone, duration, callback);
          },
        ),
      );
    },
  );

  testWidgets(
    'appearance previews, layouts and Ctrl+K stay in sync across pages and restarts',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 650));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final desktop = _LayoutDesktop();
      desktop.directory.complete([
        for (var i = 0; i < 7; i++)
          {
            'device': '12345678$i',
            'label': '设备 $i',
            'host_os': 'windows',
            'origin': 'https://example.test',
            'connected_at': 30 - i,
          },
      ]);
      Future<void> openApp() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(
              Brightness.light,
              platform: TargetPlatform.windows,
            ),
            home: AppShell(validator: _Targets(), desktop: desktop),
          ),
        );
        await tester.pumpAndSettle();
      }

      Future<void> tap(String key) async {
        final target = find.byKey(ValueKey(key));
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      final cards = find.byType(NdDeviceCover);
      DeviceCoverStyle currentCover() =>
          NdDeviceCoverScope.of(tester.element(cards.first));
      await openApp();
      expect(cards, findsNWidgets(3));
      expect(currentCover(), DeviceCoverStyle.soft);
      await tap('workspace-nav-settings');
      await tap('settings-category-appearance');
      expect(find.text('主题与视觉'), findsOneWidget);
      expect(find.text('工作台布局与窗口'), findsOneWidget);
      expect(cards, findsNWidgets(2));
      expect(
        tester.widgetList<NdDeviceCover>(cards).map((w) => w.style),
        DeviceCoverStyle.values,
      );
      await tap('settings-cover-preview-slate');
      expect(desktop.saved.deviceCoverStyle, DeviceCoverStyle.slate);
      expect(
        tester
            .widget<NdTappable>(
              find.byKey(const ValueKey('settings-cover-preview-slate')),
            )
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<NdSegmented<DeviceCoverStyle>>(
              find.byType(NdSegmented<DeviceCoverStyle>),
            )
            .value,
        DeviceCoverStyle.slate,
      );
      for (final label in ['左右双核', '列表']) {
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(desktop.saved.assistLayout, AssistLayout.split);
      expect(desktop.saved.devicesLayout, DevicesLayout.list);
      await tap('workspace-nav-assist');
      expect(cards, findsNWidgets(6));
      expect(currentCover(), DeviceCoverStyle.slate);
      await tap('workspace-nav-transfer');
      expect(currentCover(), DeviceCoverStyle.slate);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(NdCommandPalette),
          matching: find.byType(TextField),
        ),
        '封面',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换设备卡片封面风格'));
      await tester.pumpAndSettle();
      expect(currentCover(), DeviceCoverStyle.soft);
      expect(desktop.saved.deviceCoverStyle, DeviceCoverStyle.soft);
      await tap('workspace-nav-assist');
      expect(currentCover(), DeviceCoverStyle.soft);
      expect(cards, findsNWidgets(6));
      await tester.pumpWidget(const SizedBox.shrink());
      await openApp();
      expect(
        tester.widget<AssistPage>(find.byType(AssistPage)).layout,
        AssistLayout.split,
      );
      expect(cards, findsNWidgets(6));
      await tap('workspace-nav-settings');
      await tap('settings-category-appearance');
      expect(
        tester
            .widget<NdSegmented<DevicesLayout>>(
              find.byType(NdSegmented<DevicesLayout>),
            )
            .value,
        DevicesLayout.list,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('keeps the same flat navigation order in both sidebar widths', (
    tester,
  ) async {
    useEmbeddedWall();
    await tester.binding.setSurfaceSize(const Size(1100, 690));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const channel = MethodChannel('dev.nexdesk/background');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'appVersion' => '3.2.1',
        'status' => <String, Object?>{},
        _ => throw MissingPluginException(),
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(TwinsillApp(validator: _Targets()));
    await tester.pumpAndSettle();

    expect(find.text('v3.2.1'), findsOneWidget);
    expect(
      tester.getCenter(find.text('v3.2.1')).dx,
      lessThan(
        tester.getRect(find.byKey(const ValueKey('assist-local-card'))).left,
      ),
    );
    const items = [
      (WorkspaceDestination.assist, '远程协助', '允许连接本机'),
      (WorkspaceDestination.wall, '屏幕墙', '屏幕墙用于同时监看与群控多台设备'),
      (WorkspaceDestination.devices, '设备', '正在访问本机'),
      (WorkspaceDestination.transfer, '文件中心', '确认发送'),
      (WorkspaceDestination.settings, '设置', '系统运行'),
      (WorkspaceDestination.feedback, '诊断与反馈', '导出本地诊断包'),
    ];
    Finder nav(WorkspaceDestination item) =>
        find.byKey(ValueKey('workspace-nav-${item.name}'));

    void expectSidebar({required bool compact}) {
      final sidebar = find.byType(WorkspaceSidebar);
      expect(tester.getSize(sidebar).width, compact ? 64 : 224);
      for (final heading in ['工作台', '系统']) {
        expect(
          find.descendant(of: sidebar, matching: find.text(heading)),
          findsNothing,
        );
      }
      Rect? previous;
      for (final (destination, label, _) in items) {
        final item = nav(destination);
        expect(
          find.descendant(
            of: item,
            matching: compact ? find.byTooltip(label) : find.text(label),
          ),
          findsOneWidget,
        );
        final bounds = tester.getRect(item);
        if (previous != null) {
          expect(bounds.top - previous.bottom, NdSpace.xs);
        }
        previous = bounds;
      }
    }

    expectSidebar(compact: false);
    await tester.tap(find.byKey(const ValueKey('workspace-commands')));
    await tester.pumpAndSettle();
    final commands = tester.widget<NdCommandPalette>(
      find.byType(NdCommandPalette),
    );
    expect(commands.commands.map((command) => command.label), [
      for (final (_, label, _) in items) label == '屏幕墙' ? '打开屏幕墙' : '前往$label',
      '连接新设备',
      '切换设备卡片封面风格',
    ]);
    final fileCenter = find.text('前往文件中心');
    await tester.ensureVisible(fileCenter);
    await tester.tap(fileCenter);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('file-center-confirm-send')),
      findsOneWidget,
    );

    for (final (destination, _, content) in items) {
      await tester.tap(nav(destination));
      await tester.pumpAndSettle();
      expect(find.text(content), findsOneWidget);
    }
    await tester.binding.setSurfaceSize(const Size(300, 550));
    await tester.pumpAndSettle();
    expectSidebar(compact: true);
  });

  testWidgets(
    'pastes and clears targets and connects with the password Enter key',
    (tester) async {
      String clipboard = ' 012 345 678\n';
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': clipboard};
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final validator = _Targets();
      await tester.pumpWidget(TwinsillApp(validator: validator));
      await tester.pumpAndSettle();
      final id = find.byKey(const ValueKey('assist-id'));
      final lan = find.byKey(const ValueKey('assist-ip'));
      final port = find.byKey(const ValueKey('assist-port'));
      final code = find.byKey(const ValueKey('assist-password'));
      final connect = find.byKey(const ValueKey('assist-connect'));
      expect(tester.widget<NdButton>(connect).onPressed, isNull);
      await tester.tap(find.byTooltip('粘贴'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(id).controller!.text, '012 345 678');
      expect(tester.widget<TextField>(id).focusNode!.hasFocus, isTrue);
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(code).focusNode!.hasFocus, isTrue);
      await tester.enterText(code, 'Ab12Cd');
      await tester.pump();
      expect(validator.device, '012345678');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(find.text('当前构建未加载远控核心。'), findsOneWidget);

      await tester.tap(find.text('局域网直连'));
      await tester.pumpAndSettle();
      clipboard = ' [fd00::20] ： 49313 ';
      await tester.tap(find.byTooltip('粘贴'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(lan).controller!.text, 'fd00::20');
      expect(tester.widget<TextField>(port).controller!.text, '49313');
      await tester.enterText(code, 'Ab12Cd');
      await tester.pump();
      expect(validator.endpoint, ('fd00::20', '49313'));
      await tester.tap(find.byTooltip('清空输入'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(lan).controller!.text, isEmpty);
      expect(tester.widget<NdButton>(connect).onPressed, isNull);
    },
  );

  testWidgets('allows checking the password and submitting it by keyboard', (
    tester,
  ) async {
    ConnectionPassword? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await askConnectionPassword(
                context,
                target: '123456789',
                saved: false,
                offersCollaboration: true,
              );
            },
            child: const Text('打开密码输入'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开密码输入'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('connection-password'));
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    final confirm = find.widgetWithText(NdButton, '确认连接');
    for (final entry in {
      '12345': false,
      'ab 123': false,
      '123456': true,
      'Ab#123': true,
      'Abc1234': true,
      'Ab12Cd': true,
    }.entries) {
      await tester.enterText(field, entry.key);
      await tester.pumpAndSettle();
      expect(find.text('用安全密码验证'), findsNothing);
      expect(tester.widget<NdButton>(confirm).onPressed != null, entry.value);
    }
    await tester.tap(find.byTooltip('显示输入的密码'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).obscureText, isFalse);
    await tester.tap(find.byTooltip('隐藏输入的密码'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    expect(result?.code, 'Ab12Cd');
  });
}

Widget _assistSurface({
  required List<RecentDevice> devices,
  AssistLayout layout = AssistLayout.stacked,
  HostController? host,
  bool active = true,
  bool canRequestFiles = true,
  Brightness brightness = Brightness.light,
  bool? Function(RecentDevice)? recentOnline,
  bool Function(RecentDevice)? recentConnected,
  void Function(RecentDevice, DeviceConnectionMode)? onConnectRecent,
}) => MaterialApp(
  theme: buildNexDeskTheme(brightness, platform: TargetPlatform.windows),
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.only(left: 224, top: 36),
      child: AssistPage(
        layout: layout,
        validator: _Targets(),
        host: host,
        connecting: false,
        active: active,
        canRequestFiles: canRequestFiles,
        onConnect: (_, _) async {},
        onReceiverChanged: (_) async {},
        onSettings: () {},
        recentDevices: devices,
        recentOnline: recentOnline,
        recentConnected: recentConnected,
        onConnectRecent: onConnectRecent,
      ),
    ),
  ),
);

class _LayoutDesktop extends _RecentDesktop {
  WorkspacePreferences saved = const WorkspacePreferences();

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    switch (request['operation']) {
      case 'workspace_preferences':
        return saved.toJson();
      case 'save_workspace_preferences':
        saved = WorkspacePreferences.fromJson(request['settings']);
        return saved.toJson();
      default:
        return super.local(request);
    }
  }
}

class _RecentDesktop extends MenuDesktopFixture {
  int recentReads = 0;
  final directory = Completer<List<Map<String, Object>>>();
  int presenceChecks = 0;
  Completer<Object?>? probe;

  @override
  bool get supportsDirectory => true;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    switch (request['operation']) {
      case 'desktop_preferences':
        throw StateError('No receiver in this test');
      case 'directory_recent':
        return directory.future;
      case 'directory_presence':
        presenceChecks++;
        if (probe case final pending?) return pending.future;
        return {'online': true};
      case 'recent':
        recentReads++;
        return [
          for (final (address, label, time) in [
            ('192.0.2.1', '本机', 7),
            ('192.0.2.2', '会议室', 6),
            ('::ffff:192.0.2.2', '重复地址', 5),
          ])
            {
              'endpoint': '$address:21118',
              'address': address,
              'port': 21118,
              'identity': label == '本机' ? 'self' : null,
              'label': label,
              'connected_at': time,
            },
        ];
      default:
        return super.local(request);
    }
  }
}

Future<void> _showDevices(
  WidgetTester tester,
  _NamedDevicesDesktop native,
  String page,
) async {
  await tester.binding.setSurfaceSize(const Size(1000, 650));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  native.collaboration.grant = CollaborationCapability.fileWrite.bit;
  native.directory.complete([]);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexDeskTheme(Brightness.light),
      home: AppShell(validator: _Targets(), desktop: native),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey('workspace-nav-$page')));
  await tester.pumpAndSettle();
}

class _NamedDevicesDesktop extends _RecentDesktop {
  @override
  DesktopInfo inspect(int viewer) => DesktopInfo(identity: 'fixture-$viewer');

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    switch (request['operation']) {
      case 'discover_lan':
        return {
          'status': 'ready',
          'devices': [
            {
              'address': '192.0.2.10',
              'port': 53980,
              'label': 'NexDesk-AABBCCDD',
              'os': 'windows',
              'version': '1.0.0',
            },
          ],
        };
      case 'recent':
        return [
          for (final (address, alias, hostName) in [
            ('192.0.2.11', null, 'Office-PC'),
            ('192.0.2.12', 'Studio', 'Dev-Box'),
            ('192.0.2.13', null, null),
            ('192.0.2.14', 'Shared', null),
            ('192.0.2.15', null, 'SHARED'),
          ])
            {
              'endpoint': '$address:53980',
              'address': address,
              'port': 53980,
              if (address == '192.0.2.11') 'identity': 'fixture-2',
              if (address == '192.0.2.12') 'identity': 'fixture-3',
              'label': alias ?? '$address:53980',
              'host_name': hostName,
            },
        ];
      default:
        return super.local(request);
    }
  }
}

class _Targets implements TargetValidator {
  String? device;
  (String, String)? endpoint;

  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkDeviceId(String id) {
    device = id;
    return RegExp(r'^[0-9]{9}$').hasMatch(id) ? null : TargetIssue.deviceId;
  }

  @override
  TargetIssue? checkLan(String address, String port) {
    endpoint = (address, port);
    return InternetAddress.tryParse(address) == null
        ? TargetIssue.address
        : null;
  }
}
