import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/lan/session_screen.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/session/cascading_menu.dart';
import 'package:twinsill_desktop/session/floating_control_menu.dart';
import 'package:twinsill_desktop/session/session_control_bar.dart';
import 'package:twinsill_desktop/session/session_display_menu.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

import '../test_support/session_menu_fixture.dart';

const _channel = MethodChannel('dev.nexdesk/session_window');
final _ball = find.byTooltip('独立窗口悬浮控制菜单');
final _rootPanel = find.ancestor(
  of: find.text('结束远控'),
  matching: find.byKey(const ValueKey('nd-menu-panel')),
);

Finder _branch(String label) => find.byWidgetPredicate(
  (widget) => widget is NdSubmenu && widget.label == label,
);

Future<void> _open(
  WidgetTester tester,
  MenuDesktopFixture native, {
  Size size = const Size(1150, 780),
  WorkspacePreferences preferences = const WorkspacePreferences(),
  bool fromWall = false,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: nexdeskTheme(Brightness.light),
      home: LanSessionScreen(
        native: native,
        launch: SessionWindowLaunch(
          viewer: 7,
          address: '123456789',
          port: 0,
          origin: 'https://example.test',
          settings: const DesktopSettings(),
          saved: false,
          identity: 'local-fixture-identity',
          preferences: preferences,
          fromWall: fromWall,
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 110));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _openImeMenu(WidgetTester tester) async {
  await _tap(tester, _ball);
  await _tap(tester, _branch('控制'));
  await _tap(tester, _branch('输入法模式'));
}

void main() {
  testWidgets('pausing releases input and resuming checks the live grant', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    final granted = native.info;
    await _open(tester, native);
    RemoteSurface surface() =>
        tester.widget<RemoteSurface>(find.byType(RemoteSurface));
    Future<void> controlMenu() async {
      await _tap(tester, _ball);
      await _tap(tester, _branch('控制'));
    }

    expect(surface().canInput, isTrue);
    await controlMenu();
    native.actions.clear();
    await _tap(tester, find.text('暂停操作'));
    expect(
      native.actions.any((e) => e.action == DesktopAction.release),
      isTrue,
    );
    expect(surface().canInput, isFalse);
    expect(surface().send(7, DesktopAction.key, code: 4, down: true), isFalse);
    expect(native.actions.where((e) => e.action == DesktopAction.key), isEmpty);
    await controlMenu();
    await _tap(tester, find.text('恢复操作'));
    expect(surface().canInput, isTrue);
    await controlMenu();
    await _tap(tester, find.text('暂停操作'));
    await controlMenu();
    // Revoke behind an already open menu, before the next status tick.
    native.info = const DesktopInfo(canRequestControl: true);
    await _tap(tester, find.text('恢复操作'));
    expect(surface().canInput, isFalse);
    await controlMenu();
    expect(find.text('申请控制'), findsOneWidget);
    expect(find.text('恢复操作'), findsNothing);
    native.info = granted;
    await tester.pump(const Duration(milliseconds: 120));
    expect(surface().canInput, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('media interruption releases keys and prevents new input', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    await _open(tester, native);
    native.actions.clear();
    native.info = const DesktopInfo(
      canInput: true,
      generation: 1,
      mediaInterrupted: true,
    );
    await tester.pump(const Duration(milliseconds: 120));
    expect(
      native.actions.any((e) => e.action == DesktopAction.release),
      isTrue,
    );
    expect(
      tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
      isFalse,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final (os, modifier) in [('macOS', 0x700e0), ('Windows', 0x700e3)]) {
    testWidgets(
      'switch input source sends raw $os keys and releases in reverse order',
      (tester) async {
        final native = MenuDesktopFixture(control: true);
        native.info = DesktopInfo(
          canInput: true,
          selected: 'first',
          generation: 1,
          displays: native.info.displays,
          sourceWidth: 1920,
          sourceHeight: 1080,
          remoteOs: os,
        );
        await _open(tester, native);
        await _openImeMenu(tester);
        await _tap(tester, find.text('切换远端输入法'));
        expect(
          native.actions
              .where((item) => item.action == DesktopAction.key)
              .map((item) => (item.code, item.down)),
          [
            (modifier, true),
            (0x7002c, true),
            (0x7002c, false),
            (modifier, false),
          ],
        );
      },
    );
  }

  testWidgets(
    'legacy clipboard menu keeps manual actions without starting a watcher',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant |= CollaborationCapability.clipboard.bit;
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('控制'));
      await _tap(tester, _branch('同步剪贴板'));
      NdMenuItem item(String label) =>
          tester.widget<NdMenuItem>(find.widgetWithText(NdMenuItem, label));
      expect(item('自动同步文本').onPressed, isNull);
      expect(item('发送本机剪贴板文本').onPressed, isNotNull);
      expect(item('取回远端剪贴板文本').onPressed, isNotNull);
      expect(native.collaboration.calls, isNot(contains('clipboard_probe')));
    },
  );

  testWidgets(
    'standalone verification releases controls and respects close confirmation',
    (tester) async {
      Future<void> command(String method, [Object? data]) =>
          tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            _channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, data),
            ),
            (_) {},
          );
      const prompt = {'target': '工作站', 'fingerprint': '01-02'};
      final native = MenuDesktopFixture(control: true);
      await _open(tester, native);
      await _tap(tester, _ball);
      expect(_rootPanel, findsOneWidget);
      native.actions.clear();
      final pending = command('connectionPrompt', prompt);
      await tester.pumpAndSettle();
      expect(_rootPanel, findsNothing);
      expect(find.text('核对设备指纹'), findsOneWidget);
      expect(
        native.actions.any(
          (a) => a.viewer == 7 && a.action == DesktopAction.release,
        ),
        isTrue,
      );
      await _tap(tester, find.text('取消'));
      await pending;

      final closing = command('requestClose');
      await tester.pumpAndSettle();
      expect(find.text('继续会话'), findsOneWidget);
      final blocked = command('connectionPrompt', prompt);
      await tester.pumpAndSettle();
      expect(find.text('核对设备指纹'), findsNothing);
      await blocked;
      await _tap(tester, find.text('继续会话'));
      await closing;
    },
  );

  testWidgets(
    'IME settings follow the workspace until overridden in this session',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant |= CollaborationCapability.text.bit;
      await _open(tester, native);
      final surface = find.byType(RemoteSurface);
      RemoteImeMode mode() => tester.widget<RemoteSurface>(surface).imeMode;
      Future<void> settings(String value, {bool unicode = true}) async {
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          _channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('imeSettings', {
              'remote_ime_mode': value,
              'unicode_input': unicode,
            }),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      expect(mode(), RemoteImeMode.remote);
      await settings('local');
      expect(mode(), RemoteImeMode.local);
      await settings('remote');
      expect(mode(), RemoteImeMode.remote);
      await _openImeMenu(tester);
      final remote = find.widgetWithText(NdMenuItem, '使用被控端输入法');
      final local = find.widgetWithText(NdMenuItem, '使用本机输入法直输');
      expect(tester.widget<NdMenuItem>(remote).selected, isTrue);
      expect(tester.widget<NdMenuItem>(local).onPressed, isNotNull);
      await _tap(tester, local);
      expect(mode(), RemoteImeMode.local);
      expect(tester.testTextInput.hasAnyClients, isTrue);
      tester.testTextInput.enterText('远程输入。');
      await tester.pump();
      expect(native.collaboration.textRequests, [(7, 1, '远程输入。')]);
      final phrase = '文' * 1365;
      tester.testTextInput.enterText('远程输入。$phrase𠀀。');
      await tester.pump();
      expect(native.collaboration.textRequests.skip(1), [
        (7, 1, phrase),
        (7, 1, '𠀀。'),
      ]);
      await settings('remote', unicode: false);
      expect(mode(), RemoteImeMode.remote);
      expect(tester.testTextInput.hasAnyClients, isFalse);
      await settings('remote');
      expect(mode(), RemoteImeMode.local);
      await _openImeMenu(tester);
      expect(tester.testTextInput.hasAnyClients, isFalse);
      expect(tester.widget<NdMenuItem>(local).selected, isTrue);
      await _tap(tester, remote);
      expect(mode(), RemoteImeMode.remote);
      expect(tester.testTextInput.hasAnyClients, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  for (final unicode in [true, false]) {
    final hint = unicode ? '远端不支持' : '未启用 Unicode';
    testWidgets('local IME falls back to physical keys when $hint', (
      tester,
    ) async {
      final native = MenuDesktopFixture(control: true);
      if (!unicode) {
        native.collaboration.grant |= CollaborationCapability.text.bit;
      }
      await _open(
        tester,
        native,
        preferences: WorkspacePreferences({
          'remote_ime_mode': 'local',
          'unicode_input': unicode,
        }),
      );
      final surface = tester.widget<RemoteSurface>(find.byType(RemoteSurface));
      expect(surface.imeMode, RemoteImeMode.remote);
      expect(surface.onCommitText, isNull);
      await _openImeMenu(tester);
      final local = tester.widget<NdMenuItem>(
        find.widgetWithText(NdMenuItem, '使用本机输入法直输'),
      );
      expect(local.onPressed, isNull);
      expect(local.selected, isFalse);
      expect(local.hint, hint);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'virtual display follows remote state and requires control and a driver',
    (tester) async {
      DesktopInfo snapshot({
        bool control = true,
        bool missing = false,
        String? active,
      }) => DesktopInfo.fromJson({
        'desktop': {
          'generation': 1,
          'can_input': control,
          'security': {
            'virtual_display_supported': !missing,
            'virtual_display_status': missing ? 'missing_driver' : 'VDD',
            'virtual_display_active': ?active,
          },
        },
      });
      final native = MenuDesktopFixture()..info = snapshot(missing: true);
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('安全'));
      await _tap(tester, find.text('隐私与安全详情'));
      final toggle = find.byKey(const ValueKey('session-virtual-display'));
      NdSwitch state() => tester.widget<NdSwitch>(toggle);
      expect(state().onChanged, isNull);
      expect(find.text('未检测到虚拟显示驱动'), findsOneWidget);
      expect(find.text('安装指南'), findsOneWidget);
      native.info = const DesktopInfo(
        canInput: true,
        remoteOs: 'Windows',
        virtualDisplaySupported: false,
        virtualDisplayStatus: 'unsupported',
      );
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().onChanged, isNull);
      expect(find.text('驱动不兼容、签名未验证或没有空闲输出'), findsOneWidget);
      expect(find.text('安装指南'), findsOneWidget);
      native.info = snapshot(control: false);
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().onChanged, isNull);
      native.info = snapshot();
      await tester.pump(const Duration(milliseconds: 160));
      await _tap(tester, toggle);
      final request = native.collaboration.virtualRequests.single;
      expect(request.$1, 'create_virtual_display');
      expect(
        request.$2.keys,
        unorderedEquals(['width', 'height', 'fps', 'scale_percent']),
      );
      for (final key in ['width', 'height']) {
        final dimension = request.$2[key] as int;
        expect(dimension, inInclusiveRange(640, 8192));
        expect(dimension.isEven, isTrue);
      }
      expect(state().value, isFalse);
      native.info = snapshot(active: 'display-2');
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().value, isTrue);
      expect(state().onChanged, isNotNull);
      native.info = snapshot(
        active: 'display-2',
        missing: true,
        control: false,
      );
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().onChanged, isNull);
      native.info = const DesktopInfo(
        generation: 1,
        canInput: true,
        virtualDisplayActive: 'display-2',
        virtualDisplaySupported: false,
        virtualDisplayStatus: 'denied',
      );
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().onChanged, isNull);
      native.info = snapshot(active: 'display-2', missing: true);
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().value, isTrue);
      expect(state().onChanged, isNotNull);
      expect(find.text('虚拟屏幕已开启，驱动状态待确认'), findsOneWidget);
      expect(find.text('安装指南'), findsNothing);
      await _tap(tester, toggle);
      expect(native.collaboration.virtualRequests, hasLength(2));
      expect(
        native.collaboration.virtualRequests.last.$1,
        'remove_virtual_display',
      );
      native.info = snapshot(missing: true);
      await tester.pump(const Duration(milliseconds: 160));
      expect(state().value, isFalse);
      expect(state().onChanged, isNull);
      expect(find.text('安装指南'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a virtual screen keeps its negotiated size when physical mode matching is enabled',
    (tester) async {
      final native = MenuDesktopFixture()
        ..info = const DesktopInfo(
          generation: 1,
          canInput: true,
          selected: 'virtual',
          virtualDisplaySupported: true,
          virtualDisplayActive: 'virtual',
          displays: [DisplayChoice('virtual', 'Virtual')],
        );
      await _open(
        tester,
        native,
        preferences: const WorkspacePreferences().withValue(
          'match_local_resolution',
          true,
        ),
      );
      expect(native.collaboration.calls, contains('modes'));
      expect(native.collaboration.calls, isNot(contains('apply')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final outcome in [
    'missing',
    'busy',
    'success',
    'lost control',
    'retry',
    'still busy',
  ]) {
    testWidgets('physical preset follows virtual startup: $outcome', (
      tester,
    ) async {
      final native = MenuDesktopFixture()
        ..info = const DesktopInfo(
          canInput: true,
          selected: 'first',
          generation: 1,
          virtualDisplayStatus: 'checking',
        );
      native.collaboration
        ..savedMode = fastMode
        ..failVirtual = outcome == 'busy'
        ..busyModes = outcome == 'retry'
            ? 1
            : outcome == 'still busy'
            ? 3
            : 0;
      await _open(
        tester,
        native,
        preferences: const WorkspacePreferences().withValue(
          WorkspacePreferences.autoVirtualDisplayKey,
          true,
        ),
      );
      expect(native.collaboration.calls, isNot(contains('apply')));
      final virtual = outcome == 'success' || outcome == 'busy';
      native.info = DesktopInfo(
        canInput: outcome != 'lost control',
        selected: 'first',
        generation: 1,
        virtualDisplayStatus: virtual ? 'VDD' : 'missing_driver',
        virtualDisplaySupported: virtual,
      );
      for (var tick = 0; tick < 16; tick++) {
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(native.collaboration.virtualRequests, hasLength(virtual ? 1 : 0));
      final applied = ['missing', 'busy', 'retry'].contains(outcome);
      expect(
        native.collaboration.calls.where((c) => c == 'apply'),
        hasLength(applied ? 1 : 0),
      );
      if (outcome == 'still busy' || outcome == 'retry') {
        expect(
          native.collaboration.calls.where((c) => c == 'modes'),
          hasLength(2),
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('automatic display requests wait for support and run once', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    await _open(
      tester,
      native,
      preferences: const WorkspacePreferences().withValue(
        WorkspacePreferences.autoVirtualDisplayKey,
        true,
      ),
    );
    expect(native.collaboration.virtualRequests, isEmpty);
    native.info = const DesktopInfo(
      canInput: true,
      virtualDisplaySupported: true,
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 160));
    }
    expect(
      native.collaboration.virtualRequests.single.$1,
      'create_virtual_display',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'privacy explanations follow the active grant without enabling disabled RPCs',
    (tester) async {
      DesktopInfo reported(Object? screen, Object? mute, {bool input = true}) =>
          DesktopInfo.fromJson({
            'desktop': {
              'generation': 1,
              'width': 1920,
              'height': 1080,
              'can_input': input,
              'security': {
                'privacy_capabilities': 0,
                'privacy_screen_reason': screen,
                'local_mute_reason': mute,
              },
            },
          });
      final native = MenuDesktopFixture()
        ..info = reported('denied_by_host', 'unsupported');
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('安全'));
      await _tap(tester, find.text('隐私与安全详情'));
      expect(find.text('被控端未在「连接设置」中允许远控端开启隐私屏。'), findsOneWidget);
      expect(find.text('被控端系统不支持本地静音。'), findsOneWidget);
      for (final (screen, mute, first, second) in [
        (
          'capture_unfiltered',
          'denied_by_host',
          '当前采集方式未启用窗口过滤，暂无法遮罩屏幕。',
          '被控端未在「连接设置」中允许远控端静音本机扬声器。',
        ),
        (
          'escaped_locally',
          'available',
          '被控端已通过快捷键退出隐私控制，本次会话已锁定。',
          '被控端未允许，或系统不支持本地静音。',
        ),
        (null, 'future_reason', '被控端未允许，或当前采集方式无法排除遮罩。', '被控端未允许，或系统不支持本地静音。'),
      ]) {
        native.info = reported(screen, mute);
        await tester.pump(const Duration(milliseconds: 180));
        expect(find.text(first), findsOneWidget);
        expect(find.text(second), findsOneWidget);
        for (final key in ['privacy_screen', 'local_mute']) {
          expect(
            tester
                .widget<NdSwitch>(find.byKey(ValueKey('session-$key')))
                .onChanged,
            isNull,
          );
        }
      }
      native.info = reported('denied_by_host', 'escaped_locally', input: false);
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.text('需要已启用的键鼠控制权限。'), findsNWidgets(3));
      expect(find.textContaining('本次会话已锁定'), findsNothing);
      expect(native.collaboration.privacyRequests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'privacy switches require both host capabilities and control, and follow host state',
    (tester) async {
      DesktopInfo snapshot(int bits, int active, {bool control = true}) =>
          DesktopInfo.fromJson({
            'desktop': {
              'generation': 1,
              'width': 1920,
              'height': 1080,
              'can_input': control,
              'security': {
                'privacy_capabilities': bits,
                'privacy_active': active,
              },
            },
          });
      final native = MenuDesktopFixture()..info = snapshot(5, 0);
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('安全'));
      await _tap(tester, find.text('隐私与安全详情'));
      Finder toggle(String key) => find.byKey(ValueKey('session-$key'));
      NdSwitch state(String key) => tester.widget<NdSwitch>(toggle(key));
      expect(state('block_local_input').onChanged, isNull);
      await _tap(tester, toggle('privacy_screen'));
      expect(native.collaboration.privacyRequests, [
        (7, 'privacy_screen', true),
      ]);
      // An RPC reply alone must never turn the indicator on.
      expect(state('privacy_screen').value, isFalse);
      native.info = snapshot(5, 5);
      await tester.pump(const Duration(milliseconds: 160));
      expect(state('privacy_screen').value, isTrue);
      expect(state('local_mute').value, isTrue);
      await _tap(tester, toggle('local_mute'));
      expect(native.collaboration.privacyRequests.last, (
        7,
        'local_mute',
        false,
      ));
      native.info = snapshot(0, 0);
      await tester.pump(const Duration(milliseconds: 160));
      expect(state('privacy_screen').value, isFalse);
      expect(state('privacy_screen').onChanged, isNull);
      native.info = snapshot(5, 0, control: false);
      await tester.pump(const Duration(milliseconds: 160));
      expect(state('local_mute').onChanged, isNull);
      expect(native.collaboration.privacyRequests, hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('the floating controls open nonmodal diagnostics and security', (
    tester,
  ) async {
    final native = MenuDesktopFixture(
      control: true,
      sessionSecuritySupported: true,
      collaboration: MenuCollaborationFixture(systemDetails: true),
    );
    await _open(tester, native);
    await _tap(tester, _ball);
    await _tap(tester, _branch('安全'));
    await _tap(tester, find.widgetWithText(NdMenuItem, '网络诊断'));
    expect(find.text('网络诊断'), findsOneWidget);
    expect(find.byType(NdModal), findsNothing);
    expect(find.text('结束远控'), findsNothing);
    await _tap(tester, find.text('展开'));
    expect(find.text('连接详情'), findsOneWidget);
    expect(find.text('系统性能'), findsOneWidget);
    expect(find.text('画面呈现'), findsOneWidget);
    expect(find.text('编码模式'), findsOneWidget);
    expect(find.text('DXGI Desktop Duplication'), findsOneWidget);
    expect(find.text('HDR'), findsOneWidget);
    expect(find.text('分辨率&缩放'), findsOneWidget);
    expect(
      find.text('Apple M2 (本地) /\nNVIDIA GeForce RTX 3060 (远端)'),
      findsOneWidget,
    );
    expect(
      tester.getCenter(find.text('收起')).dy,
      closeTo(tester.getCenter(find.text('网络延时')).dy, .01),
    );
    await _tap(tester, find.text('收起'));
    expect(find.text('系统性能'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    expect(
      native.actions
          .where((event) => event.action == DesktopAction.key)
          .map((event) => event.down),
      [true, false],
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    expect(native.actions.last.code, PhysicalKeyboardKey.shiftLeft.usbHidUsage);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(native.actions.last.action, DesktopAction.release);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(find.text('网络诊断'), findsNothing);
    await _tap(tester, _ball);
    await _tap(tester, _branch('安全'));
    await _tap(tester, find.text('隐私与安全详情'));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    expect(find.text('隐私与安全'), findsOneWidget);
    expect(find.text('计划支持'), findsOneWidget);
    for (final feature in PrivacyFeature.values) {
      final toggle = tester.widget<NdSwitch>(
        find.byWidgetPredicate(
          (w) => w is NdSwitch && w.label == feature.label,
        ),
      );
      expect(toggle.onChanged, isNull);
      expect(toggle.value, isFalse);
    }
    expect(native.collaboration.privacyRequests, isEmpty);
    expect(
      tester
          .widget<NdSwitch>(
            find.byKey(const ValueKey('session-virtual-display')),
          )
          .onChanged,
      isNull,
    );
    for (final label in ['关闭被控显示器']) {
      expect(find.text(label), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is NdSwitch && w.label == label),
        findsNothing,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is Tooltip && w.message?.startsWith('$label · 计划支持') == true,
        ),
        findsOneWidget,
      );
    }
    expect(find.text('仅显示设备名称，无法在此开启外设。'), findsOneWidget);
    expect(find.text('被控外接设备详情'), findsOneWidget);
    for (final label in ['扬声器', '麦克风', '摄像头']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('Fixture Speakers'), findsOneWidget);
    expect(find.text('Fixture Camera'), findsOneWidget);
    expect(find.text('未找到设备'), findsOneWidget);
    expect(find.text('数位板'), findsNothing);
    expect(find.text('游戏手柄'), findsNothing);
    expect(find.text('当前会话授权'), findsOneWidget);
    expect(find.byType(NdModal), findsNothing);
    expect(
      native.actions
          .where((event) => event.action == DesktopAction.key)
          .map((event) => (event.code, event.down)),
      [
        (PhysicalKeyboardKey.keyA.usbHidUsage, true),
        (PhysicalKeyboardKey.keyA.usbHidUsage, false),
        (PhysicalKeyboardKey.shiftLeft.usbHidUsage, true),
        (PhysicalKeyboardKey.keyB.usbHidUsage, true),
        (PhysicalKeyboardKey.keyB.usbHidUsage, false),
      ],
    );
    final lock = find.byKey(const ValueKey('session-lock-on-disconnect'));
    final pending = native.collaboration.pendingLock = Completer<void>();
    expect(tester.widget<NdSwitch>(lock).value, isFalse);
    await _tap(tester, lock);
    expect(native.collaboration.lockRequests, [(7, true, false)]);
    expect(tester.widget<NdSwitch>(lock).value, isFalse);
    expect(tester.widget<NdSwitch>(lock).onChanged, isNull);
    pending.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<NdSwitch>(lock).value, isTrue);
    expect(native.collaboration.deviceProbes, 1);

    await _tap(tester, find.byTooltip('关闭隐私与安全'));
    await _tap(tester, _ball);
    await _tap(tester, _branch('安全'));
    final lockItem = find.widgetWithText(NdMenuItem, '远控结束后自动锁定被控屏幕');
    expect(tester.widget<NdMenuItem>(lockItem).toggle, isTrue);
    await _tap(tester, lockItem);
    expect(native.collaboration.lockRequests.last, (7, false, false));
    expect(tester.widget<NdMenuItem>(lockItem).toggle, isFalse);
    await _tap(tester, find.text('隐私与安全详情'));
    expect(tester.widget<NdSwitch>(lock).value, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('independent window always uses the eight-entry floating menu', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    await _open(
      tester,
      native,
      fromWall: true,
      preferences: const WorkspacePreferences({
        WorkspacePreferences.sessionWindowChromeKey: 'top_bar',
      }),
    );
    expect(find.byType(SessionControlBar), findsNothing);
    expect(_ball, findsOneWidget);
    final surface = tester.element(find.byType(RemoteSurface));
    await _tap(tester, _ball);
    final root = tester.widget<NdMenu>(
      find.descendant(
        of: find.byType(FloatingControlMenu),
        matching: find.byType(NdMenu),
      ),
    );
    expect(
      root.items
          .map(
            (item) => switch (item) {
              NdSubmenu() => item.label,
              NdMenuItem() => item.label,
              _ => null,
            },
          )
          .whereType<String>(),
      ['安全', '控制', '显示', '文件传输', '远程终端', '复制被控信息', '在屏幕墙中显示', '结束远控'],
    );
    for (final tooltip in ['切换显示器 · 1/2', '音量与静音', '最小化窗口', '切换全屏']) {
      expect(find.byTooltip(tooltip), findsOneWidget);
    }
    expect(find.text('显示顶部控制栏'), findsNothing);
    expect(find.text('连接与媒体统计'), findsNothing);
    await _tap(tester, _ball);
    expect(tester.element(find.byType(RemoteSurface)), same(surface));
    expect(native.preview.attached, [7]);
    expect(native.preview.stopped, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'fullscreen keeps the floating menu and diagnostics above the full surface',
    (tester) async {
      final native = MenuDesktopFixture();
      await _open(tester, native);
      expect(find.byType(SessionControlBar), findsNothing);
      final windowed = tester.getRect(find.byType(RemoteSurface));
      await _tap(tester, _ball);
      await _tap(tester, find.byTooltip('切换全屏'));
      expect(find.byType(SessionControlBar), findsNothing);
      expect(_ball, findsOneWidget);
      final fullscreen = tester.getRect(find.byType(RemoteSurface));
      expect(fullscreen, windowed);
      await _tap(tester, _ball);
      await _tap(tester, _branch('安全'));
      await _tap(tester, find.widgetWithText(NdMenuItem, '网络诊断'));
      expect(
        find.byKey(const ValueKey('session-diagnostics-card')),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await _tap(tester, _ball);
      await _tap(tester, find.byTooltip('退出全屏'));
      expect(find.byType(SessionControlBar), findsNothing);
      expect(_ball, findsOneWidget);
      expect(tester.getRect(find.byType(RemoteSurface)), windowed);
      expect(native.preview.fullscreen, [true, false]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final fullscreen in [false, true]) {
    testWidgets('pinning preserves video and fullscreen=$fullscreen', (
      tester,
    ) async {
      final native = MenuDesktopFixture(control: true);
      final calls = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call);
        if (call.method == 'pinToWall') {
          expect(native.preview.stopped, isEmpty);
          expect(native.actions.last.action, DesktopAction.release);
          if (fullscreen) {
            expect(native.preview.fullscreen, [true]);
          }
          return true;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      await _open(
        tester,
        native,
        fromWall: true,
        preferences: WorkspacePreferences({'fullscreen': fullscreen}),
      );
      await _tap(tester, _ball);
      await _tap(tester, find.text('在屏幕墙中显示'));
      expect(
        calls.singleWhere((call) => call.method == 'pinToWall').arguments,
        7,
      );
      expect(calls.where((call) => call.method == 'close'), isEmpty);
      expect(native.preview.detached, isEmpty);
      expect(native.preview.stopped, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(native.preview.released, [7]);
    });
  }

  testWidgets(
    'remote power locks directly and confirms restart and shutdown separately',
    (tester) async {
      final native = MenuDesktopFixture(
        control: true,
        powerActionsSupported: true,
      );
      await _open(tester, native);
      Future<void> choose(String label) async {
        await _tap(tester, _ball);
        await _tap(tester, _branch('控制'));
        await _tap(tester, find.widgetWithText(NdMenuItem, label));
      }

      await choose('锁定计算机');
      expect(native.collaboration.powerRequests, [(7, 'lock')]);
      expect(find.byType(NdModal), findsNothing);
      expect(find.text('已向远端发送锁屏指令'), findsOneWidget);

      for (final (label, verb, action) in [
        ('重启计算机', '重启', 'restart'),
        ('关闭计算机', '关机', 'shutdown'),
      ]) {
        final count = native.collaboration.powerRequests.length;
        await choose(label);
        expect(find.text('$label？'), findsOneWidget);
        expect(find.textContaining('123 456 789'), findsOneWidget);
        expect(find.textContaining('未保存的工作可能会丢失'), findsOneWidget);
        final confirm = find.widgetWithText(NdButton, '确认$verb');
        expect(
          tester.widget<NdButton>(confirm).variant,
          NdButtonVariant.danger,
        );
        expect(native.collaboration.powerRequests, hasLength(count));
        await _tap(tester, find.widgetWithText(NdButton, '取消'));
        expect(native.collaboration.powerRequests, hasLength(count));
        await choose(label);
        await _tap(tester, confirm);
        expect(native.collaboration.powerRequests, hasLength(count + 1));
        expect(native.collaboration.powerRequests.last, (7, action));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('remote power is unavailable to view-only and legacy peers', (
    tester,
  ) async {
    final native = MenuDesktopFixture(
      powerActionsSupported: true,
      sessionSecuritySupported: true,
    );
    await _open(tester, native);
    await _tap(tester, _ball);
    await _tap(tester, _branch('安全'));
    expect(
      tester
          .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '远控结束后自动锁定被控屏幕'))
          .onPressed,
      isNull,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _tap(tester, _branch('控制'));
    expect(find.widgetWithText(NdMenuItem, '申请控制'), findsOneWidget);
    expect(find.text('切换为只读'), findsNothing);
    for (final label in ['锁定计算机', '重启计算机', '关闭计算机']) {
      expect(
        tester
            .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, label))
            .onPressed,
        isNull,
      );
    }
    expect(native.collaboration.powerRequests, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());

    final older = MenuDesktopFixture(control: true);
    await _open(tester, older);
    await _tap(tester, _ball);
    await _tap(tester, _branch('控制'));
    await _tap(tester, find.widgetWithText(NdMenuItem, '锁定计算机'));
    expect(find.text('被控端版本不支持此操作。'), findsOneWidget);
    expect(older.collaboration.powerRequests, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'cursor scaling updates immediately and rolls back on save failure',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      final messenger = tester.binding.defaultBinaryMessenger;
      const key = WorkspacePreferences.scaleCursorKey;
      final writes = <bool>[];
      var saved = WorkspacePreferences.fromJson({key: true});
      var response = Completer<bool>();
      messenger.setMockMethodCallHandler(_channel, (call) async {
        final args = call.arguments as Map;
        if (args['key'] == key) {
          final value = args['value'] as bool;
          writes.add(value);
          if (!await response.future) return null;
          saved = WorkspacePreferences.fromJson(
            saved.withValue(key, value).toJson(),
          );
        }
        return {key: saved.scaleCursor};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      await _open(tester, native);
      final surface = find.byType(RemoteSurface);
      final element = tester.element(surface);
      bool scale() => tester.widget<RemoteSurface>(surface).scaleCursor;
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, _branch('高级设置'));
      final toggle = find.widgetWithText(NdMenuItem, '根据被控分辨率缩放鼠标大小');
      expect(scale(), isTrue);
      await _tap(tester, toggle);
      expect(scale(), isFalse);
      expect(saved.scaleCursor, isTrue);
      expect(tester.widget<NdMenuItem>(toggle).onPressed, isNull);
      response.complete(false);
      await tester.pumpAndSettle();
      expect(scale(), isTrue);
      expect(find.text('显示偏好未保存，请稍后重试。'), findsOneWidget);

      response = Completer<bool>();
      await _tap(tester, toggle);
      expect(scale(), isFalse);
      response.complete(true);
      await tester.pumpAndSettle();
      expect(saved.scaleCursor, isFalse);
      expect(writes, [false, false]);
      expect(tester.element(surface), same(element));
      expect(native.preview.attached, [7]);
      expect(native.preview.stopped, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a rejected pin shortcut keeps keyboard control', (tester) async {
    final native = MenuDesktopFixture(control: true);
    final messenger = tester.binding.defaultBinaryMessenger;
    final attempts = <Object?>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'pinToWall') attempts.add(call.arguments);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    await _open(tester, native, fromWall: true);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(attempts, [7]);
    expect(native.preview.stopped, isEmpty);
    expect(
      tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
      isTrue,
    );
    expect(find.text('未能在屏幕墙中显示，当前远控不受影响。'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(native.preview.stopped, [7]);
  });

  testWidgets('floating controls keep system combinations and masked info', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _open(tester, native);
    await _tap(tester, _ball);
    await _tap(tester, _branch('控制'));
    for (final label in ['Alt + Tab', 'Ctrl + Esc', 'Command / Win + Tab']) {
      expect(
        tester
            .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, label))
            .onPressed,
        isNotNull,
      );
    }
    await _tap(tester, find.text('Alt + Tab'));
    expect(
      native.actions
          .where((e) => e.action == DesktopAction.key)
          .map((e) => e.down),
      [true, true, false, false],
    );
    await _tap(tester, _ball);
    await _tap(tester, find.text('复制被控信息'));
    expect(copied, contains('123 *** 789'));
    expect(copied, isNot(contains('123456789')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'true color defaults follow the preset and serializes a manual override',
    () {
      expect(SessionQualityPreset.automatic.at(60).wantsChroma444, isTrue);
      expect(SessionQualityPreset.smooth.at(60).wantsChroma444, isFalse);
      final disabled = SessionQualityPreset.high
          .at(60)
          .withCaps(chroma444: false);
      expect(disabled.toJson()['chroma_444'], isFalse);
      expect(
        VideoQuality.fromJson(disabled.toJson()).matches(disabled),
        isTrue,
      );
    },
  );

  testWidgets('true color policy and the 1:1 shortcut use separate controls', (
    tester,
  ) async {
    final native = MenuDesktopFixture()
      ..info = const DesktopInfo(
        transportEngine: 'native-udp-v1',
        chroma444: true,
        chroma444Available: true,
      );
    await _open(tester, native);
    await _tap(tester, _ball);
    await _tap(tester, _branch('显示'));
    await _tap(tester, find.text('真彩 4:4:4'));
    expect(native.collaboration.qualities.last.chroma444, isFalse);
    final calls = native.collaboration.qualityCalls;
    final shortcut = find.text('原始比例 (1:1)');
    final displayMenu = find.byType(SessionDisplayMenu);
    final menu = tester.element(displayMenu);
    final measurements = tester
        .widget<SessionDisplayMenu>(displayMenu)
        .session
        .measurements;
    measurements.latest = null;
    menu.markNeedsBuild();
    await tester.pump();
    final scaleMenu = _branch('画面窗口适配');
    await _tap(tester, scaleMenu);
    final options = tester
        .widget<NdSubmenu>(scaleMenu)
        .items
        .cast<NdMenuItem>();
    expect(options.map((item) => item.label), ['原始比例 (1:1)', '自动适应窗口']);
    expect(options.map((item) => item.selected), [false, true]);
    await _tap(tester, shortcut);
    expect(
      tester.widget<RemoteSurface>(find.byType(RemoteSurface)).scale,
      SurfaceScale.original,
    );
    await _tap(tester, _ball);
    await _tap(tester, _branch('显示'));
    await _tap(tester, scaleMenu);
    await _tap(tester, find.widgetWithText(NdMenuItem, '自动适应窗口'));
    expect(
      tester.widget<RemoteSurface>(find.byType(RemoteSurface)).scale,
      SurfaceScale.fit,
    );
    expect(native.collaboration.qualityCalls, calls);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'floating volume applies a new level and mutes the remote sound',
    (tester) async {
      final native = MenuDesktopFixture();
      native.collaboration.grant |= CollaborationCapability.audio.bit;
      await _open(tester, native);
      final volume = find.byTooltip('音量与静音');
      await _tap(tester, _ball);
      await _tap(tester, volume);
      expect(find.text('远端音量'), findsOneWidget);
      final slider = tester.widget<NdSlider>(find.byType(NdSlider));
      slider.onChanged!(55);
      await tester.pumpAndSettle();
      await _tap(tester, find.widgetWithText(NdButton, '应用'));
      await _tap(tester, _ball);
      await _tap(tester, volume);
      expect(tester.widget<NdSlider>(find.byType(NdSlider)).value, 55);
      await _tap(tester, find.widgetWithText(NdButton, '静音'));
      await _tap(tester, _ball);
      expect(
        find.descendant(
          of: volume,
          matching: find.byWidgetPredicate(
            (widget) => widget is NdIcon && widget.glyph == NdGlyph.mute,
          ),
        ),
        findsOneWidget,
      );
      expect(
        native.collaboration.requests
            .where((r) => r['operation'] == 'volume')
            .map((r) => r['level']),
        [55, 0],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'render acceleration rebinds the texture and accepts a runtime fallback',
    (tester) async {
      final native = MenuDesktopFixture()
        ..info = const DesktopInfo(renderBackend: 'cpu');
      final messenger = tester.binding.defaultBinaryMessenger;
      final settings = <Object?>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'displayPreferences') {
          if ((call.arguments as Map).isNotEmpty) settings.add(call.arguments);
          return {'accelerated_rendering': true};
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, find.text('高级设置'));
      await _tap(tester, find.text('渲染加速'));
      expect(native.preview.acceleration, [true]);
      expect(settings, [
        {'key': 'accelerated_rendering', 'value': true},
      ]);
      final surface = find.byType(RemoteSurface);
      expect(tester.widget<RemoteSurface>(surface).texture, 8);
      native.preview.textureFallback?.call(9);
      await tester.pump();
      expect(tester.widget<RemoteSurface>(surface).texture, 9);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'the root menu clears the ball and every branch draws one chevron',
    (tester) async {
      await _open(tester, MenuDesktopFixture());
      final ball = tester.getRect(_ball);
      await _tap(tester, _ball);
      final panel = tester.getRect(_rootPanel);
      expect(panel.top - ball.bottom, closeTo(8, .01));
      expect(panel.left, closeTo(ball.left, .01));
      expect(panel.overlaps(ball), isFalse);

      Finder chevron(String label) => find.descendant(
        of: _branch(label),
        matching: find.byWidgetPredicate(
          (widget) => widget is NdIcon && widget.glyph == NdGlyph.chevronRight,
        ),
      );
      expect(chevron('控制'), findsOneWidget);
      await _tap(tester, _branch('显示'));
      final quality = _branch('画质调整');
      final value = find.descendant(of: quality, matching: find.text('自动'));
      expect(chevron('画质调整'), findsOneWidget);
      expect(
        tester.getTopLeft(chevron('画质调整')).dx - tester.getTopRight(value).dx,
        closeTo(4, .01),
      );
      expect(
        find.descendant(of: quality, matching: find.byType(Icon)),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'submenu flips left and stays open while crossing a neighboring row',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(920, 620));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topRight,
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: NdMenu(
                  anchor: (menu) => NdButton(
                    onPressed: menu.toggle,
                    child: const Text('菜单入口'),
                  ),
                  items: [
                    NdSubmenu('菜单分支', [
                      NdMenuItem('分支选项', onPressed: () {}),
                    ], width: 168),
                    NdMenuItem('相邻操作', onPressed: () {}),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await _tap(tester, find.text('菜单入口'));
      final panes = find.byKey(const ValueKey('nd-menu-panel'));
      final root = tester.getRect(panes);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(_branch('菜单分支')));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      final child = [
        for (var i = 0; i < panes.evaluate().length; i++)
          tester.getRect(panes.at(i)),
      ].singleWhere((rect) => rect.width == 168);
      expect(root.left - child.right, 6);
      expect(root.overlaps(child), isFalse);
      expect(child.left, greaterThanOrEqualTo(8));

      await mouse.moveTo(tester.getCenter(find.text('相邻操作')));
      await tester.pump(const Duration(milliseconds: 80));
      await mouse.moveTo(tester.getCenter(find.text('分支选项')));
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pumpAndSettle();
      expect(find.text('分支选项'), findsOneWidget);
      expect(find.byType(MenuAnchor), findsNothing);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'ball drags to the viewport edge, nested display menus open by hover and escape releases input',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      await _open(tester, native, size: const Size(570, 560));
      final surface = find.byType(RemoteSurface);
      final original = tester.getRect(surface);
      await tester.drag(_ball, const Offset(1000, 900));
      await tester.pumpAndSettle();
      final rect = tester.getRect(_ball);
      expect(rect.right, closeTo(570, 1));
      expect(rect.bottom, closeTo(560, 1));
      await _tap(tester, _ball);
      final panel = tester.getRect(_rootPanel);
      expect(rect.top - panel.bottom, closeTo(8, .01));
      expect(tester.getRect(surface), original);
      expect(tester.widget<RemoteSurface>(surface).canInput, isFalse);
      expect(find.text('被控本地外放'), findsNothing);
      expect(find.text('阶段 2'), findsNothing);
      expect(find.byType(SessionDisplayMenu), findsOneWidget);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getCenter(_branch('显示')));
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pumpAndSettle();
      expect(find.text('画质调整'), findsOneWidget);
      await mouse.moveTo(tester.getCenter(find.text('高级设置')));
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('带宽限制'));
      final choice = find.widgetWithText(NdMenuItem, '50 Mbps');
      await tester.ensureVisible(choice);
      expect(tester.getRect(choice).left, greaterThanOrEqualTo(0));
      expect(tester.getRect(choice).right, lessThanOrEqualTo(570));
      for (final label in ['50 Mbps', '固定帧率', '画质调整']) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text(label), findsNothing);
        expect(find.text('结束远控'), findsOneWidget);
        expect(tester.widget<RemoteSurface>(surface).canInput, isFalse);
      }
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('结束远控'), findsNothing);
      expect(native.actions.last.action, DesktopAction.release);
      // The user can return focus to the desktop before releasing Escape.
      tester.widget<RemoteSurface>(surface).focus.requestFocus();
      await tester.pump();
      expect(tester.widget<RemoteSurface>(surface).focus.hasFocus, isTrue);
      native.actions.clear();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      expect(
        native.actions.where((a) => a.action == DesktopAction.key),
        isEmpty,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(
        native.actions
            .where((a) => a.action == DesktopAction.key)
            .map((a) => a.down),
        [true, false],
      );
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a compact window scrolls the floating menu beside the space reserved for the ball',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _open(tester, MenuDesktopFixture(), size: const Size(450, 350));
      await tester.drag(_ball, const Offset(100, 125));
      await tester.pumpAndSettle();
      final ball = tester.getRect(_ball);
      await _tap(tester, _ball);
      final panel = tester.getRect(_rootPanel);
      expect(panel.width, 272);
      expect(panel.overlaps(ball), isFalse);
      expect(
        panel.top > ball.bottom
            ? panel.top - ball.bottom
            : ball.top - panel.bottom,
        closeTo(8, .01),
      );
      expect(find.text('隐私屏 & 虚拟屏'), findsNothing);
      final last = find.text('结束远控');
      await tester.ensureVisible(last);
      await tester.pumpAndSettle();
      expect(last.hitTestable(), findsOneWidget);
      expect(find.text('阶段 2'), findsNothing);
      await _tap(tester, _ball);
      expect(last, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'desktop without file grants can explicitly ask for an independent file viewer',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant = 51;
      final requests = <Object?>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'fileTransfer') {
          requests.add(call.arguments);
          throw PlatformException(
            code: 'file_connect',
            message: '对方已拒绝本次文件传输请求。',
          );
        }
        return call.method == 'displayPreferences' ? <String, Object?>{} : true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      await _open(tester, native);
      await _tap(tester, _ball);
      expect(requests, isEmpty);
      await _tap(tester, find.text('文件传输'));
      for (final item in ['申请本次传文件', '发送文件', '浏览对方文件']) {
        expect(find.text(item), findsNothing);
      }
      expect(requests, [
        [7, 7, []],
      ]);
      expect(find.text('对方已拒绝本次文件传输请求。'), findsOneWidget);
      expect(native.collaboration.grant, 51);
      expect(native.preview.stopped, isEmpty);
      expect(find.byType(RemoteSurface), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'floating controls honor grants, keep window commands local, and copy only masked metadata',
    (tester) async {
      final native = MenuDesktopFixture();
      native.collaboration.grant = 0;
      final messenger = tester.binding.defaultBinaryMessenger;
      final commands = <String>[];
      String? copied;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        commands.add(call.method);
        return call.method == 'displayPreferences' ? <String, Object?>{} : true;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(_channel, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      await _open(tester, native);
      await _tap(tester, _ball);
      expect(
        tester
            .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '文件传输'))
            .onPressed,
        isNull,
      );
      await _tap(tester, find.text('控制'));
      expect(
        tester
            .widget<NdMenuItem>(
              find.widgetWithText(NdMenuItem, '发送 Ctrl + Alt + Del'),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '输入文本'))
            .onPressed,
        isNull,
      );
      await tester.tapAt(const Offset(1000, 650));
      await tester.pumpAndSettle();
      expect(find.text('文件传输'), findsNothing);
      await _tap(tester, _ball);
      await _tap(tester, find.text('复制被控信息'));
      expect(copied, contains('123 *** 789'));
      expect(copied, isNot(contains('123456789')));
      expect(copied, isNot(contains('identity')));
      expect(copied, isNot(contains('example.test')));
      await _tap(tester, _ball);
      await _tap(tester, find.byTooltip('最小化窗口'));
      expect(commands, contains('minimize'));
      await _tap(tester, _ball);
      await _tap(tester, find.text('结束远控'));
      expect(find.text('断开远程连接？'), findsOneWidget);
      await _tap(tester, find.text('继续会话'));
      expect(find.byType(RemoteSurface), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'advanced preferences save individual fields, transport changes wait for ACK and scale stays local',
    (tester) async {
      final native = MenuDesktopFixture();
      final saved = <String, Object?>{'vsync': false};
      final changes = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        final args = call.arguments as Map;
        if (args['key'] case final String key) {
          changes.add(key);
          saved[key] = args['value'];
        }
        return saved;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, find.text('高级设置'));
      for (final label in ['渲染加速', '垂直同步', '硬解优先', '根据被控分辨率缩放鼠标大小']) {
        expect(find.text('$label · 阶段 2'), findsNothing);
      }
      expect(find.text('硬编优先'), findsNothing);
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.divisions, 30);
      slider.onChangeEnd!(240);
      await tester.pumpAndSettle();
      expect(saved['sharpness'], 240);
      expect(native.preview.sharpened, [240]);
      expect(changes, ['sharpness']);
      await _tap(tester, _ball);
      final sent = native.collaboration.qualityCalls;
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, find.text('画面窗口适配'));
      await _tap(tester, find.text('原始比例 (1:1)'));
      expect(
        tester.widget<RemoteSurface>(find.byType(RemoteSurface)).scale,
        SurfaceScale.original,
      );
      expect(native.collaboration.qualityCalls, sent);
      native.collaboration.pendingQuality = Completer();
      final ack = native.collaboration.pendingQuality!;
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, find.text('画质调整'));
      await _tap(tester, find.widgetWithText(NdMenuItem, '原画'));
      expect(native.collaboration.qualities.last.maxMbps, 48);
      expect(
        native.localCalls.last['preset'],
        isNot(containsPair('quality', containsPair('preset', 'clear'))),
      );
      ack.complete(
        const VideoQuality(profile: VideoProfile.clear, maxMbps: 48),
      );
      await tester.pumpAndSettle();
      expect(native.localCalls.last.toString(), contains('max_mbps: 48'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('fast refresh waits for the host to acknowledge the setting', (
    tester,
  ) async {
    final native = MenuDesktopFixture()
      ..info = DesktopInfo.fromJson({
        'desktop': {'hardware_encoding': true},
        'video_codec': 'video/H264',
        'route': 'direct',
        'decode_fps': 60,
        'rtt_ms': 12,
        'receive_kbps': 14200,
      });
    await _open(tester, native);
    await _tap(tester, _ball);
    await _tap(tester, _branch('显示'));
    final refresh = find.widgetWithText(NdMenuItem, '极速刷新模式');
    bool? enabled() => tester.widget<NdMenuItem>(refresh).toggle;
    expect(enabled(), false);
    final rejected = native.collaboration.pendingQuality = Completer();
    await _tap(tester, find.text('极速刷新模式'));
    expect(native.collaboration.qualities.last.lowLatency, isTrue);
    expect(enabled(), false);
    rejected.complete(const VideoQuality()); // Legacy host omits the new flag.
    await tester.pumpAndSettle();
    expect(enabled(), false);

    final confirmed = native.collaboration.pendingQuality = Completer();
    await _tap(tester, find.text('极速刷新模式'));
    expect(enabled(), false);
    confirmed.complete(native.collaboration.qualities.last);
    await tester.pumpAndSettle();
    expect(enabled(), true);
    expect(native.localCalls.last.toString(), contains('low_latency: true'));
    expect(find.text('媒体状态条'), findsNothing);
    expect(native.collaboration.calls, isNot(contains('diagnostics')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'sharpness holds the released value until save and restores the last confirmed value on failure',
    (tester) async {
      final native = MenuDesktopFixture();
      final messenger = tester.binding.defaultBinaryMessenger;
      final writes = <int>[];
      var reply = Completer<Map<String, Object?>?>();
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method != 'displayPreferences') return null;
        final args = call.arguments as Map;
        if (args['key'] != 'sharpness') return {'sharpness': 100};
        writes.add(args['value'] as int);
        return reply.future;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, find.text('高级设置'));
      Slider slider() => tester.widget<Slider>(find.byType(Slider));
      final heading = find.text('锐化强度');
      final caption = find.text('100% 保留原始边缘');
      expect(tester.getTopLeft(heading).dx, tester.getTopLeft(caption).dx);
      expect(
        tester.getTopLeft(heading).dx,
        tester.getTopLeft(find.byType(Slider)).dx,
      );
      expect(slider().semanticFormatterCallback!(240), '240%');
      Future<int> releaseAt(double fraction) async {
        final bounds = tester.getRect(find.byType(Slider));
        final drag = await tester.startGesture(bounds.center);
        await drag.moveTo(
          Offset(bounds.left + bounds.width * fraction, bounds.center.dy),
        );
        await tester.pump();
        final value = slider().value.toInt();
        await drag.up();
        await tester.pump(const Duration(milliseconds: 50));
        expect(slider().value, value);
        expect(find.text('$value%'), findsOneWidget);
        await tester.tapAt(bounds.center);
        await tester.pump(const Duration(milliseconds: 250));
        expect(slider().value, value);
        expect(native.preview.sharpened.last, value);
        return value;
      }

      final first = await releaseAt(.62);
      expect(first, greaterThan(100));
      reply.complete({'sharpness': first});
      await tester.pumpAndSettle();
      expect(slider().value, first);
      reply = Completer();
      final second = await releaseAt(.84);
      expect(second, greaterThan(first));
      reply.complete(null);
      await tester.pumpAndSettle();
      expect(slider().value, first);
      expect(slider().onChanged, isNotNull);
      expect(native.preview.sharpened, [first, second, first]);
      expect(writes, [first, second]);
      expect(find.text('显示偏好未保存，请稍后重试。'), findsOneWidget);
      reply = Completer();
      expect(await releaseAt(.84), second);
      reply.complete({'sharpness': second});
      await tester.pumpAndSettle();
      expect(slider().value, second);
      expect(writes, [first, second, second]);
      // A failed reply can arrive before the next widget build.
      reply = Completer()..complete(null);
      slider().onChanged!(80);
      slider().onChangeEnd!(80);
      await tester.pumpAndSettle();
      expect(slider().value, second);
      expect(native.preview.sharpened.last, second);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'an independent resolution trial verifies frame dimensions and rolls back on close',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      await _open(tester, native);
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      await _tap(tester, find.text('屏幕分辨率'));
      await _tap(tester, find.text('1920 × 1080'));
      expect(find.textContaining('秒后恢复'), findsOneWidget);
      expect(
        tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
        false,
      );
      final confirm = find.widgetWithText(NdButton, '保留');
      expect(tester.widget<NdButton>(confirm).onPressed, isNull);
      native.info = const DesktopInfo(
        selected: 'first',
        generation: 2,
        sourceWidth: 1280,
        sourceHeight: 720,
        canInput: true,
      );
      await tester.pump(const Duration(milliseconds: 110));
      expect(tester.widget<NdButton>(confirm).onPressed, isNull);
      native.info = const DesktopInfo(
        selected: 'first',
        generation: 3,
        sourceWidth: 1920,
        sourceHeight: 1080,
        canInput: true,
      );
      await tester.pump(const Duration(milliseconds: 110));
      expect(tester.widget<NdButton>(confirm).onPressed, isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(native.collaboration.rolledBack, [17]);
    },
  );

  testWidgets(
    'a delayed default cannot overtake a new choice and rejection stays retryable',
    (tester) async {
      final native = MenuDesktopFixture();
      final initial = native.collaboration.pendingQuality =
          Completer<VideoQuality>();
      await _open(tester, native);
      Future<void> preset(String label) async {
        await _tap(tester, _ball);
        await _tap(tester, _branch('显示'));
        await _tap(tester, find.text('画质调整'));
        await _tap(tester, find.widgetWithText(NdMenuItem, label));
      }

      await preset('超清');
      expect(native.collaboration.qualities.length, 1);
      await _tap(tester, _ball);
      await _tap(tester, _branch('显示'));
      expect(
        tester
            .widget<SessionDisplayMenu>(find.byType(SessionDisplayMenu))
            .session
            .changingQuality,
        isTrue,
      );
      await _tap(tester, find.text('画质调整'));
      expect(
        tester
            .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '高清'))
            .onPressed,
        isNull,
      );
      await _tap(tester, _ball);
      native.collaboration.qualityErrors.add('denied');
      initial.complete(const VideoQuality());
      await tester.pumpAndSettle();
      expect(native.collaboration.qualities.last.maxMbps, 24);
      expect(find.textContaining('被控端未确认画质'), findsOneWidget);
      expect(
        native.localCalls.where((r) => r['operation'] == 'save_session_preset'),
        isEmpty,
      );
      await preset('原画');
      expect(native.localCalls.last.toString(), contains('max_mbps: 48'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('macOS shadow lift changes only the texture presentation', (
    tester,
  ) async {
    final native = MenuDesktopFixture();
    await _open(tester, native);
    final sent = native.collaboration.qualityCalls;
    await _tap(tester, _ball);
    await _tap(tester, _branch('显示'));
    await _tap(tester, find.text('高级设置'));
    await _tap(tester, find.text('提亮暗部'));
    expect(
      tester.widget<RemoteSurface>(find.byType(RemoteSurface)).liftShadows,
      isTrue,
    );
    expect(native.collaboration.qualityCalls, sent);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
