import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/add_device_dialogs.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
import 'package:twinsill_desktop/devices/devices_page.dart';
import 'package:twinsill_desktop/devices/lan_discovery.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart' show RecentDevice;
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/wall/wall_session.dart';

import '../test_support/session_menu_fixture.dart';

final _office = RecentDevice.fromDirectory(const {
  'device': '123456789',
  'origin': 'https://example.test',
  'identity': 'trusted',
  'label': '办公室工作站',
  'remembered': true,
  'group': '设计组',
});
const _saved = RecentDevice(
  endpoint: '192.168.1.10:53980',
  address: '192.168.1.10',
  port: 53980,
  label: '会议室电脑',
  remembered: false,
);
const _nearby = DiscoveredLanDevice(
  '192.168.1.20',
  53980,
  '开发机',
  'linux',
  '0.1.16',
);
const _actions = ['远程控制', '文件传输', '加入屏幕墙', '更多'];

final _list = find.byKey(const PageStorageKey('device-list'));
final _local = find.byKey(const ValueKey('device-local'));
Finder _inList(String text) =>
    find.descendant(of: _list, matching: find.text(text));
Finder _button(String label) => find.widgetWithText(NdButton, label);

void _window(WidgetTester tester, [Size size = const Size(1000, 650)]) {
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
}

Widget _page({
  Brightness brightness = Brightness.light,
  DevicesLayout layout = DevicesLayout.split,
  DeviceCoverStyle cover = DeviceCoverStyle.soft,
  List<RecentDevice>? devices,
  double scale = 1,
  HostController? host,
  bool connecting = false,
  WallSession? session,
  bool Function(RecentDevice)? onExternalWall,
  bool Function(RecentDevice)? fileConnected,
  bool? Function(RecentDevice)? presence,
  VoidCallback? onAdd,
  void Function(RecentDevice, DeviceConnectionMode)? onConnect,
  void Function(RecentDevice, RecentAction)? onAction,
}) => MaterialApp(
  theme: buildNexDeskTheme(brightness, platform: TargetPlatform.windows),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: NdDeviceCoverScope(
      style: cover,
      child: NdToastOverlay(child: child!),
    ),
  ),
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.only(left: 224, top: 36),
      child: DevicesPage(
        layout: layout,
        host: host,
        devices: devices ?? [_office, _saved],
        discovered: const [_nearby],
        presence: presence ?? (device) => device == _office,
        sessionFor: (device) => device == _office ? session : null,
        onExternalWall: onExternalWall,
        fileConnected: fileConnected,
        connecting: connecting,
        canRequestFiles: true,
        onAdd: onAdd ?? () {},
        onConnect: onConnect ?? (_, _) {},
        onAction: onAction ?? (_, _) {},
      ),
    ),
  ),
);

final _drawer = find.byKey(const ValueKey('devices-detail-drawer'));
final _banner = find.byKey(const ValueKey('devices-local-banner'));
final _cards = find.byType(NdDeviceCard);
final _rows = find.byType(NdDeviceListRow);
Finder _within(Finder element, Finder target) =>
    find.descendant(of: element, matching: target);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

class _WorkbenchDesktop extends MenuDesktopFixture {
  @override
  bool get supportsDirectory => false;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    switch (request['operation']) {
      case 'desktop_preferences':
        throw StateError('No receiver in this test');
      case 'workspace_preferences':
        return {'devices_layout': 'list'};
      case 'recent':
        return [
          {
            'endpoint': _saved.endpoint,
            'address': _saved.address,
            'port': _saved.port,
            'label': _saved.label,
          },
        ];
      default:
        return super.local(request);
    }
  }
}

void _workbenchTests() {
  testWidgets('mouse double-click opens control once on each device surface', (
    tester,
  ) async {
    _window(tester);
    final requests = <(RecentDevice, DeviceConnectionMode)>[];
    Widget page(DevicesLayout layout) => _page(
      layout: layout,
      onConnect: (device, mode) => requests.add((device, mode)),
    );
    Future<void> doubleClick(Finder label) async {
      final point = tester.getCenter(label);
      await tester.tapAt(point, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 90));
      await tester.tapAt(point, kind: PointerDeviceKind.mouse);
      await tester.pump(kDoubleTapTimeout);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(page(DevicesLayout.split));
    await doubleClick(_inList(_office.label));
    expect(requests, [(_office, DeviceConnectionMode.control)]);
    await tester.pumpWidget(page(DevicesLayout.list));
    await tester.pumpAndSettle();
    for (final (surface, fileAction, list) in [
      (_cards.first, find.byTooltip('文件传输'), false),
      (_rows.first, _button('文件'), true),
    ]) {
      if (list) {
        await _tap(tester, find.byTooltip('列表视图'));
      }
      requests.clear();
      await doubleClick(_within(surface, find.text(_office.label)));
      expect(requests, [(_office, DeviceConnectionMode.control)]);
      expect(_drawer, findsNothing);
      requests.clear();
      await doubleClick(_within(surface, fileAction));
      expect(requests, [
        (_office, DeviceConnectionMode.files),
        (_office, DeviceConnectionMode.files),
      ]);
      expect(_drawer, findsNothing);
      requests.clear();
      expect(find.text('仅观看'), findsNothing);
      await _tap(tester, _within(surface, find.byTooltip('设备详情与更多操作')));
      await _tap(tester, find.text('仅观看'));
      expect(requests, [(_office, DeviceConnectionMode.view)]);
      expect(_drawer, findsNothing);
    }
  });

  testWidgets(
    'mouse opens the drawer from sidebar focus and Escape closes one layer at a time',
    (tester) async {
      _window(tester);
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: AppShell(validator: null, desktop: _WorkbenchDesktop()),
        ),
      );
      await tester.pumpAndSettle();
      final devices = find.byKey(const ValueKey('workspace-nav-devices'));
      await _tap(tester, devices);
      final sidebar = tester
          .widget<Focus>(_within(devices, find.byType(Focus)).first)
          .focusNode!;
      sidebar.requestFocus();
      await tester.pump();
      expect(sidebar.hasPrimaryFocus, isTrue);

      Future<void> open() async {
        await tester.tap(_cards.first, kind: PointerDeviceKind.mouse);
        await tester.pump(kDoubleTapTimeout);
        await tester.pumpAndSettle();
        expect(_drawer, findsOneWidget);
      }

      Future<void> escape() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }

      await open();
      await escape();
      expect(_drawer, findsNothing);
      await open();
      final scope = FocusScope.of(tester.element(_drawer));
      final steps = scope.traversalDescendants.length + 1;
      for (var i = 0; i < steps; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(scope.hasFocus, isTrue);
      }
      expect(scope.focusedChild, isNotNull);
      await escape();
      expect(_drawer, findsNothing);

      await open();
      await _tap(tester, _within(_drawer, _button('编辑别名')));
      expect(find.byType(NdModal), findsOneWidget);
      await escape();
      expect(find.byType(NdModal), findsNothing);
      expect(_drawer, findsOneWidget);
      await escape();
      expect(_drawer, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'the appearance preference selects the workbench and its shared add dialog',
    (tester) async {
      _window(tester);
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: const AppShell(validator: null),
        ),
      );
      Future<void> switchLayout(String label) async {
        await _tap(
          tester,
          find.byKey(const ValueKey('workspace-nav-settings')),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-category-appearance')),
        );
        await _tap(tester, find.text(label));
        await _tap(tester, find.byKey(const ValueKey('workspace-nav-devices')));
      }

      await switchLayout('列表');
      expect(
        tester.widget<DevicesPage>(find.byType(DevicesPage)).layout,
        DevicesLayout.list,
      );
      expect(find.byType(NdViewModeToggle), findsOneWidget);
      await _tap(tester, _button('添加设备'));
      expect(find.byType(AddDeviceDialog), findsOneWidget);
      await _tap(tester, _button('取消'));
      await switchLayout('分栏详情');
      expect(tester.getSize(_list).width, 248);
      expect(find.byType(NdViewModeToggle), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'removing a saved LAN device dismisses management even if discovery keeps it visible',
    (tester) async {
      _window(tester);
      await tester.pumpWidget(
        _page(layout: DevicesLayout.list, devices: [_nearby.asTarget()]),
      );
      await _tap(tester, find.text(_nearby.label));
      expect(_within(_drawer, _button('移除记录')), findsOneWidget);
      await tester.pumpWidget(
        _page(layout: DevicesLayout.list, devices: const []),
      );
      expect(_drawer, findsNothing);
      expect(_cards, findsOneWidget);
      await _tap(tester, find.text(_nearby.label));
      expect(_drawer, findsOneWidget);
      expect(_within(_drawer, _button('移除记录')), findsNothing);
    },
  );

  testWidgets(
    'the drawer exposes the terminal action for an eligible wall session',
    (tester) async {
      _window(tester);
      final native = MenuDesktopFixture();
      final session =
          WallSession(
              native,
              SessionWindowLaunch(
                viewer: 2,
                address: _office.address,
                port: 0,
                origin: _office.origin,
                settings: const DesktopSettings(),
                saved: true,
              ),
            )
            ..frames = native.preview.inspect(2)
            ..info = native.info;
      addTearDown(session.dispose);
      await tester.pumpWidget(
        _page(layout: DevicesLayout.list, session: session),
      );
      await _tap(tester, find.text(_office.label));
      expect(
        tester.widget<NdButton>(_within(_drawer, _button('远程终端'))).onPressed,
        isNotNull,
      );
      expect(_within(_drawer, _button('断开会话')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final size in const [Size(880, 580), Size(1000, 650)]) {
    testWidgets('three columns and both shortcut sets at $size', (
      tester,
    ) async {
      _window(tester, size);
      final requests = <(RecentDevice, DeviceConnectionMode)>[];
      var added = 0;
      Widget page(DeviceCoverStyle cover) => _page(
        layout: DevicesLayout.list,
        cover: cover,
        onAdd: () => added++,
        onConnect: (device, mode) => requests.add((device, mode)),
      );
      await tester.pumpWidget(page(DeviceCoverStyle.soft));
      expect(_list, findsNothing);
      expect(find.byType(NdDeviceCollectionToolbar), findsOneWidget);
      expect(find.byType(NdViewModeToggle), findsOneWidget);
      expect(find.byType(NdDeviceCollection), findsOneWidget);
      expect(_banner, findsOneWidget);
      expect(
        _within(_banner, find.widgetWithText(NdBadge, '待就绪')),
        findsOneWidget,
      );
      expect(_cards, findsNWidgets(3));
      expect(find.byType(NdDeviceCover), findsNWidgets(3));
      expect(find.byType(NdQuickConnectCapsule), findsNWidgets(3));
      final rects = [for (var i = 0; i < 3; i++) tester.getRect(_cards.at(i))];
      expect(rects.map((r) => r.top).toSet(), hasLength(1));
      expect(rects.first.top, greaterThan(tester.getBottomLeft(_banner).dy));
      expect(rects.last.right, lessThan(size.width));
      expect(rects.last.left, greaterThan(rects[1].right));
      expect(rects[1].left, greaterThan(rects.first.right));
      expect(rects.first.width, closeTo(rects.last.width, .001));
      final linux = _within(_cards.last, find.byType(NdDeviceCover));
      Color gradient() {
        final cover = tester.widget<Container>(
          _within(linux, find.byType(Container)).first,
        );
        final box = cover.decoration! as BoxDecoration;
        return (box.gradient! as LinearGradient).colors.first;
      }

      expect(gradient(), const Color(0xFFEDF9F4));
      await tester.pumpWidget(page(DeviceCoverStyle.slate));
      await tester.pumpAndSettle();
      expect(gradient(), const Color(0xFF11423B));
      await _tap(tester, _button('添加设备'));
      expect(added, 1);
      await _tap(tester, _within(_cards.first, find.byTooltip('远程控制')));
      await _tap(tester, _within(_cards.first, find.byTooltip('文件传输')));
      expect(_drawer, findsNothing);
      await _tap(tester, find.byTooltip('列表视图'));
      expect(_rows, findsNWidgets(3));
      expect(_cards, findsNothing);
      for (final label in ['办公室工作站', '123 456 789', '设计组', '已信任', '在线']) {
        expect(_within(_rows.first, find.text(label)), findsOneWidget);
      }
      await _tap(tester, _within(_rows.first, _button('远控')));
      await _tap(tester, _within(_rows.first, _button('文件')));
      expect(requests, [
        for (var i = 0; i < 2; i++) ...[
          (_office, DeviceConnectionMode.control),
          (_office, DeviceConnectionMode.files),
        ],
      ]);
      expect(_drawer, findsNothing);
      await _tap(tester, find.byTooltip('卡片视图'));
      expect(_cards, findsNWidgets(3));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'the drawer exposes connection and saved-record actions at $size',
      (tester) async {
        _window(tester, size);
        final requests = <DeviceConnectionMode>[];
        final edits = <RecentAction>[];
        await tester.pumpWidget(
          _page(
            layout: DevicesLayout.list,
            onConnect: (device, mode) {
              expect(device, same(_office));
              requests.add(mode);
            },
            onAction: (device, action) {
              expect(device, same(_office));
              edits.add(action);
            },
          ),
        );
        await tester.tapAt(
          tester.getTopLeft(_cards.first) + const Offset(8, 46),
        );
        await tester.pumpAndSettle();
        expect(_drawer, findsOneWidget);
        expect(tester.widget<NdDeviceCard>(_cards.first).selected, isTrue);
        expect(tester.widget<NdDeviceCard>(_cards.at(1)).selected, isFalse);
        expect(tester.getSize(_drawer).width, 396);
        expect(tester.getTopRight(_drawer).dx, size.width);
        expect(_within(_drawer, find.text(_office.label)), findsOneWidget);
        expect(find.text('仅观看'), findsNothing);
        for (final label in _actions) {
          await _tap(tester, _within(_drawer, _button(label)));
        }
        await _tap(tester, find.text('仅观看'));
        for (final label in ['编辑别名', '修改分组', '查询在线状态', '忘记密码', '移除记录']) {
          await _tap(tester, _within(_drawer, _button(label)));
        }
        expect(requests, [
          DeviceConnectionMode.control,
          DeviceConnectionMode.files,
          DeviceConnectionMode.wall,
          DeviceConnectionMode.view,
        ]);
        expect(edits, [
          RecentAction.rename,
          RecentAction.group,
          RecentAction.presence,
          RecentAction.forget,
          RecentAction.remove,
        ]);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_drawer, findsNothing);
        expect(tester.widget<NdDeviceCard>(_cards.first).selected, isFalse);
        await _tap(tester, _within(_cards.at(1), find.byTooltip('设备详情与更多操作')));
        await _tap(tester, find.text('设备详情'));
        expect(_within(_drawer, find.text(_saved.label)), findsOneWidget);
        await tester.tapAt(const Offset(255, 160));
        await tester.pumpAndSettle();
        expect(_drawer, findsNothing);
        await _tap(tester, find.byTooltip('列表视图'));
        await _tap(tester, _within(_rows.first, find.byTooltip('设备详情与更多操作')));
        await _tap(tester, find.text('设备详情'));
        expect(_drawer, findsOneWidget);
        expect(tester.widget<NdDeviceListRow>(_rows.first).selected, isTrue);
        expect(tester.widget<NdDeviceListRow>(_rows.last).selected, isFalse);
        await _tap(tester, find.byTooltip('关闭设备详情'));
        expect(_drawer, findsNothing);
        expect(tester.widget<NdDeviceListRow>(_rows.first).selected, isFalse);
        await _tap(tester, _within(_rows.last, find.text(_nearby.label)));
        expect(_within(_drawer, find.text(_nearby.label)), findsOneWidget);
        expect(_within(_drawer, _button('移除记录')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'banner copies the ID or invitation and retains the incoming session controls',
    (tester) async {
      _window(tester, const Size(880, 580));
      final host =
          HostController(
              MenuDesktopFixture(),
              defaultDirectory: 'https://example.test',
            )
            ..directoryDevice = '471572429'
            ..directoryCode = 'Ab12Cd'
            ..directoryStatus = 'online'
            ..peer = '987654321';
      addTearDown(host.dispose);
      final clipboard = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      Widget page() => _page(layout: DevicesLayout.list, host: host);
      await tester.pumpWidget(page());
      for (final text in ['本设备', '471 572 429', '正在访问本机', '987 654 321']) {
        expect(_within(_banner, find.text(text)), findsOneWidget);
      }
      expect(find.text('Ab12Cd'), findsNothing);
      await _tap(tester, find.byTooltip('复制设备代码'));
      await _tap(tester, _button('复制邀请信息'));
      expect(clipboard, ['471572429', '471572429\nAb12Cd']);
      host.directoryStatus = 'offline';
      await tester.pumpWidget(page());
      expect(tester.widget<NdButton>(_button('复制邀请信息')).onPressed, isNull);
      host
        ..directoryStatus = 'revoked'
        ..endpoint = '192.168.1.9:53980'
        ..code = 'LAN123';
      await tester.pumpWidget(page());
      expect(_within(_banner, find.text('471 572 429')), findsNothing);
      expect(_within(_banner, find.textContaining('局域网地址')), findsOneWidget);
      await _tap(tester, find.byTooltip('复制局域网地址'));
      await _tap(tester, _button('复制邀请信息'));
      expect(clipboard.skip(2), [
        '192.168.1.9:53980',
        '192.168.1.9:53980\nLAN123',
      ]);
      host
        ..directoryStatus = 'offline'
        ..endpoint = null;
      await tester.pumpWidget(page());
      for (final filter in ['online', 'lan']) {
        await _tap(tester, find.byKey(ValueKey('devices-filter-$filter')));
        expect(_within(_banner, find.text('正在访问本机')), findsOneWidget);
        expect(
          _within(_banner, find.widgetWithText(NdBadge, '临时密码')),
          findsOneWidget,
        );
        expect(_within(_banner, _button('断开')), findsOneWidget);
      }
      expect(tester.widget<NdButton>(_button('断开')).onPressed, host.revoke);
      await _tap(tester, _button('断开'));
      host.peer = null;
      await tester.pumpWidget(page());
      expect(_button('断开'), findsNothing);
      expect(_banner, findsNothing);
      await _tap(tester, find.byKey(const ValueKey('devices-filter-all')));
      expect(_cards, findsNWidgets(3));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'search and filters persist across view changes without repeating a bare ID',
    (tester) async {
      _window(tester);
      final bare = RecentDevice.fromDirectory({
        'origin': 'https://example.test',
        'device': '723456789',
        'label': '723 456 789',
        'host_os': 'windows',
      });
      await tester.pumpWidget(
        _page(layout: DevicesLayout.list, devices: [_office, _saved, bare]),
      );
      Finder filter(String name) =>
          find.byKey(ValueKey('devices-filter-$name'));
      expect(tester.widget<NdFilterPill>(filter('all')).count, 4);
      expect(tester.widget<NdFilterPill>(filter('online')).count, 2);
      expect(tester.widget<NdFilterPill>(filter('lan')).count, 2);
      await _tap(tester, filter('lan'));
      expect(_banner, findsNothing);
      expect(_cards, findsNWidgets(2));
      final field = _within(
        find.byKey(const ValueKey('devices-search')),
        find.byType(TextField),
      );
      await tester.enterText(field, 'linux 192.168.1');
      await tester.pumpAndSettle();
      expect(_cards, findsOneWidget);
      await _tap(tester, find.byTooltip('列表视图'));
      expect(_rows, findsOneWidget);
      expect(find.text(_nearby.label), findsOneWidget);
      expect(tester.widget<NdFilterPill>(filter('lan')).selected, isTrue);
      await _tap(tester, filter('all'));
      await tester.enterText(field, '723456789');
      await tester.pumpAndSettle();
      expect(find.text('723 456 789'), findsOneWidget);
      expect(_rows, findsOneWidget);
      await _tap(tester, find.byTooltip('卡片视图'));
      expect(find.text('723 456 789'), findsOneWidget);
      await tester.enterText(field, '设计组');
      await tester.pumpAndSettle();
      expect(find.text(_office.label), findsOneWidget);
      await tester.enterText(field, 'no device');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的设备。'), findsOneWidget);
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.enterText(field, '');
      await tester.pumpAndSettle();
      expect(_cards, findsNWidgets(4));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the open drawer follows the selected identity and stays dismissed after removal or filtering',
    (tester) async {
      _window(tester);
      Widget page({
        List<RecentDevice>? devices,
        bool online = true,
        DevicesLayout layout = DevicesLayout.list,
      }) => _page(layout: layout, devices: devices, presence: (_) => online);
      await tester.pumpWidget(page());
      await _tap(tester, find.byKey(const ValueKey('devices-filter-online')));
      await _tap(tester, find.text(_office.label));
      final renamed = RecentDevice.fromDirectory({
        'device': _office.address,
        'origin': _office.origin,
        'label': '已重命名',
      });
      await tester.pumpWidget(page(devices: [_saved, renamed]));
      expect(_within(_drawer, find.text('已重命名')), findsOneWidget);
      await tester.pumpWidget(page(online: false));
      expect(_drawer, findsNothing);
      await tester.pumpWidget(page());
      expect(_drawer, findsNothing);
      await _tap(tester, find.text(_office.label));
      await tester.pumpWidget(page(devices: const [_saved]));
      expect(_drawer, findsNothing);
      await tester.pumpWidget(page());
      expect(_drawer, findsNothing);
      await _tap(tester, find.text(_office.label));
      await tester.pumpWidget(page(layout: DevicesLayout.split));
      expect(_drawer, findsNothing);
      expect(_list, findsOneWidget);
      expect(find.byType(NdViewModeToggle), findsNothing);
      await tester.pumpWidget(page());
      expect(_drawer, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'active remote, wall and file state flows into cards, rows and drawer',
    (tester) async {
      _window(tester);
      final native = MenuDesktopFixture();
      final session =
          WallSession(
              native,
              SessionWindowLaunch(
                viewer: 1,
                origin: _office.origin,
                address: _office.address,
                port: 0,
                settings: const DesktopSettings(),
                saved: true,
              ),
            )
            ..frames = native.preview.inspect(1)
            ..info = native.info
            ..inDeck = true
            ..inWall = false;
      addTearDown(session.dispose);
      final actions = <RecentAction>[];
      final requests = <(RecentDevice, DeviceConnectionMode)>[];
      await tester.pumpWidget(
        _page(
          layout: DevicesLayout.list,
          session: session,
          onExternalWall: (device) => device == _saved,
          fileConnected: (device) => device == _office,
          onConnect: (device, mode) => requests.add((device, mode)),
          onAction: (device, action) => actions.add(action),
        ),
      );
      expect(_within(_cards.first, find.text('会话中')), findsOneWidget);
      expect(_within(_cards.first, find.byTooltip('返回会话')), findsOneWidget);
      expect(_within(_cards.at(1), find.text('屏幕墙')), findsOneWidget);
      await _tap(tester, _within(_cards.first, find.byTooltip('设备详情与更多操作')));
      expect(find.text('设备详情'), findsOneWidget);
      expect(find.text('仅观看'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('列表视图'));
      expect(_within(_rows.first, find.text('会话中')), findsOneWidget);
      expect(_within(_rows.first, _button('返回会话')), findsOneWidget);
      expect(_within(_rows.first, find.text('文件已连')), findsOneWidget);
      expect(_within(_rows.at(1), find.text('屏幕墙')), findsOneWidget);
      await _tap(tester, find.text(_saved.label));
      expect(_within(_drawer, _button('查看屏幕墙')), findsOneWidget);
      await _tap(tester, _within(_drawer, _button('远程控制')));
      await _tap(tester, _within(_drawer, _button('更多')));
      await _tap(tester, find.text('仅观看'));
      expect(requests, [
        (_saved, DeviceConnectionMode.control),
        (_saved, DeviceConnectionMode.view),
      ]);
      await _tap(tester, _button('断开会话'));
      expect(actions, [RecentAction.disconnect]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'busy shortcuts never open details and large text adapts to a narrow drawer',
    (tester) async {
      _window(tester, const Size(880, 580));
      await tester.pumpWidget(
        _page(
          layout: DevicesLayout.list,
          connecting: true,
          scale: 1.5,
          brightness: Brightness.dark,
        ),
      );
      expect(tester.widget<NdButton>(_button('添加设备')).onPressed, isNull);
      await _tap(tester, _within(_cards.first, find.byTooltip('远程控制')));
      await _tap(tester, _within(_cards.first, find.byTooltip('文件传输')));
      expect(_drawer, findsNothing);
      await _tap(tester, find.byTooltip('列表视图'));
      await _tap(tester, _within(_rows.first, _button('远控')));
      await _tap(tester, _within(_rows.first, _button('文件')));
      expect(_drawer, findsNothing);
      await _tap(tester, find.text(_office.label));
      for (final label in _actions) {
        expect(
          tester.widget<NdButton>(_within(_drawer, _button(label))).onPressed,
          isNull,
        );
      }
      tester.view.physicalSize = const Size(600, 580);
      await tester.pumpAndSettle();
      expect(tester.getSize(_drawer).width, closeTo((600 - 224) * .92, .001));
      await _tap(tester, find.byTooltip('关闭设备详情'));
      expect(_drawer, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

void main() {
  testWidgets(
    'MAC editor validates unicast and wake route requires an explicit selection',
    (tester) async {
      _window(tester);
      await tester.pumpWidget(_page());
      final context = tester.element(find.byType(DevicesPage));
      final edited = editDeviceMac(context, null);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(EditableText).last,
        'FF:FF:FF:FF:FF:FF',
      );
      await _tap(tester, _button('保存'));
      expect(find.text('请填写有效的单播 MAC 地址'), findsOneWidget);
      await tester.enterText(
        find.byType(EditableText).last,
        '02-aa-bb-cc-dd-ee',
      );
      await _tap(tester, _button('保存'));
      expect(await edited, '02:AA:BB:CC:DD:EE');
      final route = showWakeDialog(
        context,
        const RecentDevice(
          endpoint: '192.168.1.1:53980',
          address: '192.168.1.1',
          port: 53980,
          label: '办公室',
          remembered: false,
          macAddress: '02:AA:BB:CC:DD:EE',
        ),
        const {42: '中继电脑'},
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.text('本机局域网直发'));
      await _tap(tester, find.text('通过 中继电脑 转发').last);
      await _tap(tester, _button('发送唤醒包'));
      expect(await route, 42);
    },
  );

  testWidgets('wake is shown for saved offline devices and hidden online', (
    tester,
  ) async {
    _window(tester);
    final device = RecentDevice.fromDirectory(const {
      'device': '123456789',
      'origin': 'https://example.test',
      'label': '办公室',
      'mac_address': '02:11:22:33:44:55',
    });
    RecentAction? action;
    await tester.pumpWidget(
      _page(devices: [device], onAction: (_, a) => action = a),
    );
    await _tap(tester, _inList('办公室'));
    await _tap(tester, _button('唤醒'));
    expect(action, RecentAction.wake);
    expect(find.text(device.macAddress!), findsOneWidget);
    await tester.pumpWidget(_page(devices: [device], presence: (_) => true));
    await tester.pumpAndSettle();
    expect(_button('唤醒'), findsNothing);
  });

  group('full-width devices', _workbenchTests);
  testWidgets('devices plus and command palette share the address-only entry', (
    tester,
  ) async {
    _window(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: const AppShell(validator: null),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
    await tester.pumpAndSettle();
    expect(tester.getSize(_list).width, 248);
    expect(find.byType(NdViewModeToggle), findsNothing);
    expect(find.byType(NdDeviceCollection), findsNothing);
    await tester.tap(find.byTooltip('添加设备'));
    await tester.pumpAndSettle();
    for (var entry = 0; entry < 2; entry++) {
      expect(find.byType(AddDeviceDialog), findsOneWidget);
      expect(find.text('局域网 IP'), findsOneWidget);
      expect(find.text('记住密码'), findsOneWidget);
      expect(find.text('分组名称（可选）'), findsOneWidget);
      expect(find.text('添加并连接'), findsOneWidget);
      expect(find.text('← 从近期连接选择'), findsNothing);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      if (entry == 0) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '连接新设备');
        await tester.pumpAndSettle();
        await tester.tap(find.text('连接新设备').last);
        await tester.pumpAndSettle();
      }
    }
  });
  testWidgets(
    'offline identities keep their OS, copyable code and manual alias',
    (tester) async {
      _window(tester);
      RecentDevice record(String label, {String? name}) =>
          RecentDevice.fromDirectory({
            'device': '471572429',
            'origin': 'https://example.test',
            'label': label,
            'host_name': name,
            'host_os': 'macos',
          });
      const code = '471 572 429';
      final icon = find.byWidgetPredicate(
        (w) => w is NdIcon && w.glyph == NdGlyph.laptop,
      );
      await tester.pumpWidget(
        _page(devices: [record('471572429', name: 'Studio Mac')]),
      );
      expect(_inList('Studio Mac'), findsOneWidget);
      expect(_inList(code), findsOneWidget);
      expect(find.descendant(of: _list, matching: icon), findsOneWidget);
      await tester.tap(_inList('Studio Mac'));
      await tester.pumpAndSettle();
      expect(find.text('离线'), findsOneWidget);
      expect(find.text('macOS'), findsOneWidget);
      expect(icon, findsNWidgets(2));
      expect(find.text('主机名称'), findsNothing);
      await tester.pumpWidget(
        _page(devices: [record('设计工作站', name: 'Studio Mac')]),
      );
      await tester.pumpAndSettle();
      expect(_inList('设计工作站'), findsOneWidget);
      expect(find.text('主机名称'), findsOneWidget);
      expect(find.text('Studio Mac'), findsOneWidget);
      await tester.pumpWidget(_page(devices: [record(code)]));
      await tester.pumpAndSettle();
      expect(_inList(code), findsOneWidget);
      expect(_inList('设备 ID'), findsOneWidget);
      expect(find.text(code), findsNWidgets(2)); // One in each pane.
      expect(find.byTooltip('复制设备地址'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      '${brightness.name} aligns four 40px actions at standard window sizes',
      (tester) async {
        _window(tester);
        final calls = <DeviceConnectionMode>[];
        await tester.pumpWidget(
          _page(
            brightness: brightness,
            onConnect: (device, mode) {
              expect(device, same(_office));
              calls.add(mode);
            },
          ),
        );
        await tester.tap(_inList(_office.label));
        for (final size in const [
          Size(1000, 650),
          Size(880, 580),
          Size(865, 580),
        ]) {
          tester.view.physicalSize = size;
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final list = tester.getRect(_list);
          expect(list.width, 248);
          final rects = [
            for (final label in _actions) tester.getRect(_button(label)),
          ];
          expect(rects.first.left, greaterThan(list.right));
          expect(rects.last.right, lessThan(size.width));
          for (final (i, rect) in rects.indexed) {
            expect(rect.height, 40);
            expect(rect.top, rects.first.top);
            expect(rect.center.dy, rects.first.center.dy);
            if (i > 0) {
              expect(rect.left - rects[i - 1].right, closeTo(NdSpace.sm, .001));
            }
          }
          expect(rects.first.width / rects[1].width, closeTo(1.4, .001));
          expect(rects[1].width, closeTo(rects[2].width, .001));
          expect(rects.last.width / rects[1].width, closeTo(.9, .001));
          expect(
            tester.getRect(_button('移除记录')).bottom,
            lessThanOrEqualTo(size.height),
          );
        }
        for (final label in _actions) {
          await _tap(tester, _button(label));
        }
        await _tap(tester, find.text('仅观看'));
        expect(calls, [
          DeviceConnectionMode.control,
          DeviceConnectionMode.files,
          DeviceConnectionMode.wall,
          DeviceConnectionMode.view,
        ]);
      },
    );

    testWidgets(
      '${brightness.name} keeps action labels intact at 150% text size',
      (tester) async {
        _window(tester);
        await tester.pumpWidget(_page(brightness: brightness, scale: 1.5));
        await tester.tap(_inList(_office.label));
        for (final size in const [
          Size(1000, 650),
          Size(880, 580),
          Size(672, 760),
        ]) {
          tester.view.physicalSize = size;
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final buttons = [
            for (final label in _actions) tester.getRect(_button(label)),
          ];
          if (size.width >= 880) {
            expect(buttons.first.top, buttons[1].top);
            expect(buttons[2].top, buttons.last.top);
            expect(buttons[2].top, greaterThan(buttons.first.bottom));
          } else {
            expect(buttons.map((rect) => rect.top).toSet(), hasLength(4));
          }
          for (final (i, label) in _actions.indexed) {
            final text = find.descendant(
              of: _button(label),
              matching: find.text(label),
            );
            expect(
              tester.renderObject<RenderParagraph>(text).didExceedMaxLines,
              isFalse,
            );
            expect(buttons[i].height, 40);
            expect(buttons[i].contains(tester.getTopLeft(text)), isTrue);
            expect(buttons[i].contains(tester.getBottomRight(text)), isTrue);
          }
        }
      },
    );
  }

  testWidgets(
    'filters combine with search, preserve discovery groups and put this host last',
    (tester) async {
      _window(tester);
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..endpoint = '192.168.1.3:53980';
      addTearDown(host.dispose);
      await tester.pumpWidget(_page(host: host));
      Finder filter(String name) =>
          find.byKey(ValueKey('devices-filter-$name'));
      Future<void> select(String name) async {
        await tester.tap(filter(name));
        await tester.pumpAndSettle();
      }

      final top = tester.getRect(filter('all')).top;
      expect(tester.getRect(filter('online')).top, top);
      expect(tester.getRect(filter('lan')).top, top);
      expect(
        tester.getRect(_inList('最近连接')).top,
        lessThan(tester.getRect(_inList('我的设备')).top),
      );
      expect(
        tester.getRect(_inList('本机')).top,
        greaterThan(tester.getRect(_inList(_nearby.label)).bottom),
      );
      expect(_inList('2/2'), findsOneWidget);
      expect(_inList(_saved.label), findsOneWidget);
      expect(_local, findsOneWidget);
      await select('online');
      expect(_inList(_saved.label), findsNothing);
      expect(_inList('最近连接'), findsNothing);
      expect(_inList(_nearby.label), findsOneWidget);
      expect(_inList(_office.label), findsOneWidget);
      expect(_local, findsOneWidget);
      host.endpoint = null;
      await tester.pumpWidget(_page(host: host));
      expect(_local, findsNothing);
      await select('lan');
      expect(_inList(_office.label), findsNothing);
      expect(_inList(_saved.label), findsOneWidget);
      expect(_inList(_nearby.label), findsOneWidget);
      expect(_local, findsNothing);
      final search = find.descendant(
        of: find.byKey(const ValueKey('devices-search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(search, 'linux 192.168.1');
      await tester.pumpAndSettle();
      expect(_inList(_nearby.label), findsOneWidget);
      expect(_inList(_saved.label), findsNothing);
      expect(find.text('Linux'), findsOneWidget);
      await tester.enterText(search, '本机');
      await tester.pumpAndSettle();
      expect(_local, findsOneWidget);
      expect(find.text('正在访问本机'), findsOneWidget);
      await tester.enterText(search, '');
      await select('all');
      expect(_inList(_office.label), findsOneWidget);
      expect(_inList(_saved.label), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hover shortcut connects without selecting and hides while busy',
    (tester) async {
      _window(tester);
      final calls = <(RecentDevice, DeviceConnectionMode)>[];
      var added = 0;
      Widget page(bool busy) => _page(
        connecting: busy,
        onConnect: (device, mode) => calls.add((device, mode)),
        onAdd: () => added++,
      );
      await tester.pumpWidget(page(false));
      await tester.tap(find.byTooltip('添加设备'));
      expect(added, 1);
      final shortcut = find.byTooltip('快速远控');
      expect(shortcut, findsNothing);
      final row = find.widgetWithText(NdTappable, _office.label);
      final before = tester.getRect(row);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: before.center);
      addTearDown(mouse.removePointer);
      await tester.pumpAndSettle();
      expect(shortcut, findsOneWidget);
      final point = tester.getCenter(shortcut);
      expect(before.contains(point), isTrue);
      await mouse.moveTo(point);
      await tester.pumpAndSettle();
      await mouse.down(point);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(calls, [(_office, DeviceConnectionMode.control)]);
      expect(find.text('正在访问本机'), findsOneWidget);
      expect(tester.getRect(row), before);
      await tester.pumpWidget(page(true));
      expect(shortcut, findsNothing);
      await tester.tap(_inList(_office.label));
      await tester.pumpAndSettle();
      for (final label in _actions) {
        expect(tester.widget<NdButton>(_button(label)).onPressed, isNull);
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'remote properties and management actions use the selected record',
    (tester) async {
      _window(tester);
      final messenger = tester.binding.defaultBinaryMessenger;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final calls = <RecentAction>[];
      await tester.pumpWidget(
        _page(
          onAction: (device, action) {
            expect(device, same(_office));
            calls.add(action);
          },
        ),
      );
      await tester.tap(_inList(_office.label));
      await tester.pumpAndSettle();
      expect(find.text('设计组'), findsOneWidget);
      expect(find.text('已记住'), findsOneWidget);
      expect(find.text('设备 ID 目录'), findsOneWidget);
      expect(find.text('已信任设备'), findsOneWidget);
      await tester.tap(find.byTooltip('复制设备地址'));
      await tester.pumpAndSettle();
      expect(copied, '123456789');
      for (final label in ['修改分组', '忘记密码', '编辑别名', '查询在线状态', '移除记录']) {
        await tester.tap(_button(label));
      }
      expect(calls, [
        RecentAction.group,
        RecentAction.forget,
        RecentAction.rename,
        RecentAction.presence,
        RecentAction.remove,
      ]);
      expect(
        tester.widget<NdButton>(_button('移除记录')).variant,
        NdButtonVariant.danger,
      );
      await tester.tap(_inList(_saved.label));
      await tester.pumpAndSettle();
      for (final label in ['未分组', '未保存', '普通设备', '局域网直连']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.text('查询在线状态'), findsNothing);
      expect(find.text('忘记密码'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a 447px pane navigates back to its filtered list', (
    tester,
  ) async {
    _window(tester, const Size(671, 650));
    await tester.pumpWidget(_page());
    expect(tester.getSize(_list).width, 447);
    await tester.tap(find.byKey(const ValueKey('devices-filter-lan')));
    await tester.pumpAndSettle();
    await tester.tap(_inList(_nearby.label));
    await tester.pumpAndSettle();
    expect(_list, findsNothing);
    expect(find.text('Linux'), findsOneWidget);
    await tester.tap(_button('返回设备列表'));
    await tester.pumpAndSettle();
    expect(_inList(_nearby.label), findsOneWidget);
    expect(_inList(_office.label), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
