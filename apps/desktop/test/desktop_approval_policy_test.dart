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
      expect(const DesktopSettings().permissions.allowFileChanges, isFalse);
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

  test(
    'recommended settings preserve local storage, addressing and opt-outs',
    () {
      const legacy = DesktopSettings(
        approvalPolicy: ApprovalPolicy.manual,
        fileAccessScope: FileAccessScope.shareRoot,
        shareRoot: r'C:\Shared',
        downloadRoot: r'D:\Received',
        port: 55201,
        allowShell: true,
        idReceiveDisabled: true,
        lanAllowed: false,
        permissions: DesktopPermissions(
          incoming: SessionPermissions.viewing,
          outgoing: SessionPermissions.viewing,
          deviceAuthorization: true,
        ),
      );
      final recommended = legacy.recommendedAccess();
      expect(recommended.approvalPolicy, ApprovalPolicy.passwordAccess);
      expect(recommended.fileAccessScope, FileAccessScope.fullSystem);
      expect(recommended.shareRoot, legacy.shareRoot);
      expect(recommended.downloadRoot, legacy.downloadRoot);
      expect(recommended.port, legacy.port);
      expect(recommended.idReceiveDisabled, isTrue);
      expect(recommended.lanAllowed, isFalse);
      expect(recommended.permissions.outgoing, legacy.permissions.outgoing);
      expect(recommended.permissions.deviceAuthorization, isTrue);
      expect(recommended.permissions.allowFileChanges, isFalse);
      expect(recommended.allowShell, isFalse);
      expect(recommended.accessNotice, contains('上传文件'));
      expect(recommended.accessNotice, isNot(contains('删除')));
    },
  );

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

  testWidgets('sharing distinguishes approval and trusted-only admission', (
    tester,
  ) async {
    final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
      ..settings = const DesktopSettings(
        approvalPolicy: ApprovalPolicy.manual,
        fileAccessScope: FileAccessScope.askEachTime,
      )
      ..loading = false;
    addTearDown(host.dispose);
    await tester.binding.setSurfaceSize(const Size(1040, 770));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(_settings(host));
    await tester.tap(find.byKey(const ValueKey('settings-category-security')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<NdSectionCard>(find.byType(NdSectionCard))
          .map((card) => card.title),
      ['验证与接入审批', '本机被控权限', '隐私与锁屏', '屏幕共享', '文件传输'],
    );
    expect(find.widgetWithText(NdButton, '使用推荐设置'), findsOneWidget);
    final approval = _card('验证与接入审批');
    expect(
      find.descendant(of: approval, matching: find.text('管理可信设备')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: approval, matching: find.text('设置临时密码')),
      findsOneWidget,
    );
    expect(_switch('允许接收文件'), findsOneWidget);
    expect(find.text('远程文件管理'), findsOneWidget);
    expect(find.textContaining('每次询问 · 可申请访问本机可用目录'), findsOneWidget);
    expect(tester.widget<NdSwitch>(_switch('远程文件管理')).value, isTrue);
    expect(find.text('被控端文件共享目录'), findsNothing);
    expect(find.text('文件访问范围'), findsNothing);
    expect(find.text('申请系统录屏与辅助功能权限'), findsNothing);
    for (final removed in [
      '主控与被控权限',
      '使用本机设备授权',
      '默认请求权限',
      '允许的权限上限',
      '查看和复制诊断',
      '清除本机会话记录',
      '取消待生效的设置',
    ]) {
      expect(find.text(removed), findsNothing);
    }
    final refresh = _iconButton('刷新显示器列表');
    expect(tester.widget<NdIconButton>(refresh).glyph, NdGlyph.refresh);
    expect(tester.widget<NdIconButton>(refresh).onPressed, isNotNull);
    final selector = find.byWidgetPredicate(
      (widget) =>
          widget is NdSelect<ApprovalPolicy> &&
          widget.value == ApprovalPolicy.manual,
    );
    expect(selector, findsOneWidget);
    await tester.ensureVisible(selector);
    await tester.tap(selector);
    await tester.pumpAndSettle();
    expect(find.text(ApprovalPolicy.trustedDevices.label), findsWidgets);
    expect(find.text(ApprovalPolicy.trustedOnly.label), findsWidgets);
    expect(find.text(ApprovalPolicy.passwordAccess.label), findsWidgets);
    expect(find.text(ApprovalPolicy.password.label), findsNothing);
    expect(_switch('密码验证后直接传文件'), findsNothing);
    await tester.tap(find.text(ApprovalPolicy.manual.label).last);
    await tester.pumpAndSettle();
    expect(find.text(ApprovalPolicy.manual.description), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'password file consent can change without resetting the receiver',
    (tester) async {
      const legacy = DesktopSettings(
        approvalPolicy: ApprovalPolicy.password,
        fileAccessScope: FileAccessScope.shareRoot,
        shareRoot: '/Users/shared',
        downloadRoot: '/Users/inbox',
        permissions: DesktopPermissions(
          outgoing: SessionPermissions.viewing,
          incoming: SessionPermissions(control: true, capabilities: 4 | 128),
        ),
      );
      final host = HostController(MenuDesktopFixture(), defaultDirectory: '')
        ..settings = legacy
        ..loading = false;
      addTearDown(host.dispose);
      final changes = <DesktopSettings>[];
      await tester.binding.setSurfaceSize(const Size(1040, 770));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_settings(host, changes: changes));
      await _tap(
        tester,
        find.byKey(const ValueKey('settings-category-security')),
      );
      expect(find.text(legacy.accessNotice), findsOneWidget);
      final select = find.byWidgetPredicate(
        (w) => w is NdSelect<ApprovalPolicy>,
      );
      await _tap(tester, select);
      await _tap(tester, find.text(ApprovalPolicy.passwordAccess.label).last);
      expect(
        changes,
        isEmpty,
        reason: 'Selecting the same desktop mode must not grant files.',
      );
      final direct = _switch('密码验证后直接传文件');
      expect(tester.widget<NdSwitch>(direct).value, isFalse);
      await _tap(tester, direct);
      expect(changes.single.toJson(), {
        ...legacy.toJson(),
        'approval_policy': 'password_access',
      });
      expect(tester.widget<NdSwitch>(direct).value, isTrue);
      expect(find.textContaining('下载文件'), findsWidgets);
      expect(host.settings.accessNotice, isNot(contains('上传文件')));
      await _tap(tester, direct);
      expect(changes.last.toJson(), legacy.toJson());
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('direct transfers respect explicit folder confirmation', (
    tester,
  ) async {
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
    expect(tester.widget<NdSwitch>(_switch('密码验证后直接传文件')).value, isTrue);
    expect(find.textContaining('双栏仍需确认'), findsOneWidget);
    await _tap(tester, _switch('允许文件传输'));
    expect(_switch('密码验证后直接传文件'), findsNothing);
    expect(host.settings.fileAccessScope, FileAccessScope.askEachTime);
    expect(tester.takeException(), isNull);
  });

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
      expect(find.text('邻窗 Twinsill 目录可达，协议版本兼容。'), findsOneWidget);

      await _tap(tester, find.widgetWithText(NdButton, '编辑地址'));
      expect(
        tester.widget<TextField>(server).controller!.text,
        'http://127.0.0.1',
      );
      expect(tester.widget<TextField>(port).controller!.text, '8443');
      await tester.enterText(port, '9443');
      await _tap(tester, confirm);
      expect(changes, hasLength(3));
      expect(changes.last.useSelfHosted, isTrue);
      expect(find.text('http://127.0.0.1:9443'), findsOneWidget);
      expect(find.text('邻窗 Twinsill 目录可达，协议版本兼容。'), findsNothing);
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
}) {
  var category = SettingsCategory.network;
  return MaterialApp(
    home: Scaffold(
      body: StatefulBuilder(
        builder: (_, setState) => SettingsPage(
          category: category,
          onCategory: (value) => setState(() => category = value),
          host: host,
          preferences: const WorkspacePreferences(),
          saving: false,
          suggestedDirectory: suggestedDirectory,
          onSave: (_) async {},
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

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] == 'directory_health') {
      checkedOrigins.add(request['origin'] as String);
      return 'ready';
    }
    return super.local(request);
  }
}
