import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/devices/devices_page.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/devices/lan_discovery.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_deck_screen.dart';
import 'package:twinsill_desktop/lan/session_screen.dart';
import 'package:twinsill_desktop/lan/session_terminal.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/session/session_control_bar.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/settings/settings_page.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme_controller.dart';
import 'package:twinsill_desktop/ui/workspace_sidebar.dart';
import 'package:twinsill_desktop/wall/focus_session_view.dart';
import 'package:twinsill_desktop/wall/screen_tile.dart';
import 'package:twinsill_desktop/wall/wall_controller.dart';
import 'package:twinsill_desktop/wall/wall_page.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  testWidgets('security settings persist the default disconnect lock', (
    tester,
  ) async {
    var category = SettingsCategory.appearance;
    var preferences = const WorkspacePreferences();
    final saved = <WorkspacePreferences>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, update) => SettingsPage(
              category: category,
              onCategory: (next) => update(() => category = next),
              preferences: preferences,
              host: null,
              saving: false,
              onSave: (value) async {
                saved.add(value);
                update(() => preferences = value);
              },
              onReceiverChanged: (_) async {},
              onResetPresets: () {},
              onSaveProxy: (_, _) async => true,
              onTemporaryPassword: () {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('settings-category-security')));
    await tester.pumpAndSettle();
    const label = '远控结束后自动锁定被控屏幕';
    expect(find.text(label), findsOneWidget);
    final toggle = find.byWidgetPredicate(
      (w) => w is NdSwitch && w.label == label,
    );
    expect(tester.widget<NdSwitch>(toggle).value, isFalse);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(saved.single.lockRemoteOnDisconnect, isTrue);
    expect(tester.widget<NdSwitch>(toggle).value, isTrue);
  });

  for (final brightness in Brightness.values) {
    final theme = buildNexDeskTheme(brightness);
    testWidgets(
      '${brightness.name} renders the business pages at both widths',
      (tester) async {
        final appearance = NdThemeController(
          const WorkspacePreferences().withThemeMode(
            brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
          ),
        );
        addTearDown(appearance.dispose);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        for (final size in const [Size(1280, 800), Size(620, 600)]) {
          await tester.binding.setSurfaceSize(size);
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              builder: (_, child) => NdToastOverlay(child: child!),
              home: AppShell(validator: null, appearance: appearance),
            ),
          );
          await tester.pumpAndSettle();

          for (final (destination, title) in const [
            (WorkspaceDestination.assist, '远程协助'),
            (WorkspaceDestination.devices, '正在访问本机'),
            (WorkspaceDestination.wall, '屏幕墙用于同时监看与群控多台设备'),
            (WorkspaceDestination.transfer, '确认发送'),
            (WorkspaceDestination.feedback, '脱敏会话事件'),
          ]) {
            final nav = find.byKey(
              ValueKey('workspace-nav-${destination.name}'),
            );
            await tester.ensureVisible(nav);
            await tester.tap(nav);
            await tester.pumpAndSettle();
            expect(find.text(title), findsWidgets);
            expect(tester.takeException(), isNull);
            if (destination == WorkspaceDestination.assist &&
                size.width > 1000) {
              final local = tester.getRect(
                find.byKey(const ValueKey('assist-local-card')),
              );
              final remote = tester.getRect(
                find.byKey(const ValueKey('assist-remote-card')),
              );
              expect(local.width, remote.width);
              expect(local.bottom, lessThan(remote.top));
            }
          }
        }
      },
    );

    testWidgets(
      '${brightness.name} shows one tab strip and a usable floating 1:1 menu',
      (tester) async {
        final native = MenuDesktopFixture(control: true);
        await tester.binding.setSurfaceSize(const Size(580, 520));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: SessionDeckScreen(
              native: native,
              initial: const SessionWindowLaunch(
                viewer: 7,
                address: '123456789',
                origin: 'https://example.test',
                port: 0,
                settings: DesktopSettings(),
                saved: false,
                identity: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
                preferences: WorkspacePreferences({
                  WorkspacePreferences.sessionWindowChromeKey: 'top_bar',
                }),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 110));
        await tester.pumpAndSettle();
        final bar = find.byType(SessionControlBar);
        final deckBar = find.byKey(const ValueKey('session-deck-bar'));
        expect(tester.getSize(deckBar).height, 38);
        expect(bar, findsNothing);
        expect(find.byTooltip('快速连接新设备').hitTestable(), findsOneWidget);
        final floating = find.byTooltip('独立窗口悬浮控制菜单');
        expect(floating.hitTestable(), findsOneWidget);
        expect(
          tester.getRect(floating).top,
          greaterThan(tester.getRect(deckBar).bottom),
        );
        final session = tester.state(
          find.byType(LanSessionScreen),
        ) as SessionDisplayController;
        expect(sessionTerminalArguments(session), [
          'shell',
          'https://example.test',
          '123456789',
          '--pin',
          'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        ]);
        await tester.tap(floating);
        await tester.pumpAndSettle();
        await tester.tap(find.text('显示'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('画面窗口适配'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('1:1 原始像素'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'wall tabs select, focus, return, and close without changing pages',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      final wall = WallController(native, onEnded: (_) {})..show(true);
      try {
        await tester.binding.setSurfaceSize(const Size(1100, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(Brightness.dark),
            home: Scaffold(
              body: WallPage(wall: wall, onConnect: () {}),
            ),
          ),
        );
        expect(find.text('已开 0'), findsOneWidget);
        for (final id in [1, 2]) {
          wall.add(
            SessionWindowLaunch(
              viewer: id,
              address: '192.168.1.$id',
              origin: null,
              port: 53980,
              settings: const DesktopSettings(),
              saved: false,
              displayName: '工作站 $id',
            ),
          );
        }
        await tester.pumpAndSettle();
        expect(find.text('已开 2'), findsOneWidget);
        expect(find.byType(NdGlassChip), findsNWidgets(10));
        expect(find.byType(BackdropFilter), findsNothing);
        final firstTile = find.byWidgetPredicate(
          (w) => w is ScreenTile && w.session.viewer == 1,
        );
        final expand = find.descendant(
          of: firstTile,
          matching: find.byTooltip('墙内放大查看'),
        );
        expect(
          tester.getRect(firstTile).right - tester.getRect(expand).right,
          closeTo(NdSpace.sm + 1, 1),
        );
        final tab = find.widgetWithText(NdButton, '工作站 1');
        await tester.tap(tab);
        await tester.pump(const Duration(milliseconds: 350));
        expect(wall.selected?.viewer, 1);
        expect(wall.focused, isNull);

        await tester.tap(tab);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tap(tab);
        await tester.pumpAndSettle();
        expect(wall.focused?.viewer, 1);
        expect(find.byType(FocusSessionView), findsOneWidget);

        await tester.tap(find.text('返回'));
        await tester.pumpAndSettle();
        expect(find.byType(FocusSessionView), findsNothing);
        await tester.binding.setSurfaceSize(const Size(480, 700));
        await tester.pumpAndSettle();
        final overflow = find.byKey(const ValueKey('wall-tab-overflow'));
        expect(overflow, findsOneWidget);
        await tester.tap(overflow);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('专注 工作站 2'));
        await tester.pumpAndSettle();
        expect(wall.focused?.viewer, 2);
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();
        await tester.tap(overflow);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('断开 工作站 1'));
        await tester.pumpAndSettle();
        expect(find.text('已开 1'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'device rows stay fixed on selection and map actions to the right target',
    (tester) async {
      final trusted = RecentDevice.fromDirectory(const {
        'device': '123456789',
        'origin': 'https://example.test',
        'label': '已配对工作站',
        'identity': 'test-fingerprint',
      });
      const savedOnly = RecentDevice(
        endpoint: '192.168.2.25:53980',
        address: '192.168.2.25',
        port: 53980,
        label: '保存密码的设备',
        remembered: true,
      );
      const discovered = DiscoveredLanDevice(
        '192.168.2.26',
        53980,
        'NexDesk-1432ABEF',
        'windows',
        '0.1.16',
      );
      (RecentDevice, DeviceConnectionMode)? opened;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(Brightness.dark),
          home: Scaffold(
            body: DevicesPage(
              host: null,
              devices: [trusted, savedOnly],
              discovered: const [discovered],
              presence: (device) => device == savedOnly ? '上次查询在线' : null,
              onAdd: () {},
              onConnect: (device, mode) => opened = (device, mode),
              onAction: (_, _) {},
            ),
          ),
        ),
      );
      final list = find.byKey(const PageStorageKey('device-list'));
      expect(tester.getSize(list).width, 300);
      expect(find.text('正在访问本机'), findsOneWidget);
      expect(find.text('刷新'), findsNothing);
      expect(find.text('暂未发现设备'), findsNothing);

      final trustedRow = find.descendant(
        of: list,
        matching: find.widgetWithText(NdTappable, trusted.label),
      );
      final nearbyRow = find.descendant(
        of: list,
        matching: find.widgetWithText(NdTappable, discovered.label),
      );
      final trustedRect = tester.getRect(trustedRow);
      final nearbyRect = tester.getRect(nearbyRow);
      expect(trustedRect.height, 48);
      expect(nearbyRect.height, 48);
      expect(
        find.descendant(of: trustedRow, matching: find.text('123 456 789')),
        findsOneWidget,
      );
      Color? rowFill(Finder row) =>
          (tester
                      .widget<DecoratedBox>(
                        find
                            .descendant(
                              of: row,
                              matching: find.byType(DecoratedBox),
                            )
                            .first,
                      )
                      .decoration
                  as BoxDecoration)
              .color;

      const p = NexDeskPalette.obsidian;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: trustedRect.center);
      await tester.pump();
      expect(rowFill(trustedRow), p.bgHover);
      await mouse.down(trustedRect.center);
      await mouse.up();
      await tester.pump();
      expect(rowFill(trustedRow), p.bgActive);
      expect(tester.getRect(trustedRow), trustedRect);
      expect(tester.getRect(nearbyRow), nearbyRect);
      expect(
        find.descendant(
          of: trustedRow,
          matching: find.byType(AnimatedContainer),
        ),
        findsNothing,
      );
      expect(find.text('123 456 789'), findsWidgets);
      expect(find.text('已信任'), findsOneWidget);
      expect(
        tester
            .widget<NdButton>(find.widgetWithText(NdButton, '文件传输'))
            .onPressed,
        isNull,
      );
      expect(find.text('远程终端'), findsNothing);
      await tester.tap(find.widgetWithText(NdButton, '仅观看'));
      expect(opened, (trusted, DeviceConnectionMode.view));

      await mouse.moveTo(nearbyRect.center);
      await mouse.down(nearbyRect.center);
      await mouse.up();
      await tester.pump();
      expect(rowFill(nearbyRow), p.bgActive);
      expect(tester.getRect(trustedRow), trustedRect);
      expect(tester.getRect(nearbyRow), nearbyRect);
      await mouse.removePointer();
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙'));
      expect(opened?.$1.address, discovered.address);
      expect(opened?.$2, DeviceConnectionMode.wall);
      expect(tester.getSize(list).width, 300);

      await tester.enterText(find.byType(TextField), '192.168.2.25');
      await tester.pumpAndSettle();
      expect(find.text(savedOnly.label), findsWidgets);
      expect(find.text(trusted.label), findsNothing);
      expect(find.text('已信任'), findsNothing);
      await tester.tap(find.widgetWithText(NdButton, '远程控制'));
      expect(opened, (savedOnly, DeviceConnectionMode.control));
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      '${brightness.name} scales rows and keeps the control icon legible',
      (tester) async {
        const device = RecentDevice(
          endpoint: '192.168.2.25:53980',
          address: '192.168.2.25',
          port: 53980,
          label: '办公室工作站',
          remembered: true,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(brightness),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(1.5)),
              child: child!,
            ),
            home: Scaffold(
              body: DevicesPage(
                host: null,
                devices: const [device],
                presence: (_) => '上次查询在线',
                onAdd: () {},
                onConnect: (_, _) {},
                onAction: (_, _) {},
              ),
            ),
          ),
        );
        final row = find.widgetWithText(NdTappable, device.label);
        expect(tester.getSize(row).height, greaterThan(48));
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final button = find.widgetWithText(NdButton, '远程控制');
        final p = tester.element(button).nd;
        final icon = find.descendant(
          of: button,
          matching: find.byWidgetPredicate(
            (widget) => widget is NdIcon && widget.glyph == NdGlyph.mouse,
          ),
        );
        final fill = p.accentFg.withValues(alpha: .16);
        expect(tester.widget<NdIcon>(icon).color, p.accentFg);
        expect(
          find.ancestor(
            of: icon,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is DecoratedBox &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration as BoxDecoration).color == fill,
            ),
          ),
          findsOneWidget,
        );
        final bg = Color.alphaBlend(fill, p.accent);
        expect(
          (p.accentFg.computeLuminance() + .05) / (bg.computeLuminance() + .05),
          greaterThanOrEqualTo(3),
        );
      },
    );
  }

  testWidgets(
    'local details replace self history and copy the raw invitation',
    (tester) async {
      final host =
          HostController(
              MenuDesktopFixture(),
              defaultDirectory: 'https://example.test',
            )
            ..directoryDevice = '123456789'
            ..directoryIdentity = 'local-directory-identity'
            ..directoryCode = 'Test12'
            ..directoryStatus = 'online'
            ..endpoint = '192.168.2.24:53980';
      addTearDown(host.dispose);
      final localId = RecentDevice.fromDirectory(const {
        'device': '123456789',
        'origin': 'https://example.test',
        'label': '旧本机 ID 记录',
        'identity': 'local-directory-identity',
      });
      final otherId = RecentDevice.fromDirectory(const {
        'device': '123456789',
        'origin': 'https://another.test',
        'label': '其他目录的设备',
      });
      const localLan = RecentDevice(
        endpoint: '192.168.2.24:53980',
        address: '192.168.2.24',
        port: 53980,
        label: '旧本机局域网记录',
        remembered: false,
      );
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

      Widget page() => MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(
          body: DevicesPage(
            host: host,
            devices: [localId, localLan, otherId],
            presence: (_) => null,
            onAdd: () {},
            onConnect: (_, _) {},
            onAction: (_, _) {},
          ),
        ),
      );
      await tester.pumpWidget(page());
      expect(find.text(localId.label), findsNothing);
      expect(find.text(localLan.label), findsNothing);
      expect(find.text(otherId.label), findsOneWidget);
      expect(find.byKey(const ValueKey('device-local')), findsOneWidget);
      expect(find.text('123 456 789'), findsWidgets);
      expect(find.text('临时密码'), findsOneWidget);
      expect(find.text('Test12'), findsNothing);
      final visitCard = find.ancestor(
        of: find.text('正在访问本机'),
        matching: find.byType(NdSectionCard),
      );
      expect(visitCard, findsNothing);
      expect(find.text('当前没有连入的会话。'), findsOneWidget);
      await tester.tap(find.widgetWithText(NdButton, '复制邀请信息'));
      await tester.pumpAndSettle();
      expect(copied, '123456789\nTest12');

      host.peer = '987654321';
      await tester.pumpWidget(page());
      expect(visitCard, findsOneWidget);
      expect(find.text('987 654 321'), findsOneWidget);
      expect(find.widgetWithText(NdButton, '断开'), findsOneWidget);
      expect(find.text('当前没有连入的会话。'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
