import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/temporary_password_dialog.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/connection/directory_origin.dart';
import 'package:twinsill_desktop/connection/session_permissions.dart';
import 'package:twinsill_desktop/connection/transport_engine.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/connection/window_connection.dart';
import 'package:twinsill_desktop/lan/connect_dialog.dart';
import 'package:twinsill_desktop/lan/connection_approval_dialog.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/media_diagnostics.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_status.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

import '../test_support/session_menu_fixture.dart';

class _StartupPreview extends MenuPreviewFixture {
  _StartupPreview(this.status);
  final int status;

  @override
  PreviewState inspect(int id) => PreviewState(status: status);
}

class _StartupDesktop extends MenuDesktopFixture {
  _StartupDesktop(int status) : super(preview: _StartupPreview(status));

  @override
  int connectTarget(
    String address,
    int port,
    String? origin,
    ConnectionPassword password, {
    bool forceRelay = false,
    TransportEnginePreference? transportEngine,
    bool videoEnabled = true,
    List<(String, int?)> delivery = const [],
  }) => 7;
}

void main() {
  testWidgets('status 9 follows the authenticated native startup stages', (
    tester,
  ) async {
    final native = _StartupDesktop(9);
    final dialog = ConnectDialog(
      native: native,
      address: '127.0.0.1',
      port: 53980,
      origin: null,
      label: '测试设备',
      password: ConnectionPassword.request(
        permissions: const DesktopPermissions(),
        offersCollaboration: true,
      ),
      settings: const DesktopSettings(),
    );
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: dialog)));
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.textContaining('等待被控端授权'), findsOneWidget);
    for (final (stage, hint) in const [
      ('accepted', '已允许连接'),
      ('ice_selected', '启动视频通道'),
      ('first_frame_wait', '等待解码首帧'),
      ('first_frame_decoded', '首帧已解码'),
    ]) {
      native.info = DesktopInfo.fromJson({'native_startup_stage': stage});
      await tester.pump(const Duration(milliseconds: 110));
      expect(find.textContaining(hint), findsOneWidget);
      expect(find.textContaining('等待被控端授权'), findsNothing);
      expect(
        sessionProgress(9, nativeStage: stage, videoEnabled: false),
        isNot(contains('首帧')),
      );
    }
    expect(sessionProgress(9, nativeStage: 'unknown'), sessionProgress(9));
    expect(sessionProgress(11, nativeStage: 'accepted'), sessionProgress(11));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(native.preview.stopped, [7]);
  });

  test('candidate and ICE failures suggest checks for the actual route', () {
    for (final status in [27, 28, 29, 30, 32, 33]) {
      expect(sessionError(status, byId: true), contains('TURN'));
      final lan = sessionError(status, byId: false);
      expect(lan, contains('局域网'));
      expect(lan, isNot(contains('TURN')));
    }
  });

  test('first picture issues distinguish transport and decoder evidence', () {
    const issues = {
      'first_frame_no_packets': (34, '通过验证的数据包'),
      'first_frame_incomplete': (34, '完整视频帧'),
      'first_frame_rejected': (34, '格式不可用'),
      'first_frame_needs_keyframe': (34, '关键帧'),
      'first_frame_no_output': (34, '解出可用首帧'),
      'first_frame_decode_error': (34, '解码首帧时出错'),
      'first_frame_decoder_unavailable': (35, '解码器不可用'),
      'first_frame_closed': (35, '接收通道已关闭'),
      'first_frame_activation_failed': (35, '启动确认'),
    };
    for (final entry in issues.entries) {
      final (status, hint) = entry.value;
      final issue = sessionError(status, byId: true, nativeCode: entry.key);
      expect(issue, contains(hint));
      expect(issue, isNot(contains('WebRTC')));
    }
    for (final status in [34, 35]) {
      final generic = sessionError(status, byId: false);
      expect(generic, isNot(contains('WebRTC')));
      expect(
        sessionError(status, byId: false, nativeCode: 'private data'),
        generic,
      );
    }
    expect(
      sessionError(32, byId: false, nativeCode: 'first_frame_no_packets'),
      contains('ICE'),
    );
  });

  testWidgets('both connection flows read the diagnostic before stopping', (
    tester,
  ) async {
    final native = _StartupDesktop(34);
    native.info = DesktopInfo.fromJson({
      'native_diagnostic_code': 'first_frame_no_packets',
      'detail': 'private data',
    });
    final dialog = ConnectDialog(
      native: native,
      address: '127.0.0.1',
      port: 53980,
      origin: null,
      label: '测试设备',
      password: ConnectionPassword.request(
        permissions: const DesktopPermissions(),
        offersCollaboration: true,
      ),
      settings: const DesktopSettings(),
    );
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: dialog)));
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.textContaining('通过验证的数据包'), findsOneWidget);
    expect(find.textContaining('private data'), findsNothing);
    final source = WindowConnection(tab: 3, files: false, active: () => true);
    expect(await dialog.connectSilently(source), isNull);
    expect(source.error, contains('通过验证的数据包'));
    expect(native.preview.stopped, [7, 7]);
  });

  test('Native UDP auto selects an actual screen and never substitutes a pinned target', () {
    const native = DesktopSettings(
      transportEngine: TransportEnginePreference.nativeUdp,
    );
    const webRtc = DesktopSettings(
      transportEngine: TransportEnginePreference.webRtc,
    );
    const picker = HostSource('picker', '使用系统选屏窗口');
    const display = HostSource('screen:7', '显示器 1');
    expect(HostSource.resolve(native, const []), isEmpty);
    expect(HostSource.resolve(native, const [picker]), isEmpty);
    expect(HostSource.resolve(native, const [picker, display]), display.id);
    expect(
      HostSource.resolve(native.withLanListener(source: 'screen:8'), const [
        display,
        picker,
      ]),
      isEmpty,
    );
    expect(
      HostSource.resolve(native.withLanListener(source: picker.id), const [
        display,
        picker,
      ]),
      picker.id,
    );
    expect(HostSource.resolve(webRtc, const [picker]), picker.id);
    final pinned = webRtc.withLanListener(source: 'screen:8');
    expect(HostSource.resolve(pinned, const [display, picker]), isEmpty);
    expect(
      HostSource.resolve(pinned, const [
        display,
        HostSource('screen:8', '显示器 2'),
      ]),
      'screen:8',
    );
    expect(
      HostSource.resolve(webRtc.withLanListener(source: picker.id), const [
        display,
        picker,
      ]),
      picker.id,
    );
  });

  test('new Native UDP statuses give distinct, actionable diagnostics', () {
    const issues = {
      38: ('remote_no_display', '显示器'),
      39: ('remote_system_picker', '系统选屏'),
      40: ('remote_macos_version', '12.3'),
      41: ('remote_software_encoding', '硬编优先'),
      42: ('remote_vp8', 'VP8'),
      43: ('native_negotiation_failed', '协商'),
      44: ('remote_screen_recording_denied', '录屏'),
    };
    for (final entry in issues.entries) {
      final (code, hint) = entry.value;
      expect(nativeFallbackLabel(code), isNotNull);
      for (final byId in [true, false]) {
        expect(sessionError(entry.key, byId: byId), contains(hint));
      }
    }
    expect(sessionError(26, byId: true), contains('更新两端版本'));
  });

  test(
    'Native UDP keeps legacy WebRTC choices for subsequent engine changes',
    () {
      const native = DesktopSettings(
        transportEngine: TransportEnginePreference.nativeUdp,
        videoCodec: DesktopVideoCodec.vp8,
        softwareEncoding: true,
      );
      expect(native.effectiveVideoCodec, DesktopVideoCodec.auto);
      expect(native.effectiveSoftwareEncoding, isFalse);
      final restored = DesktopSettings.fromJson(native.toJson())
          .withLanListener(transportEngine: TransportEnginePreference.webRtc);
      expect(restored.effectiveVideoCodec, DesktopVideoCodec.vp8);
      expect(restored.effectiveSoftwareEncoding, isTrue);
    },
  );

  test(
    'uses the external HTTPS origin and accepts loopback for development',
    () {
      expect(
        directoryOriginFromFields('Desk.Example.Test', ''),
        'https://desk.example.test',
      );
      expect(
        directoryOriginFromFields('https://desk.example.test:9443/', ''),
        'https://desk.example.test:9443',
      );
      expect(
        directoryOriginFromFields('https://desk.example.test:9443', '443'),
        isNull,
      );
      expect(
        directoryOriginFromFields('[fd00::4]', '9443'),
        'https://[fd00::4]:9443',
      );
      expect(
        directoryOriginFromFields('http://127.0.0.1', '54000'),
        'http://127.0.0.1:54000',
      );
      expect(directoryOriginFromFields('http://192.168.0.22', ''), isNull);
      expect(
        directoryOriginFromFields('desk.example.test/private', ''),
        isNull,
      );
      expect(directoryOriginFromFields('desk.example.test', '65536'), isNull);
      const profile = DesktopSettings(
        useSelfHosted: true,
        directory: 'https://private.example.test',
      );
      final restored = DesktopSettings.fromJson(profile.toJson());
      expect(
        restored.activeDirectory('https://default.example.test'),
        profile.directory,
      );
    },
  );

  test('permission defaults are compatible with earlier desktop settings', () {
    const settings = DesktopSettings(
      permissions: DesktopPermissions(
        outgoing: SessionPermissions.approvalLimit,
        incoming: SessionPermissions.viewing,
        deviceAuthorization: true,
      ),
    );
    final restored = DesktopSettings.fromJson(
      settings.withLanListener(port: 55000).toJson(),
    );
    expect(restored.permissions.outgoing.effectiveCapabilities, 63);
    expect(restored.permissions.incoming.control, isFalse);
    expect(restored.permissions.incoming.effectiveCapabilities, 1);
    expect(restored.permissions.deviceAuthorization, isTrue);
    final old = DesktopSettings.fromJson(
      settings.toJson()..remove('permissions'),
    );
    expect(old.permissions.outgoing.effectiveCapabilities, 51);
    final saved = DesktopPermissions.fromJson({'request_capabilities': 35});
    expect(saved.outgoing.effectiveCapabilities, 35);
    expect(old.permissions.incoming.effectiveCapabilities, 191);
  });

  test('video preferences survive unrelated settings changes', () {
    const settings = DesktopSettings(
      quality: 'clear',
      fps: 24,
      streamResolution: StreamResolution.uhd,
      maxVideoMbps: 32,
      videoCodec: DesktopVideoCodec.av1,
      softwareEncoding: true,
    );
    final restored = DesktopSettings.fromJson(
      settings.withLanListener(port: 55000).toJson(),
    );
    expect(restored.videoQuality.toJson(), {
      'preset': 'clear',
      'fps': 24,
      'resolution': 'uhd',
      'max_mbps': 32,
    });
    expect(restored.videoCodec, DesktopVideoCodec.av1);
    expect(restored.softwareEncoding, isTrue);
    final old = DesktopSettings.fromJson(settings.toJson()..remove('video'));
    expect(old.videoQuality.toJson(), {'preset': 'clear', 'fps': 24});
  });

  test(
    'extracts the remote port without confusing an IPv6 component with a port',
    () {
      const defaultPort = 53980;
      expect(
        LanTarget.fromInput('192.168.1.20', defaultPort).endpoint,
        '192.168.1.20:53980',
      );
      expect(
        LanTarget.fromInput('192.168.1.20:54001', defaultPort).port,
        '54001',
      );
      expect(
        LanTarget.fromInput('fd22::1', defaultPort).endpoint,
        '[fd22::1]:53980',
      );
      expect(
        LanTarget.fromInput('[fd22::1]:54001', defaultPort).address,
        'fd22::1',
      );
    },
  );

  testWidgets(
    'the password prompt uses the saved profile without a permissions checklist',
    (tester) async {
      ConnectionPassword? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await askConnectionPassword(
                    context,
                    target: '012345678',
                    saved: false,
                    offersCollaboration: true,
                    permissions: const DesktopPermissions(
                      outgoing: SessionPermissions.approvalLimit,
                      deviceAuthorization: true,
                    ),
                  );
                },
                child: const Text('连接'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('connection-password'));
      final confirm = find.widgetWithText(NdButton, '确认连接');
      expect(tester.widget<TextField>(input).obscureText, isTrue);
      expect(tester.widget<NdButton>(confirm).onPressed, isNull);
      await tester.enterText(input, 'a12B90');
      await tester.pump();
      expect(tester.widget<NdButton>(confirm).onPressed, isNotNull);
      await tester.tap(find.text('记住密码'));
      expect(find.byType(NdCheckbox), findsOneWidget);
      expect(find.text('连接选项'), findsNothing);
      await tester.pump();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(result?.code, 'a12B90');
      expect(result?.remember, isTrue);
      expect(result?.deviceAuthorization, isTrue);
      expect(result?.capabilities, 63);
    },
  );

  test(
    'all desktop requests narrow to the negotiated audio on view approval',
    () {
      for (var bits = 0; bits < 64; bits++) {
        for (final canControl in [false, true]) {
          final request = HostRequest(
            1,
            '设备',
            canControl,
            true,
            bits,
            true,
            null,
          );
          expect(request.approvedCapabilities('view'), bits & 1);
          expect(request.approvedCapabilities('deny'), 0);
          expect(
            request.approvedCapabilities('control'),
            canControl ? bits : bits & 1,
          );
        }
      }
    },
  );

  testWidgets(
    'host approval summarizes permissions and offers a view-only fallback',
    (tester) async {
      (String, int, bool)? decision;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConnectionApprovalDialog(
              request: const HostRequest(
                1,
                '192.168.1.20',
                true,
                true,
                63,
                false,
                null,
              ),
              onDecision: (mode, bits, remember) =>
                  decision = (mode, bits, remember),
            ),
          ),
        ),
      );
      expect(find.byType(NdCheckbox), findsNothing);
      expect(find.textContaining('键鼠控制、系统声音'), findsOneWidget);
      expect(find.textContaining('浏览、下载、上传、修改和删除文件'), findsOneWidget);
      expect(find.textContaining('可以看到画面并听到系统声音'), findsOneWidget);
      await tester.tap(find.text('允许控制'));
      expect(decision, ('control', 63, false));
      await tester.tap(find.text('仅允许观看'));
      expect(decision, ('view', 1, false));
    },
  );

  testWidgets(
    'viewer consent allows only the requested audio, even when trusted',
    (tester) async {
      (String, int, bool)? decision;
      Future<void> prompt(HostRequest request) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ConnectionApprovalDialog(
                request: request,
                onDecision: (mode, bits, remember) =>
                    decision = (mode, bits, remember),
              ),
            ),
          ),
        );
      }

      await prompt(const HostRequest(1, '甲', true, true, 62, false, 'first'));
      expect(find.textContaining('只能看到画面'), findsOneWidget);
      await tester.tap(find.text('信任此设备 30 天'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅允许观看'));
      expect(decision, ('view', 0, true));
      await prompt(const HostRequest(2, '乙', false, true, 63, false, 'second'));
      expect(tester.widget<NdCheckbox>(find.byType(NdCheckbox)).value, isFalse);
      expect(find.text('允许远程观看？'), findsOneWidget);
      expect(find.text('允许控制'), findsNothing);
      expect(find.text('仅允许观看'), findsNothing);
      expect(find.text('允许连接'), findsNothing);
      expect(find.textContaining('剪贴板'), findsNothing);
      expect(find.textContaining('文件'), findsNothing);
      await tester.tap(find.text('允许观看'));
      expect(decision, ('view', 1, false));
      await tester.tap(find.text('信任此设备 30 天'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('拒绝'));
      expect(decision, ('deny', 0, false));
    },
  );

  testWidgets(
    'unavailable control explains why without exposing extra grants',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 320));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      (String, int, bool)? decision;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConnectionApprovalDialog(
              request: const HostRequest(
                3,
                '192.168.1.30',
                false,
                true,
                62,
                false,
                null,
                controlNotice: '本机已关闭「允许远程键鼠控制」。',
              ),
              onDecision: (mode, bits, remember) =>
                  decision = (mode, bits, remember),
            ),
          ),
        ),
      );
      expect(find.textContaining('本机已关闭'), findsOneWidget);
      expect(find.textContaining('只能看到画面'), findsOneWidget);
      expect(find.textContaining('系统声音'), findsNothing);
      expect(find.text('允许控制'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('允许观看'));
      expect(decision, ('view', 0, false));
    },
  );

  testWidgets('control actions remain reachable on a compact window', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 320));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    (String, int, bool)? decision;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionApprovalDialog(
            request: const HostRequest(
              1,
              '2001:db8:aaab:0000:0000::1',
              true,
              true,
              63,
              false,
              'controller',
            ),
            onDecision: (mode, bits, remember) =>
                decision = (mode, bits, remember),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    for (final action in ['拒绝', '仅允许观看', '允许控制']) {
      expect(find.text(action).hitTestable(), findsOneWidget);
    }
    await tester.tap(find.text('仅允许观看'));
    expect(decision, ('view', 1, false));
  });

  testWidgets('file management is approved separately from screen access', (
    tester,
  ) async {
    (String, int, bool)? decision;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionApprovalDialog(
            request: const HostRequest(
              4,
              '192.168.1.31',
              false,
              false,
              12,
              false,
              'test-controller',
              videoEnabled: false,
              share: '/Users/shared',
            ),
            onDecision: (mode, bits, remember) =>
                decision = (mode, bits, remember),
          ),
        ),
      ),
    );
    expect(find.text('信任此设备 30 天'), findsNothing);
    expect(find.textContaining('/Users/shared'), findsOneWidget);
    expect(find.text('允许观看'), findsNothing);
    await tester.tap(find.text('允许文件传输'));
    expect(decision, ('view', 12, false));
  });

  testWidgets('delivery consent shows the batch and a one-time destination', (
    tester,
  ) async {
    const channel = MethodChannel('dev.nexdesk/m1_texture');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'selectDirectory' ? '/tmp/once' : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    (String, int, bool)? decision;
    String? destination;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionApprovalDialog(
            request: const HostRequest(
              12,
              '192.168.1.100',
              false,
              false,
              128,
              false,
              'controller',
              delivery: [('example.html', 2000), ('相册', null)],
              videoEnabled: false,
            ),
            onSaveTo: (path) => destination = path,
            onDecision: (mode, bits, remember) =>
                decision = (mode, bits, remember),
          ),
        ),
      ),
    );
    expect(find.textContaining('example.html'), findsOneWidget);
    expect(find.textContaining('相册'), findsOneWidget);
    expect(find.textContaining('系统下载目录'), findsOneWidget);
    expect(find.text('信任此设备 30 天'), findsNothing);
    await tester.tap(find.text('另存到…'));
    await tester.pumpAndSettle();
    expect(destination, '/tmp/once');
    expect(find.textContaining('/tmp/once'), findsOneWidget);
    expect(decision, isNull);
    await tester.tap(find.text('接收'));
    expect(decision, ('view', 128, false));
  });

  testWidgets('a Shell request has its own approval action', (tester) async {
    (String, int, bool)? decision;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionApprovalDialog(
            request: const HostRequest(
              2,
              '192.168.1.20',
              false,
              true,
              66,
              true,
              'test-controller',
            ),
            onDecision: (mode, bits, remember) =>
                decision = (mode, bits, remember),
          ),
        ),
      ),
    );
    expect(find.text('信任此设备 30 天'), findsNothing);
    await tester.tap(find.text('允许 Shell'));
    expect(decision, ('view', 64, false));
  });

  testWidgets(
    'temporary password is focused, revealable and submitted by IME',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('主页'))),
      );
      final result = askTemporaryPassword(tester.element(find.text('主页')));
      await tester.pumpAndSettle();
      final editor = find.byType(EditableText);
      expect(
        tester.widget<EditableText>(editor).focusNode.hasPrimaryFocus,
        isTrue,
      );
      expect(tester.widget<EditableText>(editor).obscureText, isTrue);
      expect(find.text('临时密码'), findsOneWidget);
      expect(tester.widget<NdModal>(find.byType(NdModal)).width, NdModal.sm);
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(editor, findsOneWidget);
      await tester.enterText(find.byType(TextField), 'a1b2C3');
      await tester.tap(find.byTooltip('显示输入的密码'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(editor).obscureText, isFalse);
      await tester.tap(find.byTooltip('隐藏输入的密码'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(editor).obscureText, isTrue);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(await result, (true, 'a1b2C3'));
    },
  );

  testWidgets('approval modal uses the shared transition and can be removed', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('主页'))),
    );
    final context = tester.element(find.text('主页'));
    final navigator = Navigator.of(context);
    final route = NdModal.route<void>(
      context,
      barrierDismissible: false,
      builder: (_) => ConnectionApprovalDialog(
        request: const HostRequest(1, '访客', true, true, 63, false, null),
        onDecision: (_, _, _) {},
      ),
    );
    expect(route.barrierColor, NexDeskPalette.glassBase.withValues(alpha: .48));
    expect(route.transitionDuration, NdMotion.feedback);
    unawaited(navigator.push(route));
    await tester.pumpAndSettle();
    expect(find.byType(ScaleTransition), findsWidgets);
    await tester.tapAt(const Offset(16, 16));
    await tester.pumpAndSettle();
    expect(route.isCurrent, isTrue);
    navigator.removeRoute(route);
    await tester.pumpAndSettle();
    expect(find.byType(ConnectionApprovalDialog), findsNothing);
    expect(find.text('主页'), findsOneWidget);
  });
}
