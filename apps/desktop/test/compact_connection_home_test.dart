import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/main.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';
import 'package:twinsill_desktop/ui/workspace_sidebar.dart';

void main() {
  testWidgets('keeps the same flat navigation order in both sidebar widths', (
    tester,
  ) async {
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
      for (final (_, label, _) in items) '前往$label',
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
    await tester.enterText(field, 'Ab12Cd');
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
    return null;
  }
}
