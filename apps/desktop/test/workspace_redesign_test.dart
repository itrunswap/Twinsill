import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/assist_page.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/session_permissions.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/connection/transport_engine.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/devices/devices_page.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart'
    show CollaborationCapability;
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/settings/feedback_page.dart';
import 'package:twinsill_desktop/settings/settings_page.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/transfer/file_paths.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';

import '../test_support/session_menu_fixture.dart';

class _StatusDesktop extends MenuDesktopFixture {
  String serviceStatus = 'not_installed';
  int queries = 0;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] != 'service_status') return super.local(request);
    queries++;
    if (serviceStatus == 'error') throw StateError('unknown operation');
    return serviceStatus;
  }
}

class _LanValidator extends Fake implements TargetValidator {
  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkLan(String address, String port) {
    if (InternetAddress.tryParse(address) == null) return TargetIssue.address;
    final number = int.tryParse(port);
    return number != null && number >= 1 && number <= 65535
        ? null
        : TargetIssue.port;
  }
}

void main() {
  testWidgets(
    'service status is read-only, refreshable and never promises secure desktop control',
    (tester) async {
      final native = _StatusDesktop();
      final host = HostController(
        native,
        defaultDirectory: 'https://example.test',
      )..loading = false;
      addTearDown(host.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: Scaffold(
            body: SettingsPage(
              category: SettingsCategory.general,
              onCategory: (_) {},
              preferences: const WorkspacePreferences(),
              host: host,
              saving: false,
              onSave: (_) async {},
              onReceiverChanged: (_) async {},
              onResetPresets: () {},
              onSaveProxy: (_, _) async => false,
              onTemporaryPassword: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (defaultTargetPlatform != TargetPlatform.windows) {
        expect(native.queries, 0);
        expect(find.text('系统服务'), findsNothing);
        return;
      }
      final refresh = find.byTooltip('刷新系统服务状态');
      await tester.ensureVisible(refresh);
      await tester.pumpAndSettle();
      expect(find.text('未安装'), findsOneWidget);
      for (final (state, expected) in [
        ('running', '运行中'),
        ('stopped', '已停止'),
        ('access_denied', '无查询权限'),
        ('error', '无法查询'),
      ]) {
        native.serviceStatus = state;
        await tester.tap(refresh);
        await tester.pumpAndSettle();
        expect(find.text(expected), findsOneWidget);
        if (state == 'running') {
          expect(find.textContaining('不支持登录页和 UAC'), findsOneWidget);
        }
      }
      expect(native.queries, 5);
      expect(find.text('安装系统服务'), findsNothing);
    },
    variant: TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'window, Mac keyboard and privacy settings save real preferences',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1160, 880));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var category = SettingsCategory.appearance;
      var preferences = const WorkspacePreferences();
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => SettingsPage(
                category: category,
                onCategory: (value) => update(() => category = value),
                preferences: preferences,
                host: null,
                saving: false,
                onSave: (value) async => update(() {
                  preferences = WorkspacePreferences.fromJson(value.toJson());
                }),
                onReceiverChanged: (_) async {},
                onResetPresets: () {},
                onSaveProxy: (_, _) async => false,
                onTemporaryPassword: () {},
              ),
            ),
          ),
        ),
      );

      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      Finder toggle(String label) =>
          find.byWidgetPredicate((w) => w is NdSwitch && w.label == label);
      Finder categoryItem(String name) =>
          find.byKey(ValueKey('settings-category-$name'));
      expect(find.text('外观与显示'), findsWidgets);
      expect(find.text('连接设置'), findsOneWidget);
      final multiTab = toggle('使用多标签模式打开新连接');
      final showCode = toggle('标签页显示设备代码');
      expect(tester.widget<NdSwitch>(multiTab).value, isTrue);
      expect(tester.widget<NdSwitch>(showCode).value, isFalse);
      await tap(multiTab);
      await tap(showCode);
      final launchPrefs = WorkspacePreferences.fromJson(
        preferences.forSession(),
      );
      expect(launchPrefs.multiTabWindow, isFalse);
      expect(launchPrefs.tabShowDeviceCode, isTrue);

      await tap(categoryItem('input'));
      expect(find.text('远控 macOS 按键映射'), findsOneWidget);
      expect(find.text('待接入'), findsNothing);
      expect(find.text('远控中文输入法'), findsOneWidget);
      final ime = find.byWidgetPredicate(
        (w) => w is NdSelect<String> && w.options.containsKey('local'),
      );
      expect(tester.widget<NdSelect<String>>(ime).value, 'remote');
      expect(preferences.remoteImeMode, RemoteImeMode.remote);
      await tap(ime);
      await tap(find.byKey(const ValueKey('local')));
      expect(
        WorkspacePreferences.fromJson(preferences.forSession()).remoteImeMode,
        RemoteImeMode.local,
      );
      final unicode = toggle('本地输入法直传（Unicode）');
      await tap(unicode);
      expect(tester.widget<NdSelect<String>>(ime).onChanged, isNull);
      expect(tester.widget<NdSelect<String>>(ime).value, 'remote');
      expect(find.textContaining('需先开启下方 Unicode'), findsOneWidget);
      expect(preferences.remoteImeMode, RemoteImeMode.local);
      await tap(unicode);
      expect(tester.widget<NdSelect<String>>(ime).value, 'local');
      final selections = find.byWidgetPredicate(
        (w) => w is NdSelect<String> && w.options.containsKey('command'),
      );
      expect(tester.widget<NdSwitch>(toggle('启用跨平台修饰键映射')).value, isTrue);
      await tap(toggle('启用跨平台修饰键映射'));
      expect(preferences.mapModifiers, isFalse);
      expect(selections, findsNothing);
      await tap(toggle('启用跨平台修饰键映射'));
      expect(preferences.mapModifiers, isTrue);
      expect(
        tester
            .widgetList<NdSelect<String>>(selections)
            .map((select) => select.value),
        ['command', 'control', 'option'],
      );
      await tap(selections.first);
      await tap(find.byKey(const ValueKey('option')));
      expect(preferences.macModifierKeys.ctrl.name, 'option');

      await tap(find.text('添加忽略快捷键'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.pump();
      expect(find.text('该组合键已用于其他操作。'), findsOneWidget);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(preferences.ignoresShortcut(LogicalKeyboardKey.keyV, 1), isTrue);
      expect(find.text('Ctrl + V'), findsOneWidget);
      await tap(find.text('移除'));
      expect(preferences.ignoredShortcuts, isEmpty);

      await tap(categoryItem('security'));
      expect(find.text('隐私与防护'), findsOneWidget);
      final awake = toggle('本机被控时保持屏幕常亮');
      final lock = toggle('远控结束后自动锁定屏幕');
      expect(tester.widget<NdSwitch>(awake).value, isTrue);
      expect(tester.widget<NdSwitch>(lock).value, isFalse);
      await tap(awake);
      await tap(lock);
      expect(preferences.keepScreenAwakeWhenControlled, isFalse);
      expect(preferences.lockRemoteOnDisconnect, isTrue);
      final remember = toggle('保存历史连接密码');
      expect(remember, findsNothing);
      await tap(categoryItem('display'));
      final global = find.byWidgetPredicate(
        (widget) => widget is NdSectionCard && widget.title == '全局连接设置',
      );
      expect(find.descendant(of: global, matching: remember), findsOneWidget);
      expect(tester.widget<NdSwitch>(remember).value, isTrue);
      await tap(remember);
      expect(preferences.savePasswords, isFalse);
      expect(preferences.toJson()['save_passwords'], isFalse);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'opening settings selects general and sleep policy follows OS acknowledgements',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1160, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final native = _PowerSettingsDesktop();
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          builder: (_, child) => NdToastOverlay(child: child!),
          home: AppShell(validator: null, desktop: native),
        ),
      );
      await tester.pumpAndSettle();
      expect(native.powerCalls, [true]);

      await tester.tap(find.byKey(const ValueKey('workspace-nav-settings')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<NdButton>(
              find.byKey(const ValueKey('settings-category-general')),
            )
            .active,
        isTrue,
      );
      final power = find.byKey(const ValueKey('settings-prevent-sleep'));
      expect(tester.widget<NdSwitch>(power).value, isTrue);
      await tester.tap(power);
      await tester.pumpAndSettle();
      expect(native.powerCalls, [true, false]);
      expect(native.saved.preventSleep, isFalse);
      expect(tester.widget<NdSwitch>(power).value, isFalse);

      native.rejectPower = true;
      await tester.tap(power);
      await tester.pumpAndSettle();
      expect(native.powerCalls, [true, false, true]);
      expect(native.saves, 1);
      expect(tester.widget<NdSwitch>(power).value, isFalse);

      native.rejectPower = false;
      native.rejectSave = true;
      await tester.tap(power);
      await tester.pumpAndSettle();
      expect(native.powerCalls, [true, false, true, true, false]);
      expect(native.saved.preventSleep, isFalse);
      expect(tester.widget<NdSwitch>(power).value, isFalse);

      native.rejectSave = false;
      await tester.tap(power);
      await tester.pumpAndSettle();
      expect(native.powerCalls.last, isTrue);
      expect(native.saved.preventSleep, isTrue);
      expect(
        WorkspacePreferences.fromJson(native.saved.forSession()).preventSleep,
        isTrue,
      );
      expect(tester.widget<NdSwitch>(power).value, isTrue);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'general settings open, change and remember the local download directory',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final host = HostController(
        MenuDesktopFixture(),
        defaultDirectory: 'https://example.test',
      )..loading = false;
      addTearDown(host.dispose);
      final messenger = tester.binding.defaultBinaryMessenger;
      const background = MethodChannel('dev.nexdesk/background');
      const folders = MethodChannel('dev.nexdesk/m1_texture');
      final fallback = Platform.isWindows
          ? r'C:\Fixture\Downloads'
          : '/home/fixture/Downloads';
      final inbox = formatLocalFilePath(fallback, ['Twinsill']);
      final custom = Platform.isWindows
          ? r'D:\Fixture\Received'
          : '/home/fixture/Received';
      var startup = false;
      var tray = true;
      final runtimeCalls = <(String, Object?)>[];
      messenger.setMockMethodCallHandler(background, (call) async {
        switch (call.method) {
          case 'setStartup':
            startup = call.arguments == true;
          case 'setTray':
            tray = call.arguments == true;
          case 'status':
            return {
              'startupSupported': true,
              'startupEnabled': startup,
              'traySupported': true,
              'trayEnabled': tray,
            };
        }
        runtimeCalls.add((call.method, call.arguments));
        return null;
      });
      messenger.setMockMethodCallHandler(folders, (call) async {
        return switch (call.method) {
          'defaultDownloadDirectory' => fallback,
          'selectDirectory' => custom,
          _ => null,
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(background, null);
        messenger.setMockMethodCallHandler(folders, null);
      });

      var category = SettingsCategory.general;
      var preferences = const WorkspacePreferences();
      final opened = <String>[];
      final savedPaths = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          builder: (_, child) => NdToastOverlay(child: child!),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, update) => SettingsPage(
                category: category,
                onCategory: (value) => update(() => category = value),
                preferences: preferences,
                host: host,
                saving: false,
                onSave: (value) async => update(() {
                  preferences = WorkspacePreferences.fromJson(value.toJson());
                }),
                onReceiverChanged: (value) async => update(() {
                  savedPaths.add(value.downloadRoot);
                  host.settings = value;
                }),
                onResetPresets: () {},
                onSaveProxy: (_, _) async => false,
                onTemporaryPassword: () {},
                openDirectory: (path) async {
                  opened.add(path);
                  return true;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('系统运行'), findsOneWidget);
      expect(find.text('文件接收位置'), findsOneWidget);
      expect(find.text(inbox), findsOneWidget);
      final restore = find.widgetWithText(NdButton, '恢复默认');
      expect(tester.widget<NdButton>(restore).onPressed, isNull);
      Finder toggle(String label) =>
          find.byWidgetPredicate((w) => w is NdSwitch && w.label == label);
      await tester.tap(toggle('开机自动启动'));
      await tester.pumpAndSettle();
      await tester.tap(toggle('系统托盘常驻'));
      await tester.pumpAndSettle();
      expect(runtimeCalls, [('setStartup', true), ('setTray', false)]);

      final open = find.widgetWithText(NdButton, '打开');
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(opened, [inbox]);
      expect(find.text('已打开默认接收文件夹。'), findsOneWidget);

      final change = find.widgetWithText(NdButton, '更改目录');
      await tester.ensureVisible(change);
      await tester.tap(change);
      await tester.pumpAndSettle();
      expect(savedPaths, [custom]);
      expect(find.text(custom), findsOneWidget);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(opened, [inbox, custom]);
      await tester.ensureVisible(restore);
      await tester.tap(restore);
      await tester.pumpAndSettle();
      expect(savedPaths, [custom, '']);
      expect(find.text(inbox), findsOneWidget);
      expect(tester.widget<NdButton>(restore).onPressed, isNull);

      final autoOpen = find.byKey(
        const ValueKey('settings-auto-open-download-dir'),
      );
      expect(tester.widget<NdCheckbox>(autoOpen).value, isFalse);
      await tester.ensureVisible(autoOpen);
      await tester.tap(autoOpen);
      await tester.pumpAndSettle();
      expect(preferences.autoOpenDownloadDir, isTrue);
      expect(
        WorkspacePreferences.fromJson(preferences.forSession())
            .autoOpenDownloadDir,
        isTrue,
      );
      expect(tester.widget<NdCheckbox>(autoOpen).value, isTrue);

      await tester.tap(
        find.byKey(const ValueKey('settings-category-appearance')),
      );
      await tester.pumpAndSettle();
      expect(find.text('独立远控窗默认工具栏'), findsNothing);
      expect(find.text('明暗模式'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'typing an endpoint keeps the caret until the address is committed',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1120, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      AssistTarget? connected;
      DeviceConnectionMode? connectionMode;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AssistPage(
              validator: _LanValidator(),
              host: null,
              connecting: false,
              active: true,
              onConnect: (target, mode) async {
                connected = target;
                connectionMode = mode;
              },
              onReceiverChanged: (_) async {},
              onSettings: () {},
            ),
          ),
        ),
      );
      await tester.tap(find.text('局域网直连'));
      await tester.pumpAndSettle();
      final address = find.byKey(const ValueKey('assist-ip'));
      final port = find.byKey(const ValueKey('assist-port'));
      TextEditingController controller(Finder field) =>
          tester.widget<TextField>(field).controller!;
      await tester.enterText(address, '192.168.1.10');
      for (final character in ':54321'.split('')) {
        final text = controller(address).text + character;
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          ),
        );
        await tester.pump();
        expect(controller(address).text, text);
        expect(controller(address).selection.extentOffset, text.length);
        expect(controller(port).text, '53980');
      }
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pump();
      expect(controller(address).text, '192.168.1.10');
      expect(controller(port).text, '54321');
      final password = find.byKey(const ValueKey('assist-password'));
      await tester.enterText(password, 'Ab12Cd');
      await tester.enterText(address, '[fd00::12]:65536');
      await tester.tap(password);
      await tester.pump();
      final connect = find.byKey(const ValueKey('assist-connect'));
      expect(tester.widget<NdButton>(connect).onPressed, isNull);
      await tester.enterText(address, '[fd00::12]：54322');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('assist-remember')));
      await tester.tap(connect);
      await tester.pump();
      expect(connected?.address, 'fd00::12');
      expect(connected?.port, '54322');
      expect(connected?.remember, isFalse);
      expect(connectionMode, DeviceConnectionMode.control);
    },
  );

  testWidgets(
    'network settings retain, replace and clear proxy credentials with save feedback',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final passwords = <String?>[];
      var succeeds = true;
      var prefs = const WorkspacePreferences({
        'proxy': {
          'enabled': true,
          'host': 'proxy.example.test',
          'port': 1080,
          'username': 'fixture',
        },
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => _settingsPage(
                SettingsCategory.network,
                prefs,
                onSaveProxy: (config, password) async {
                  expect(config.containsKey('password'), isFalse);
                  passwords.add(password);
                  if (succeeds) {
                    update(() => prefs = prefs.withValue('proxy', config));
                  }
                  return succeeds;
                },
              ),
            ),
          ),
        ),
      );
      final save = find.widgetWithText(NdButton, '保存代理配置');
      final password = find.byWidgetPredicate(
        (w) => w is TextField && w.obscureText,
      );
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(passwords, [null]);
      expect(find.text('代理配置已保存。'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.enterText(password, 'fixture-proxy-secret');
      succeeds = false;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('无法保存代理设置或访问系统凭据库。'), findsOneWidget);
      expect(
        tester.widget<TextField>(password).controller!.text,
        'fixture-proxy-secret',
      );
      succeeds = true;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(password).controller!.text, isEmpty);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      final proxyToggle = find.byWidgetPredicate(
        (w) => w is NdSwitch && w.label == '开启网络代理',
      );
      await tester.ensureVisible(proxyToggle);
      await tester.tap(proxyToggle);
      await tester.pump();
      await tester.ensureVisible(find.text('清除该账号保存的代理密码'));
      await tester.tap(find.text('清除该账号保存的代理密码'));
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(passwords, [
        null,
        'fixture-proxy-secret',
        'fixture-proxy-secret',
        '',
      ]);
      expect(find.text('代理配置已保存，已清除该账号的代理密码。'), findsOneWidget);
      expect(prefs.get<Map>('proxy')?['enabled'], isFalse);
    },
  );

  testWidgets(
    'Mac security settings leave permission setup to the home guide',
    (tester) async {
      final probes = <MacPermission?>[];
      final host = HostController.withReceiver(
        MenuDesktopFixture(),
        platform: 'macos',
        startReceiver: () async => throw StateError('not expected'),
        permissions: (grant) async {
          probes.add(grant);
          return (recording: false, accessibility: true);
        },
      )..loading = false;
      addTearDown(host.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: _settingsPage(
              SettingsCategory.security,
              const WorkspacePreferences(),
              host: host,
            ),
          ),
        ),
      );
      expect(find.text('Mac 系统权限'), findsNothing);
      expect(find.text('申请系统录屏与辅助功能权限'), findsNothing);
      expect(probes, isEmpty);
      expect(find.text('检查系统权限'), findsNothing);
      expect(find.text('设置录屏'), findsNothing);
      expect(find.text('设置辅助功能'), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'receiver permission switches change only their intended settings',
    (tester) async {
      final clipboard = CollaborationCapability.clipboard.bit;
      final audio = CollaborationCapability.audio.bit;
      final text = CollaborationCapability.text.bit;
      final initial =
          SessionPermissions.incomingDefault.capabilities &
          ~CollaborationCapability.fileWrite.bit;
      const outgoing = SessionPermissions.viewing;
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false
        ..settings = DesktopSettings(
          permissions: DesktopPermissions(
            outgoing: outgoing,
            deviceAuthorization: false,
            allowFileChanges: false,
            incoming: SessionPermissions(control: true, capabilities: initial),
          ),
        );
      addTearDown(host.dispose);
      final changes = <DesktopSettings>[];
      await tester.binding.setSurfaceSize(const Size(1100, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => _settingsPage(
                SettingsCategory.security,
                const WorkspacePreferences(),
                host: host,
                onReceiverChanged: (settings) async {
                  changes.add(settings);
                  update(
                    () => host.settings = DesktopSettings.fromJson(
                      settings.toJson(),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );

      Finder switchFor(String label) => find.byWidgetPredicate(
        (widget) => widget is NdSwitch && widget.label == label,
      );
      Future<void> toggle(String label) async {
        final finder = switchFor(label);
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      expect(
        tester
            .widgetList<NdSectionCard>(find.byType(NdSectionCard))
            .map((w) => w.title),
        ['接入验证', '来访权限', '隐私与防护'],
      );
      final row = find.byWidgetPredicate(
        (widget) => widget is NdSectionCard && widget.title == '来访权限',
      );
      expect(
        tester
            .widgetList<NdSwitch>(
              find.descendant(of: row, matching: find.byType(NdSwitch)),
            )
            .map((w) => w.label),
        ['允许远程键鼠控制', '允许文件传输', '允许同步剪贴板', '允许共享系统声音', '允许远程终端（PTY）'],
      );
      expect(find.text('初始共享显示器'), findsNothing);
      expect(find.text('使用推荐设置'), findsNothing);
      expect(switchFor('连接时提供本机设备身份'), findsNothing);
      expect(switchFor('允许接收文件'), findsNothing);
      expect(switchFor('密码验证后直接传文件'), findsNothing);
      expect(tester.widget<NdSwitch>(switchFor('允许文件传输')).value, isTrue);
      await toggle('允许远程键鼠控制');
      expect(changes.single.permissions.incoming.control, isFalse);
      expect(changes.last.permissions.incoming.capabilities, initial & ~text);
      await toggle('允许远程键鼠控制');
      expect(changes.last.permissions.incoming.control, isTrue);
      expect(changes.last.permissions.incoming.capabilities, initial & ~text);

      await toggle('允许同步剪贴板');
      expect(
        changes.last.permissions.incoming.capabilities,
        initial & ~(text | clipboard),
      );
      await toggle('允许同步剪贴板');
      expect(changes.last.permissions.incoming.capabilities, initial & ~text);

      await toggle('允许共享系统声音');
      expect(
        changes.last.permissions.incoming.capabilities,
        initial & ~(text | audio),
      );
      await toggle('允许共享系统声音');
      expect(changes.last.permissions.incoming.capabilities, initial & ~text);

      await toggle('允许远程终端（PTY）');
      expect(changes.last.allowShell, isTrue);
      await toggle('允许远程终端（PTY）');
      expect(changes.last.allowShell, isFalse);
      expect(changes, hasLength(8));
      final mask = HostRequest.transferMask;
      final scope = find.byKey(const ValueKey('receiver-file-access-scope'));
      await toggle('允许文件传输');
      expect(
        host.settings.permissions.incoming.capabilities,
        initial & ~(text | mask),
      );
      expect(host.settings.permissions.allowFileChanges, isFalse);
      expect(scope, findsNothing);
      await toggle('允许文件传输');
      expect(
        host.settings.permissions.incoming.capabilities,
        (initial & ~text) | mask,
      );
      expect(host.settings.permissions.allowFileChanges, isTrue);
      expect(host.settings.fileAccessScope, FileAccessScope.fullSystem);
      expect(scope, findsOneWidget);
      expect(switchFor('允许覆盖、重命名和删除'), findsNothing);
      await toggle('允许文件传输');
      expect(host.settings.permissions.incoming.capabilities & mask, 0);
      expect(host.settings.permissions.allowFileChanges, isFalse);
      expect(changes, hasLength(11));
      for (final settings in changes) {
        expect(settings.permissions.deviceAuthorization, isTrue);
        expect(settings.permissions.outgoing.control, outgoing.control);
        expect(
          settings.permissions.outgoing.capabilities,
          outgoing.capabilities,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'legacy file access narrows to a chosen folder and keeps the inbox separate',
    (tester) async {
      final inbox = Platform.isWindows ? r'C:\Received' : '/home/received';
      final shared = Platform.isWindows ? r'C:\Shared' : '/home/shared';
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false
        ..settings = DesktopSettings(
          downloadRoot: inbox,
          fileAccessScope: FileAccessScope.askEachTime,
          permissions: DesktopPermissions(
            outgoing: SessionPermissions.viewing,
            incoming: SessionPermissions(
              control: false,
              capabilities: HostRequest.transferMask,
            ),
          ),
        );
      addTearDown(host.dispose);
      final messenger = tester.binding.defaultBinaryMessenger;
      const folders = MethodChannel('dev.nexdesk/m1_texture');
      messenger.setMockMethodCallHandler(folders, (call) async {
        expect(call.method, 'selectDirectory');
        return shared;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(folders, null));
      var attempts = 0;
      await tester.binding.setSurfaceSize(const Size(950, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, update) => _settingsPage(
                SettingsCategory.security,
                const WorkspacePreferences(),
                host: host,
                onReceiverChanged: (value) async => update(() {
                  host.settings = value;
                  if (value.shareRoot == shared) {
                    attempts++;
                    host.shareIssue = attempts == 1
                        ? '无法打开被控端共享目录，请检查路径和权限。'
                        : null;
                  }
                }),
              ),
            ),
          ),
        ),
      );

      Future<void> press(Finder item) async {
        await tester.ensureVisible(item);
        await tester.tap(item);
        await tester.pumpAndSettle();
      }

      final access = find.byKey(const ValueKey('receiver-file-access-scope'));
      final toggle = find.byWidgetPredicate(
        (w) => w is NdSwitch && w.label == '允许文件传输',
      );
      expect(host.settings.fileAccessScope, FileAccessScope.askEachTime);
      expect(
        tester.widget<NdSegmented<FileAccessScope>>(access).options.values,
        ['全部目录', '指定文件夹'],
      );
      expect(find.text('被控端文件共享目录'), findsNothing);
      await press(find.descendant(of: access, matching: find.text('指定文件夹')));
      expect(find.text('被控端文件共享目录'), findsOneWidget);
      final save = find.widgetWithText(NdButton, '保存目录');
      expect(tester.widget<NdButton>(save).onPressed, isNull);
      await press(find.widgetWithText(NdButton, '选择目录'));
      expect(host.settings.shareRoot, isEmpty);
      await press(save);
      expect(host.settings.fileAccessScope, FileAccessScope.shareRoot);
      expect(host.settings.shareRoot, shared);
      expect(attempts, 1);
      expect(find.text(host.shareIssue!), findsOneWidget);
      await press(find.text('重试共享'));
      expect(attempts, 2);
      expect(find.text('重试共享'), findsNothing);

      final folder = find.byType(EditableText).last;
      await tester.ensureVisible(folder);
      await tester.enterText(folder, '   ');
      await tester.pumpAndSettle();
      expect(tester.widget<NdButton>(save).onPressed, isNull);
      expect(host.settings.shareRoot, shared);

      await press(toggle);
      expect(access, findsNothing);
      expect(save, findsNothing);
      expect(host.settings.permissions.incoming.capabilities, 0);
      expect(host.settings.permissions.allowFileChanges, isFalse);
      await press(toggle);
      expect(host.settings.fileAccessScope, FileAccessScope.shareRoot);
      expect(host.settings.shareRoot, shared);
      expect(
        host.settings.permissions.incoming.capabilities,
        HostRequest.transferMask,
      );
      expect(host.settings.permissions.allowFileChanges, isTrue);
      expect(host.settings.downloadRoot, inbox);
      expect(host.settings.permissions.incoming.control, isFalse);
      expect(host.settings.permissions.outgoing.control, isFalse);
      expect(host.settings.permissions.deviceAuthorization, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'all-directory access requires confirmation and preserves the latest receiver draft',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false
        ..settings = const DesktopSettings(shareRoot: r'C:\Shared')
        ..request = const HostRequest(1, '来访设备', true, true, 63, false, null);
      addTearDown(host.dispose);
      final applied = <DesktopSettings>[];
      await tester.binding.setSurfaceSize(const Size(1100, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, update) => _settingsPage(
                SettingsCategory.security,
                const WorkspacePreferences(),
                host: host,
                onReceiverChanged: (settings) async {
                  applied.add(settings);
                  host.cancelDeferredSettings();
                  update(
                    () => host.settings = DesktopSettings.fromJson(
                      settings.toJson(),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      final access = find.byKey(const ValueKey('receiver-file-access-scope'));
      await tester.ensureVisible(access);
      await tester.pumpAndSettle();
      expect(
        tester.widget<NdSegmented<FileAccessScope>>(access).value,
        FileAccessScope.shareRoot,
      );
      final full = find.descendant(of: access, matching: find.text('全部目录'));
      await tester.tap(full);
      await tester.pumpAndSettle();
      expect(find.text('允许浏览本机全部目录？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(applied, isEmpty);
      expect(host.settings.fileAccessScope, FileAccessScope.shareRoot);
      await tester.tap(full);
      await tester.pumpAndSettle();
      expect(
        await host.saveSettings(
          host.settings.withLanListener(port: 54080, shareRoot: r'C:\Pending'),
          afterSession: true,
        ),
        isNull,
      );
      expect(host.hasDeferredSettings, isTrue);
      expect(host.settings.shareRoot, r'C:\Shared');
      await tester.tap(find.text('开启全盘访问'));
      await tester.pumpAndSettle();
      expect(applied.single.toJson()['file_access_scope'], 'full_system');
      expect(applied.single.port, 54080);
      expect(applied.single.shareRoot, r'C:\Pending');
      expect(
        tester.widget<NdSegmented<FileAccessScope>>(access).value,
        FileAccessScope.fullSystem,
      );
      expect(find.text('被控端文件共享目录'), findsNothing);
      final share = find.descendant(of: access, matching: find.text('指定文件夹'));
      await tester.ensureVisible(share);
      await tester.tap(share);
      await tester.pumpAndSettle();
      expect(find.text('被控端文件共享目录'), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText).last)
            .controller
            .text,
        r'C:\Pending',
      );
      expect(host.settings.shareRoot, r'C:\Pending');
      expect(host.settings.port, 54080);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'trusted-only preserves file permissions and clears terminal approval',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false
        ..settings = const DesktopSettings(
          allowShell: true,
          approvalPolicy: ApprovalPolicy.manual,
        );
      addTearDown(host.dispose);
      await tester.binding.setSurfaceSize(const Size(1100, 980));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => _settingsPage(
                SettingsCategory.security,
                const WorkspacePreferences(),
                host: host,
                onReceiverChanged: (settings) async =>
                    update(() => host.settings = settings),
              ),
            ),
          ),
        ),
      );
      final shell = find.byWidgetPredicate(
        (w) => w is NdSwitch && w.label == '允许远程终端（PTY）',
      );
      final transfer = find.byWidgetPredicate(
        (w) => w is NdSwitch && w.label == '允许文件传输',
      );
      final saved = host.settings.permissions.incoming.capabilities;
      expect(tester.widget<NdSwitch>(transfer).value, isTrue);
      expect(tester.widget<NdSwitch>(shell).value, isTrue);
      final policy = tester.widget<NdSelect<ApprovalPolicy>>(
        find.byType(NdSelect<ApprovalPolicy>),
      );
      expect(policy.value, ApprovalPolicy.trustedDevices);
      expect(policy.options.keys, [
        ApprovalPolicy.passwordAccess,
        ApprovalPolicy.trustedDevices,
        ApprovalPolicy.trustedOnly,
      ]);
      expect(host.settings.approvalPolicy, ApprovalPolicy.manual);
      await tester.tap(find.text(ApprovalPolicy.trustedDevices.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ApprovalPolicy.trustedOnly.label).last);
      await tester.pumpAndSettle();
      expect(host.settings.approvalPolicy, ApprovalPolicy.trustedOnly);
      expect(host.settings.allowShell, isFalse);
      expect(tester.widget<NdSwitch>(shell).onChanged, isNull);
      expect(tester.widget<NdSwitch>(transfer).value, isTrue);
      expect(host.settings.permissions.incoming.capabilities, saved);
      await tester.tap(find.text(ApprovalPolicy.trustedOnly.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ApprovalPolicy.trustedDevices.label).last);
      await tester.pumpAndSettle();
      expect(host.settings.approvalPolicy, ApprovalPolicy.trustedDevices);
      expect(tester.widget<NdSwitch>(shell).onChanged, isNotNull);
      expect(tester.widget<NdSwitch>(shell).value, isFalse);
      expect(tester.widget<NdSwitch>(transfer).value, isTrue);
      expect(tester.widget<NdSwitch>(transfer).onChanged, isNotNull);
      expect(host.settings.permissions.incoming.capabilities, saved);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Mac exposes PC mappings, preserves the chosen delete mode across toggles',
    (tester) async {
      var prefs = const WorkspacePreferences({'map_modifiers': false});
      await tester.binding.setSurfaceSize(const Size(880, 580));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, update) => _settingsPage(
                SettingsCategory.input,
                prefs,
                onSave: (next) async => update(
                  () => prefs = WorkspacePreferences.fromJson(next.toJson()),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      expect(find.text('远控 Windows / Linux 按键映射'), findsOneWidget);
      expect(find.text('远控 macOS 按键映射'), findsNothing);
      final selections = find.byWidgetPredicate(
        (w) => w is NdSelect<String> && w.options.containsKey('win'),
      );
      expect(
        tester
            .widgetList<NdSelect<String>>(selections)
            .map((item) => item.value),
        ['ctrl', 'win', 'alt'],
      );
      await tap(find.text('Backspace'));
      await tap(find.byKey(const ValueKey('delete')));
      expect(prefs.windowsModifierKeys.backspace, 'delete');
      final toggle = find.byWidgetPredicate(
        (w) => w is NdSwitch && w.label == '启用跨平台按键映射',
      );
      await tap(toggle);
      expect(prefs.modifierMapping, isNull);
      expect(selections, findsNothing);
      await tap(toggle);
      expect(prefs.modifierMapping?.backspace, 0x7004c);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'shortcut recorder rejects duplicate chords and saves a new one',
    (tester) async {
      var prefs = const WorkspacePreferences();
      await tester.binding.setSurfaceSize(const Size(1050, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => _settingsPage(
                SettingsCategory.input,
                prefs,
                onSave: (next) async => update(() => prefs = next),
              ),
            ),
          ),
        ),
      );
      final shortcut = find.widgetWithText(NdButton, 'Ctrl + Alt + W');
      await tester.ensureVisible(shortcut);
      await tester.tap(shortcut);
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.pump();
      expect(find.text('该组合键已用于其他操作。'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(NdModal), findsNothing);
      expect(
        WorkspacePreferences.fromJson(prefs.toJson())
            .shortcut(SessionShortcut.wall)
            .label,
        'Ctrl + Alt + J',
      );
    },
  );
  testWidgets('masks credentials and only reveals them by request', (
    tester,
  ) async {
    final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
      ..loading = false
      ..directoryDevice = '482071357'
      ..directoryCode = 'Ko9dQ7'
      ..endpoint = '192.168.2.105:53980'
      ..code = 't7EdJ8';
    addTearDown(host.dispose);
    await tester.binding.setSurfaceSize(const Size(1050, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: Scaffold(
          body: AssistPage(
            validator: null,
            host: host,
            connecting: false,
            active: true,
            onConnect: (_, _) async {},
            onReceiverChanged: (_) async {},
            onSettings: () {},
          ),
        ),
      ),
    );

    expect(find.text('482 *** 357'), findsOneWidget);
    expect(find.text('Ko9dQ7'), findsNothing);
    await tester.tap(find.byTooltip('显示识别码'));
    await tester.pumpAndSettle();
    expect(find.text('482 071 357'), findsOneWidget);
    await tester.tap(find.byTooltip('复制临时密码'));
    await tester.pumpAndSettle();
    expect(clipboard, 'Ko9dQ7');
    await tester.tap(find.text('连接模式-临时密码'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅使用安全密码'));
    await tester.pumpAndSettle();
    expect(find.text('修改安全密码'), findsOneWidget);
    expect(find.text('本机接收程序暂不可用。'), findsOneWidget);
    expect(
      tester.widget<NdButton>(find.widgetWithText(NdButton, '保存')).onPressed,
      isNull,
    );
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('局域网直连'));
    await tester.pumpAndSettle();
    expect(find.text('192.***.***.105'), findsOneWidget);
    await tester.tap(find.byTooltip('复制局域网地址'));
    await tester.pumpAndSettle();
    expect(clipboard, '192.168.2.105:53980');
    expect(find.text('t7EdJ8'), findsNothing);
  });

  testWidgets(
    'persists display preferences including automatic virtual displays',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(960, 620));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var prefs = const WorkspacePreferences();
      var category = SettingsCategory.display;
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.dark),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => SettingsPage(
                category: category,
                onCategory: (value) => update(() => category = value),
                preferences: prefs,
                host: null,
                saving: false,
                onSave: (value) async {
                  update(
                    () => prefs = WorkspacePreferences.fromJson(value.toJson()),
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
      await tester.tap(find.text('窗口模式'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全屏模式').last);
      await tester.pumpAndSettle();
      expect(prefs.enabled('fullscreen'), isTrue);
      Finder setting(String label) => find.byWidgetPredicate(
        (widget) => widget is NdSwitch && widget.label == label,
      );
      expect(find.text('画质模式'), findsOneWidget);
      expect(find.text('自动（推荐）'), findsOneWidget);
      await tester.tap(find.text('自动适应窗口'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('原始比例 (1:1)').last);
      await tester.pumpAndSettle();
      expect(prefs.enabled('actual_pixels'), isTrue);
      final trueColor = setting('真彩模式（4:4:4）');
      expect(tester.widget<NdSwitch>(trueColor).value, isTrue);
      await tester.ensureVisible(trueColor);
      await tester.tap(trueColor);
      await tester.pumpAndSettle();
      expect(prefs.get<bool>('chroma_444'), isFalse);
      expect(find.text('阶段 2'), findsNothing);
      expect(find.text('计划支持'), findsNothing);
      for (final title in ['允许远控端开启隐私屏', '允许远控端静音本机扬声器', '允许远控端禁用本地键鼠']) {
        final control = tester.widget<NdSwitch>(setting(title));
        expect(control.value, isFalse);
        expect(control.onChanged, isNull);
      }
      final autoDisplay = setting('连接时自动创建虚拟屏幕');
      expect(tester.widget<NdSwitch>(autoDisplay).value, isFalse);
      await tester.ensureVisible(autoDisplay);
      await tester.tap(autoDisplay);
      await tester.pumpAndSettle();
      expect(prefs.autoVirtualDisplay, isTrue);
      expect(prefs.forSession()['auto_virtual_display'], isTrue);
      expect(
        prefs
            .withValue(WorkspacePreferences.autoVirtualDisplayKey, false)
            .toJson(),
        isNot(contains('auto_virtual_display')),
      );
      expect(setting('允许远控端创建虚拟屏幕'), findsOneWidget);
      expect(prefs.scaleCursor && prefs.hardwareDecode, isTrue);
      for (final label in ['缩放鼠标', '硬解优先']) {
        final control = setting(label);
        expect(tester.widget<NdSwitch>(control).value, isTrue);
        await tester.ensureVisible(control);
        await tester.tap(control);
        await tester.pumpAndSettle();
        expect(tester.widget<NdSwitch>(control).value, isFalse);
      }
      expect(prefs.hardwareDecode, isFalse);
      expect(prefs.scaleCursor, isFalse);
      expect(prefs.forSession()['hardware_decode'], isFalse);
      expect(prefs.forSession()['scale_cursor'], isFalse);
      if (Platform.isWindows || Platform.isMacOS) {
        final acceleration = find.byWidgetPredicate(
          (widget) => widget is NdSwitch && widget.label == '渲染加速',
        );
        await tester.ensureVisible(acceleration);
        await tester.tap(acceleration);
        await tester.pumpAndSettle();
        expect(prefs.get<bool>('accelerated_rendering'), isFalse);
      }
      await tester.tap(find.byKey(const ValueKey('settings-category-input')));
      await tester.pumpAndSettle();
      final invert = find.byWidgetPredicate(
        (widget) => widget is NdSwitch && widget.label == '反转滚轮方向',
      );
      await tester.ensureVisible(invert);
      await tester.tap(invert);
      await tester.pumpAndSettle();
      expect(prefs.enabled('invert_wheel'), isTrue);
      await tester.tap(find.byKey(const ValueKey('settings-category-display')));
      await tester.pumpAndSettle();
      expect(find.text('全屏模式'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'display preferences ignore legacy quality and group receiver encoding under advanced settings',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false
        ..settings = const DesktopSettings(
          transportEngine: TransportEnginePreference.webRtc,
          quality: 'smooth',
          fps: 60,
          streamResolution: StreamResolution.hd,
          maxVideoMbps: 3,
          videoCodec: DesktopVideoCodec.av1,
          softwareEncoding: true,
        );
      addTearDown(host.dispose);
      await tester.binding.setSurfaceSize(const Size(1100, 730));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      Widget settings(WorkspacePreferences preferences) => MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: Scaffold(
          body: _settingsPage(
            SettingsCategory.display,
            preferences,
            host: host,
          ),
        ),
      );
      final trueColor = find.byWidgetPredicate(
        (widget) => widget is NdSwitch && widget.label == '真彩模式（4:4:4）',
      );
      await tester.pumpWidget(settings(const WorkspacePreferences()));
      expect(find.text('30 FPS'), findsOneWidget);
      expect(find.text('60 FPS'), findsNothing);
      final rates = tester.widget<NdSelect<int>>(
        find.widgetWithText(NdSelect<int>, '30 FPS'),
      );
      expect(rates.options.keys, [0, 30, 60, 120, 144, 160, 240]);
      expect(tester.widget<NdSwitch>(trueColor).value, isTrue);
      expect(find.text('兼容画质参数'), findsNothing);
      expect(find.text('被控端编码'), findsNothing);
      final advanced = find.ancestor(
        of: find.text('高级设置'),
        matching: find.byType(NdSectionCard),
      );
      expect(
        find.descendant(of: advanced, matching: find.text('初始共享显示器')),
        findsOneWidget,
      );
      final codec = tester.widget<NdSelect<DesktopVideoCodec>>(
        find.descendant(
          of: advanced,
          matching: find.byType(NdSelect<DesktopVideoCodec>),
        ),
      );
      expect(codec.value, DesktopVideoCodec.av1);
      expect(codec.onChanged, isNotNull);
      final hardware = tester.widget<NdSwitch>(
        find.byWidgetPredicate(
          (widget) => widget is NdSwitch && widget.label == '硬编优先',
        ),
      );
      expect(hardware.value, isFalse);
      expect(hardware.onChanged, isNotNull);
      expect(codec.options, contains(DesktopVideoCodec.vp8));

      host.settings = host.settings.withLanListener(
        transportEngine: TransportEnginePreference.nativeUdp,
        videoCodec: DesktopVideoCodec.vp8,
      );
      await tester.pumpWidget(settings(const WorkspacePreferences()));
      final nativeCodec = tester.widget<NdSelect<DesktopVideoCodec>>(
        find.byType(NdSelect<DesktopVideoCodec>),
      );
      expect(nativeCodec.value, DesktopVideoCodec.auto);
      expect(nativeCodec.options, isNot(contains(DesktopVideoCodec.vp8)));
      final nativeHardware = tester.widget<NdSwitch>(
        find.byWidgetPredicate(
          (widget) => widget is NdSwitch && widget.label == '硬编优先',
        ),
      );
      expect(nativeHardware.value, isTrue);
      expect(nativeHardware.onChanged, isNull);

      await tester.pumpWidget(
        settings(const WorkspacePreferences({'quality': 1, 'fps': 144})),
      );
      expect(find.text('144 FPS'), findsOneWidget);
      expect(tester.widget<NdSwitch>(trueColor).value, isFalse);
      await tester.pumpWidget(settings(const WorkspacePreferences({'fps': 0})));
      final fixed = tester.widget<NdSwitch>(
        find.byWidgetPredicate((w) => w is NdSwitch && w.label == '固定帧率'),
      );
      expect(fixed.value, isFalse);
      expect(fixed.onChanged, isNull);
    },
  );

  testWidgets(
    'Native UDP screen selector explains a saved picker and offers concrete screens only',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false
        ..sources = const [
          HostSource('screen:7', '显示器 1'),
          HostSource('picker', '使用系统选屏窗口'),
        ]
        ..settings = const DesktopSettings(
          transportEngine: TransportEnginePreference.nativeUdp,
          source: 'picker',
        );
      addTearDown(host.dispose);
      await tester.binding.setSurfaceSize(const Size(1100, 730));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Future<void> show() => tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: Scaffold(
            body: _settingsPage(
              SettingsCategory.display,
              const WorkspacePreferences(),
              host: host,
            ),
          ),
        ),
      );
      await show();
      expect(find.textContaining('当前连接方式无法使用系统选屏窗口'), findsOneWidget);
      host.settings = host.settings.withLanListener(source: '');
      await show();
      final selector = find.byWidgetPredicate(
        (w) => w is NdSelect<String> && w.options.containsKey('screen:7'),
      );
      expect(
        tester.widget<NdSelect<String>>(selector).options.containsKey('picker'),
        isFalse,
      );
      host.syncTransportEngine(TransportEnginePreference.webRtc);
      await show();
      expect(
        tester.widget<NdSelect<String>>(selector).options.containsKey('picker'),
        isTrue,
      );
    },
  );

  testWidgets(
    'transport policy defaults to automatic and changes only after save',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 730));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var category = SettingsCategory.display;
      var persisted = <String, Object?>{};
      var completion = Completer<bool>();
      var saving = false;
      Widget settings() => MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, update) => SettingsPage(
              category: category,
              onCategory: (value) => update(() => category = value),
              preferences: WorkspacePreferences.fromJson(persisted),
              host: null,
              saving: saving,
              onSave: (value) async {
                update(() => saving = true);
                final success = await completion.future;
                update(() {
                  if (success) persisted = value.toJson();
                  saving = false;
                });
              },
              onReceiverChanged: (_) async {},
              onResetPresets: () {},
              onSaveProxy: (_, _) async => false,
              onTemporaryPassword: () {},
            ),
          ),
        ),
      );

      await tester.pumpWidget(settings());
      await tester.tap(find.byKey(const ValueKey('settings-category-network')));
      await tester.pumpAndSettle();
      final selector = find.byKey(const ValueKey('settings-transport-engine'));
      NdSegmented<TransportEnginePreference> engineControl() =>
          tester.widget(selector);
      expect(find.text('连接方式'), findsOneWidget);
      expect(engineControl().value, TransportEnginePreference.automatic);

      await tester.tap(
        find.descendant(of: selector, matching: find.text('仅 WebRTC')),
      );
      await tester.pump();
      expect(engineControl().value, TransportEnginePreference.automatic);
      expect(engineControl().onChanged, isNull);
      completion.complete(false);
      await tester.pumpAndSettle();
      expect(persisted, isEmpty);
      expect(engineControl().value, TransportEnginePreference.automatic);

      completion = Completer<bool>();
      await tester.tap(
        find.descendant(of: selector, matching: find.text('仅 WebRTC')),
      );
      completion.complete(true);
      await tester.pumpAndSettle();
      expect(persisted['transport_engine'], 'webrtc');
      expect(engineControl().value, TransportEnginePreference.webRtc);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(settings());
      expect(engineControl().value, TransportEnginePreference.webRtc);
      final launch = SessionWindowLaunch(
        viewer: 1,
        address: '127.0.0.1',
        port: 53980,
        origin: null,
        settings: const DesktopSettings(),
        preferences: WorkspacePreferences.fromJson(persisted),
        saved: false,
      );
      final restored = SessionWindowLaunch.decode(launch.encode());
      expect(restored.transportEngine, TransportEnginePreference.webRtc);
      expect(
        restored.settings.transportEngine,
        TransportEnginePreference.webRtc,
      );
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  test('transport engine uses the platform default for older settings', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in [
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final expected = platform == TargetPlatform.linux
          ? TransportEnginePreference.webRtc
          : TransportEnginePreference.nativeUdp;
      expect(const WorkspacePreferences().transportEngine, expected);
      expect(const DesktopSettings().transportEngine, expected);
    }
  });

  test('diagnostics only export approved fields and values', () {
    final report = sanitizedDesktopDiagnostics(
      platform: 'windows',
      version: null,
      receiverReady: false,
      directoryStatus: null,
      history: null,
      transferHistoryFailures: {
        'open': 1,
        'busy': 2,
        'write': 'path',
        'unknown': 6,
        'read_only': -1,
      },
    );
    expect(report['transfer_history_failures'], {'open': 1, 'busy': 2});
    final result = sanitizedDesktopDiagnostics(
      platform: 'windows',
      version: '0.1.13',
      receiverReady: true,
      receiverExitStatus: '0xC0000005',
      directoryStatus: 'https://private.example.test',
      history: [
        {
          'direction': 'incoming',
          'mode': 'lan',
          'time': 136,
          'outcome': 'connected',
          'ip': '192.168.1.105',
          'password': 'fixture',
          'path': r'C:\Users\Example\private',
        },
        {'direction': 'incoming', 'mode': 'id', 'outcome': 'private event'},
      ],
    );
    expect(result['directory'], 'unconfigured');
    expect(result['receiver_exit_status'], '0xC0000005');
    expect(result['session_events'], [
      {
        'direction': 'incoming',
        'mode': 'lan',
        'time': 136,
        'outcome': 'connected',
      },
    ]);
    final json = jsonEncode(result);
    expect(json, isNot(contains('private')));
    expect(json, isNot(contains('192.168')));
    expect(json, isNot(contains('fixture')));
  });

  test('Mac receiver diagnostics only include bounded numeric exit codes', () {
    Object? exported(String status, {String platform = 'macos'}) =>
        sanitizedDesktopDiagnostics(
          platform: platform,
          version: null,
          receiverReady: false,
          receiverExitStatus: status,
          directoryStatus: null,
          history: null,
        )['receiver_exit_status'];

    for (final status in ['signal 6', 'signal 31', 'exit 1', 'exit 255']) {
      expect(exported(status), status);
      expect(exported(status, platform: 'windows'), isNull);
    }
    for (final status in [
      'signal 0',
      'signal 32',
      'signal 06',
      'exit 0',
      'exit 256',
      'exit -6',
      'exit 1\nprivate',
      'signal 6 /Users/private',
      '0xC0000005',
    ]) {
      expect(exported(status), isNull);
    }
  });

  testWidgets('exports only diagnostics to the selected local folder', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('nexdesk-diagnostics-');
    addTearDown(() {
      for (final file in dir.listSync().whereType<File>()) {
        file.deleteSync();
      }
      dir.deleteSync();
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('dev.nexdesk/m1_texture');
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'selectDirectory');
      return dir.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: FeedbackPage(host: null))),
    );
    await tester.enterText(find.byType(TextField), '反馈内容样本');
    await tester.runAsync(() => tester.tap(find.text('导出本地诊断包')));
    final saved = find.textContaining('已导出 nexdesk-diag-');
    for (var attempt = 0; attempt < 50 && saved.evaluate().isEmpty; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(saved, findsOneWidget);
    final file = dir.listSync().whereType<File>().single;
    expect(file.path, endsWith('.json'));
    final content = file.readAsStringSync();
    expect(content, isNot(contains('反馈内容样本')));
    expect(jsonDecode(content)['app'], 'Twinsill');
  });

  testWidgets(
    'feedback previews sanitized diagnostics and maintains local records',
    (tester) async {
      final native = _FeedbackHistoryDesktop();
      final host = HostController(native, defaultDirectory: '')
        ..loading = false
        ..request = const HostRequest(1, '来访设备', true, true, 63, false, null);
      addTearDown(host.dispose);
      expect(
        await host.saveSettings(
          host.settings.withLanListener(lanAllowed: false),
          afterSession: true,
        ),
        isNull,
      );
      expect(host.hasDeferredSettings, isTrue);
      final messenger = tester.binding.defaultBinaryMessenger;
      const background = MethodChannel('dev.nexdesk/background');
      messenger.setMockMethodCallHandler(background, (call) async {
        expect(call.method, 'appVersion');
        return '0.1.15';
      });
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(background, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: host,
              builder: (_, _) => FeedbackPage(host: host),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> tap(String label) async {
        final button = find.widgetWithText(NdButton, label);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      expect(find.textContaining('connected'), findsOneWidget);
      await tap('查看和复制诊断');
      expect(find.text('本机诊断'), findsOneWidget);
      await tap('复制诊断');
      final report = jsonDecode(copied!) as Map;
      expect(report['session_events'], [
        {
          'direction': 'incoming',
          'mode': 'lan',
          'outcome': 'connected',
          'time': 100,
        },
      ]);
      expect(copied, isNot(contains('private-test-value')));

      await tap('清除本机会话记录');
      await tap('取消');
      expect(native.clears, 0);
      expect(find.textContaining('connected'), findsOneWidget);
      await tap('清除本机会话记录');
      await tap('清除记录');
      expect(native.clears, 1);
      expect(find.text('暂无会话事件。'), findsOneWidget);

      await tap('取消待生效的设置');
      expect(host.hasDeferredSettings, isFalse);
      expect(host.settings.lanAllowed, isTrue);
      expect(find.text('取消待生效的设置'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

class _FeedbackHistoryDesktop extends MenuDesktopFixture {
  int clears = 0;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    switch (request['operation']) {
      case 'session_history':
        return [
          if (clears == 0)
            const {
              'direction': 'incoming',
              'mode': 'lan',
              'outcome': 'connected',
              'time': 100,
              'endpoint': 'private-test-value',
            },
        ];
      case 'clear_session_history':
        clears++;
        return null;
      default:
        return super.local(request);
    }
  }
}

SettingsPage _settingsPage(
  SettingsCategory category,
  WorkspacePreferences preferences, {
  HostController? host,
  Future<void> Function(WorkspacePreferences)? onSave,
  Future<void> Function(DesktopSettings)? onReceiverChanged,
  Future<bool> Function(Map<String, Object?>, String?)? onSaveProxy,
}) => SettingsPage(
  category: category,
  preferences: preferences,
  host: host,
  saving: false,
  onCategory: (_) {},
  onSave: onSave ?? (_) async {},
  onReceiverChanged: onReceiverChanged ?? (_) async {},
  onResetPresets: () {},
  onSaveProxy: onSaveProxy ?? (_, _) async => false,
  onTemporaryPassword: () {},
);

class _PowerSettingsDesktop extends MenuDesktopFixture {
  WorkspacePreferences saved = const WorkspacePreferences({
    WorkspacePreferences.preventSleepKey: true,
  });
  final powerCalls = <bool>[];
  bool rejectPower = false, rejectSave = false;
  int saves = 0;

  @override
  bool get supportsDirectory => false;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    switch (request['operation']) {
      case 'desktop_preferences':
        // Keep this widget test independent of the receiver subprocess.
        throw StateError('receiver unavailable');
      case 'recent':
        return const [];
      case 'workspace_preferences':
        return saved.toJson();
      case 'set_prevent_sleep':
        powerCalls.add(request['enabled'] as bool);
        return !rejectPower;
      case 'save_workspace_preferences':
        saves++;
        if (rejectSave) throw StateError('save failed');
        saved = WorkspacePreferences.fromJson(request['settings']);
        return saved.toJson();
      default:
        return super.local(request);
    }
  }
}
