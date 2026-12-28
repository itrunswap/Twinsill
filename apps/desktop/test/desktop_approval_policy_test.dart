import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/session_permissions.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/settings/settings_page.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  test(
    'fresh settings allow authenticated access without expanding legacy scopes',
    () {
      final fresh = const DesktopSettings().toJson();
      expect(fresh['file_access_scope'], 'full_system');
      expect(fresh['approval_policy'], 'password_access');
      expect(const DesktopSettings().permissions.allowFileChanges, isTrue);
      expect(const DesktopSettings().permissions.deviceAuthorization, isTrue);
      expect(
        DesktopSettings.fromJson(fresh).fileAccessScope,
        FileAccessScope.fullSystem,
      );
      for (final root in ['', '/Users/shared']) {
        final old = Map<String, Object?>.from(fresh)
          ..remove('file_access_scope')
          ..['share_root'] = root;
        final restored = DesktopSettings.fromJson(old);
        expect(restored.fileAccessScope, FileAccessScope.shareRoot);
        expect(restored.shareRoot, root);
        expect(
          restored.withLanListener(port: 54001).toJson()['file_access_scope'],
          isNull,
        );
        final explicit = restored.withLanListener(
          fileAccessScope: FileAccessScope.askEachTime,
        );
        expect(explicit.shareRoot, isEmpty);
        expect(explicit.toJson()['file_access_scope'], 'ask_each_time');
      }
      expect(
        FileAccessScope.fromValue('future-mode'),
        FileAccessScope.shareRoot,
      );
    },
  );

  test('permissions distinguish missing fields from stored opt-outs', () {
    for (final value in [null, <String, Object?>{}]) {
      final defaults = DesktopPermissions.fromJson(value);
      expect(defaults.deviceAuthorization, isTrue);
      expect(defaults.allowFileChanges, isTrue);
    }
    final legacy = DesktopPermissions.fromJson({
      'device_authorization': false,
      'allow_file_changes': false,
    });
    final saved = DesktopPermissions.fromJson(legacy.toJson());
    expect(saved.deviceAuthorization, isFalse);
    expect(saved.allowFileChanges, isFalse);
    for (final writable in [true, false]) {
      final perms = DesktopPermissions.fromJson({
        'allowed_capabilities': writable ? 8 : 4,
      });
      expect(perms.allowFileChanges, writable);
      expect(perms.toJson()['allow_file_changes'], writable);
    }
    for (final policy in ApprovalPolicy.values) {
      final raw = DesktopSettings(approvalPolicy: policy).toJson();
      expect(DesktopSettings.fromJson(raw).approvalPolicy, policy);
    }
  });

  test(
    'restores previous approval choices and preserves password approval',
    () {
      final legacy = const DesktopSettings().toJson()
        ..remove('approval_policy')
        ..['unattended'] = true;
      expect(
        DesktopSettings.fromJson(legacy).approvalPolicy,
        ApprovalPolicy.trustedDevices,
      );
      expect(
        DesktopSettings.fromJson(
          const DesktopSettings(approvalPolicy: ApprovalPolicy.password)
              .withLanListener(port: 53981)
              .toJson(),
        ).approvalPolicy,
        ApprovalPolicy.password,
      );

      final saved = ConnectionPassword.request(
        permissions: const DesktopPermissions(deviceAuthorization: true),
        offersCollaboration: true,
        stored: true,
      );
      expect(saved.stored, isTrue);
      expect(saved.remember, isTrue);
      expect(saved.code, isEmpty);
      expect(saved.control, isTrue);
      expect(saved.deviceAuthorization, isTrue);
    },
  );

  testWidgets(
    'security has three groups, eight switches and one file scope',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..loading = false;
      addTearDown(host.dispose);
      await tester.binding.setSurfaceSize(const Size(1040, 770));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_settings(host));
      await _tap(
        tester,
        find.byKey(const ValueKey('settings-category-security')),
      );
      expect(
        tester
            .widgetList<NdSectionCard>(find.byType(NdSectionCard))
            .map((card) => card.title),
        ['接入验证', '来访权限', '隐私与防护'],
      );
      final approval = _card('接入验证');
      for (final label in ['管理可信设备', '设置临时密码', '连接确认方式', '输入密码直接连接']) {
        expect(
          find.descendant(of: approval, matching: find.text(label)),
          findsOneWidget,
        );
      }
      expect(find.byType(NdSwitch), findsNWidgets(8));
      expect(find.text('应用新策略'), findsNothing);
      expect(tester.widget<NdSwitch>(_switch('允许文件传输')).value, isTrue);
      expect(tester.widget<NdSwitch>(_switch('允许远程终端（PTY）')).value, isFalse);
      expect(find.text('文件访问范围'), findsOneWidget);
      for (final removed in [
        '使用推荐设置',
        '连接时提供本机设备身份',
        '保存历史连接密码',
        '允许接收文件',
        '密码验证后直接传文件',
        '远程文件管理',
        '允许覆盖、重命名和删除',
        '初始共享显示器',
        'Mac 系统权限',
      ]) {
        expect(find.text(removed), findsNothing);
      }
      await _tap(
        tester,
        find.byKey(const ValueKey('settings-category-display')),
      );
      final refresh = _iconButton('刷新显示器列表');
      expect(tester.widget<NdIconButton>(refresh).onPressed, isNotNull);
      expect(
        find.descendant(of: _card('高级设置'), matching: find.text('初始共享显示器')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: _card('全局连接设置'), matching: _switch('保存历史连接密码')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets('saving security settings enables legacy device identity', (
    tester,
  ) async {
    final legacy = DesktopSettings.fromJson({
      ...const DesktopSettings().toJson(),
      'permissions': {
        'device_authorization': false,
        'allow_file_changes': false,
      },
    });
    final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
      ..settings = legacy
      ..loading = false;
    addTearDown(host.dispose);
    final changes = <DesktopSettings>[];
    await tester.pumpWidget(_settings(host, changes: changes));
    await _tap(
      tester,
      find.byKey(const ValueKey('settings-category-security')),
    );
    expect(host.settings.permissions.deviceAuthorization, isFalse);
    expect(changes, isEmpty);

    await _tap(tester, _switch('允许共享系统声音'));
    final saved = changes.single.permissions.toJson();
    expect(saved['device_authorization'], isTrue);
    expect(saved['allow_file_changes'], isFalse);
  });

  for (final old in [ApprovalPolicy.manual, ApprovalPolicy.password]) {
    testWidgets(
      'applying the projected ${old.name} policy upgrades a writable profile once',
      (tester) async {
        final legacy = DesktopSettings(
          approvalPolicy: old,
          shareRoot: '/Users/shared',
          permissions: const DesktopPermissions(
            deviceAuthorization: false,
            allowFileChanges: false,
          ),
        );
        final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
          ..settings = legacy
          ..loading = false;
        addTearDown(host.dispose);
        final changes = <DesktopSettings>[];
        await tester.pumpWidget(_settings(host, changes: changes));
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-category-security')),
        );
        expect(changes, isEmpty);
        expect(
          find.textContaining(
            old == ApprovalPolicy.password ? '仅远控免确认，传文件仍需本机同意' : '每次连接都需本机同意',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('允许覆盖、改名和删除文件'), findsOneWidget);
        await _tap(tester, find.text('应用新策略'));
        expect(changes.single.toJson(), {
          ...legacy.toJson(),
          'approval_policy': old.desktopAdmission.value,
          'permissions': {
            ...legacy.permissions.toJson(),
            'device_authorization': true,
            'allow_file_changes': true,
          },
        });
        expect(find.text('应用新策略'), findsNothing);
        expect(find.textContaining('当前沿用旧版设置'), findsNothing);
        await _tap(tester, find.byType(NdSelect<ApprovalPolicy>));
        await _tap(tester, find.text(old.desktopAdmission.label).last);
        expect(changes, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'legacy ${old.name} is projected until an explicit security save',
      (tester) async {
        final legacy = DesktopSettings(
          approvalPolicy: old,
          fileAccessScope: FileAccessScope.shareRoot,
          shareRoot: '/Users/shared',
          downloadRoot: '/Users/inbox',
          permissions: const DesktopPermissions(
            deviceAuthorization: false,
            outgoing: SessionPermissions.viewing,
            incoming: SessionPermissions(control: true, capabilities: 4 | 128),
          ),
        );
        final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
          ..settings = legacy
          ..loading = false;
        addTearDown(host.dispose);
        final changes = <DesktopSettings>[];
        await tester.pumpWidget(_settings(host, changes: changes));
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-category-security')),
        );
        expect(find.text(legacy.accessNotice), findsOneWidget);
        final select = find.byType(NdSelect<ApprovalPolicy>);
        final menu = tester.widget<NdSelect<ApprovalPolicy>>(select);
        expect(menu.value, old.desktopAdmission);
        expect(menu.options.keys, [
          ApprovalPolicy.passwordAccess,
          ApprovalPolicy.trustedDevices,
          ApprovalPolicy.trustedOnly,
        ]);
        expect(host.settings.approvalPolicy, old);
        expect(changes, isEmpty);
        await _tap(tester, select);
        await _tap(tester, find.text(old.desktopAdmission.label).last);
        expect(changes.single.toJson(), {
          ...legacy.toJson(),
          'approval_policy': old.desktopAdmission.value,
          'permissions': {
            ...legacy.permissions.toJson(),
            'device_authorization': true,
          },
        });
        expect(changes.single.permissions.allowFileChanges, isFalse);
        expect(find.text('应用新策略'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a legacy per-session scope persists until file transfer is re-enabled',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..settings = const DesktopSettings(
          fileAccessScope: FileAccessScope.askEachTime,
        )
        ..loading = false;
      addTearDown(host.dispose);
      await tester.pumpWidget(_settings(host));
      await _tap(
        tester,
        find.byKey(const ValueKey('settings-category-security')),
      );
      expect(find.textContaining('每次访问仍需本机同意'), findsOneWidget);
      await _tap(tester, _switch('允许文件传输'));
      expect(find.text('文件访问范围'), findsNothing);
      expect(host.settings.fileAccessScope, FileAccessScope.askEachTime);
      await _tap(tester, _switch('允许文件传输'));
      expect(host.settings.fileAccessScope, FileAccessScope.fullSystem);
      expect(host.settings.permissions.allowFileChanges, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'restore resets workspace preferences without clearing access or proxy credentials',
    (tester) async {
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..settings = const DesktopSettings(
          approvalPolicy: ApprovalPolicy.trustedOnly,
          shareRoot: '/shared',
        )
        ..loading = false;
      addTearDown(host.dispose);
      final previous = host.settings;
      const proxy = {
        'enabled': true,
        'user': 'fixture',
        'host': 'example.invalid',
      };
      const prefs = WorkspacePreferences({
        'save_passwords': false,
        'proxy': proxy,
      });
      WorkspacePreferences? restored;
      final changes = <DesktopSettings>[];
      await tester.pumpWidget(
        _settings(
          host,
          changes: changes,
          preferences: prefs,
          onSave: (settings) async {
            restored = settings;
          },
        ),
      );
      await _tap(tester, find.text('恢复默认设置'));
      await _tap(tester, find.widgetWithText(NdButton, '恢复默认'));
      expect(restored!.savePasswords, isTrue);
      expect(restored!.toJson()['proxy'], proxy);
      expect(changes, isEmpty);
      expect(host.settings, same(previous));
    },
  );

  testWidgets('network cards apply switches and keep port edits separate', (
    tester,
  ) async {
    final changes = <DesktopSettings>[];
    final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
      ..loading = false
      ..interfaces = const ['192.168.1.20', '192.168.1.21'];
    addTearDown(host.dispose);
    await tester.binding.setSurfaceSize(const Size(1040, 750));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_settings(host, changes: changes));

    expect(
      tester
          .widgetList<NdSectionCard>(find.byType(NdSectionCard))
          .map((card) => card.title),
      ['传输协议与路由', '局域网直连', '自托管 ID 服务', '网络代理'],
    );
    expect(find.text('刷新网卡和显示器'), findsNothing);
    expect(find.text('保存连接服务'), findsNothing);
    final refresh = _iconButton('刷新网卡列表');
    expect(tester.widget<NdIconButton>(refresh).glyph, NdGlyph.refresh);
    expect(tester.widget<NdIconButton>(refresh).onPressed, isNotNull);

    final port = find.byKey(const ValueKey('settings-lan-port'));
    final applyPort = find.widgetWithText(NdButton, '应用端口');
    await tester.ensureVisible(port);
    await tester.enterText(port, '65536');
    expect(changes, isEmpty);
    await _tap(tester, applyPort);
    expect(find.text('本机监听端口须为 1–65535。'), findsOneWidget);
    expect(changes, isEmpty);

    await tester.enterText(port, '54001');
    await _tap(tester, _switch('仅通过中继服务连接'));
    expect(changes, hasLength(1));
    expect(changes.last.forceRelay, isTrue);
    expect(changes.last.port, 53980);
    expect(tester.widget<TextField>(port).controller!.text, '54001');

    await _tap(tester, _switch('局域网自动发现'));
    expect(changes, hasLength(2));
    expect(changes.last.lanDiscoveryDisabled, isTrue);

    final adapter = find.descendant(
      of: _card('局域网直连'),
      matching: find.byType(NdSelect<String>),
    );
    await _tap(tester, adapter);
    await _tap(tester, find.byKey(const ValueKey('192.168.1.21')));
    expect(changes, hasLength(3));
    expect(changes.last.address, '192.168.1.21');
    expect(changes.last.port, 53980);

    await _tap(tester, applyPort);
    expect(changes, hasLength(4));
    expect(changes.last.port, 54001);
    expect(changes.last.address, '192.168.1.21');
    expect(changes.last.forceRelay, isTrue);

    await _tap(tester, _switch('允许局域网设备连接本机'));
    expect(changes, hasLength(5));
    expect(host.settings.lanAllowed, isFalse);
    expect(port, findsNothing);
    expect(refresh, findsNothing);
    expect(applyPort, findsNothing);
    expect(_switch('局域网自动发现'), findsOneWidget);

    await _tap(tester, _switch('允许局域网设备连接本机'));
    expect(changes, hasLength(6));
    expect(host.settings.lanAllowed, isTrue);
    expect(tester.widget<TextField>(port).controller!.text, '54001');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'self-hosted choices save at confirmation and test the active origin',
    (tester) async {
      final native = _DirectoryHealthDesktop();
      final changes = <DesktopSettings>[];
      final host = HostController(
        native,
        defaultDirectory: 'https://default.example.test',
      )..loading = false;
      addTearDown(host.dispose);
      await tester.binding.setSurfaceSize(const Size(800, 540));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_settings(host, changes: changes));

      final selfHosted = _switch('使用自托管服务');
      final confirm = find.widgetWithText(NdButton, '确认');
      final cancel = find.widgetWithText(NdButton, '取消');
      final server = find.byKey(const ValueKey('directory-server'));
      final port = find.descendant(
        of: find.byWidgetPredicate(
          (widget) => widget is NdInput && widget.label == '信令 HTTPS 端口',
        ),
        matching: find.byType(TextField),
      );
      await _tap(tester, selfHosted);
      expect(find.byType(NdModal), findsOneWidget);
      await _tap(tester, cancel);
      expect(changes, isEmpty);
      expect(tester.widget<NdSwitch>(selfHosted).value, isFalse);

      await _tap(tester, find.widgetWithText(NdButton, '编辑地址'));
      await tester.enterText(server, 'http://127.0.0.1');
      await tester.enterText(port, '65536');
      await _tap(tester, confirm);
      expect(find.text('请输入有效的服务器地址和端口。'), findsOneWidget);
      expect(changes, isEmpty);
      final key = find.byKey(const ValueKey('directory-enrollment-key'));
      expect(tester.widget<TextField>(key).obscureText, isTrue);
      await tester.enterText(port, '8443');
      await _tap(tester, confirm);
      expect(changes, hasLength(1));
      expect(changes.last.directory, 'http://127.0.0.1:8443');
      expect(changes.last.useSelfHosted, isFalse);
      expect(find.text('https://default.example.test'), findsOneWidget);

      await _tap(tester, selfHosted);
      expect(changes, hasLength(2));
      expect(changes.last.useSelfHosted, isTrue);
      expect(find.text('http://127.0.0.1:8443'), findsOneWidget);

      await _tap(tester, find.widgetWithText(NdButton, '测试连接'));
      expect(native.checkedOrigins, ['http://127.0.0.1:8443']);
      expect(find.text('邻窗 Twinsill 目录已就绪，协议版本兼容。'), findsOneWidget);
      for (final (status, hint) in [
        ('not_ready', '目录服务暂未就绪'),
        ('incompatible', '核对地址并升级目录服务'),
      ]) {
        native.health = status;
        await _tap(tester, find.widgetWithText(NdButton, '测试连接'));
        expect(find.textContaining(hint), findsOneWidget);
      }
      native.health = 'ready';
      await _tap(tester, find.widgetWithText(NdButton, '测试连接'));

      await _tap(tester, find.widgetWithText(NdButton, '编辑地址'));
      expect(
        tester.widget<TextField>(server).controller!.text,
        'http://127.0.0.1',
      );
      expect(tester.widget<TextField>(key).controller!.text, isEmpty);
      expect(tester.widget<TextField>(port).controller!.text, '8443');
      await tester.enterText(port, '9443');
      await _tap(tester, confirm);
      expect(changes, hasLength(3));
      expect(changes.last.useSelfHosted, isTrue);
      expect(find.text('http://127.0.0.1:9443'), findsOneWidget);
      expect(find.text('邻窗 Twinsill 目录已就绪，协议版本兼容。'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'enabling self-hosted with no address saves as soon as it is confirmed',
    (tester) async {
      final changes = <DesktopSettings>[];
      final host = HostController(
        MenuDesktopFixture(),
        defaultDirectory: 'https://default.example.test',
      )..loading = false;
      addTearDown(host.dispose);
      await tester.pumpWidget(_settings(host, changes: changes));

      await _tap(tester, _switch('使用自托管服务'));
      expect(changes, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey('directory-server')),
        'directory.example.test',
      );
      await _tap(tester, find.widgetWithText(NdButton, '确认'));
      expect(changes, hasLength(1));
      expect(changes.single.useSelfHosted, isTrue);
      expect(changes.single.directory, 'https://directory.example.test');
    },
  );

  testWidgets(
    'a connection to a different directory waits for explicit selection',
    (tester) async {
      final changes = <DesktopSettings>[];
      final host = HostController(
        MenuDesktopFixture(),
        defaultDirectory: 'https://default.example.test',
      )..loading = false;
      addTearDown(host.dispose);
      await tester.pumpWidget(
        _settings(
          host,
          changes: changes,
          suggestedDirectory: 'https://other.example.test',
        ),
      );

      expect(_card('网络代理'), findsNothing);
      expect(find.text('https://default.example.test'), findsOneWidget);
      expect(find.text('https://other.example.test'), findsOneWidget);
      expect(changes, isEmpty);
      await _tap(tester, find.widgetWithText(NdButton, '切换并继续连接'));
      expect(changes, hasLength(1));
      expect(
        changes.single.activeDirectory(host.defaultDirectory),
        'https://other.example.test',
      );
    },
  );
}

Finder _card(String title) => find.byWidgetPredicate(
  (widget) => widget is NdSectionCard && widget.title == title,
);

Finder _switch(String label) => find.byWidgetPredicate(
  (widget) => widget is NdSwitch && widget.label == label,
);

Finder _iconButton(String tooltip) => find.byWidgetPredicate(
  (widget) => widget is NdIconButton && widget.tooltip == tooltip,
);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Widget _settings(
  HostController host, {
  List<DesktopSettings>? changes,
  String? suggestedDirectory,
  WorkspacePreferences preferences = const WorkspacePreferences(),
  Future<void> Function(WorkspacePreferences)? onSave,
}) {
  var category = SettingsCategory.network;
  return MaterialApp(
    home: Scaffold(
      body: StatefulBuilder(
        builder: (_, setState) => SettingsPage(
          category: category,
          onCategory: (value) => setState(() => category = value),
          host: host,
          preferences: preferences,
          saving: false,
          suggestedDirectory: suggestedDirectory,
          onSave: onSave ?? (_) async {},
          onReceiverChanged: (settings) async {
            changes?.add(settings);
            setState(() => host.settings = settings);
          },
          onResetPresets: () {},
          onSaveProxy: (_, _) async => false,
          onTemporaryPassword: () {},
        ),
      ),
    ),
  );
}

class _DirectoryHealthDesktop extends MenuDesktopFixture {
  final checkedOrigins = <String>[];
  String health = 'ready';

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] == 'directory_health') {
      checkedOrigins.add(request['origin'] as String);
      return health;
    }
    return super.local(request);
  }
}
