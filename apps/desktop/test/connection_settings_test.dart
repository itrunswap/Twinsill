import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/temporary_password_dialog.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/desktop_version.dart';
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
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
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
  int started = 0;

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
  }) {
    started++;
    return 7;
  }
}

void main() {
  testWidgets(
    'automatic policy preserves pinned older engines and local capabilities',
    (tester) async {
      const fresh = WorkspacePreferences();
      expect(fresh.transportPolicy, TransportEnginePreference.automatic);
      expect(fresh.configuredTransportEngine, isNull);
      expect(fresh.toJson()['transport_engine'], 'native_udp');
      expect(fresh.toJson()['transport_auto'], isTrue);
      for (final engine in [
        TransportEnginePreference.nativeUdp,
        TransportEnginePreference.webRtc,
      ]) {
        final legacy = WorkspacePreferences.fromJson({
          'transport_engine': engine.value,
        });
        expect(legacy.transportPolicy, engine);
        expect(legacy.toJson().containsKey('transport_auto'), isFalse);
        final forced = fresh.withTransportEngine(engine);
        expect(forced.toJson()['transport_auto'], isFalse);
        expect(forced.configuredTransportEngine, engine);
        expect(
          forced
              .withTransportEngine(TransportEnginePreference.automatic)
              .configuredTransportEngine,
          isNull,
        );
      }
      final single = WorkspacePreferences.fromJson({
        'supports_webrtc': false,
        'transport_auto': true,
      });
      expect(single.supportsAutomatic, isFalse);
      expect(single.transportPolicy, TransportEnginePreference.nativeUdp);
      expect(single.toJson().containsKey('supports_webrtc'), isFalse);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  test(
    'ordinary messages avoid protocol terms and avoid inferring refusal',
    () {
      for (var i = 3; i <= 53; ++i) {
        for (final byId in [true, false]) {
          final issue = sessionError(i, byId: byId);
          if (issue == null) continue;
          expect(
            issue,
            isNot(matches(RegExp(r'ICE|TURN|SDP|WebRTC|UDP|VP8|Native|首帧'))),
          );
        }
      }
      for (final status in [5, 10, 48, 49, 52]) {
        expect(sessionFailure(status, byId: true)?.action, FailureAction.close);
      }
      expect(sessionError(10, byId: true), isNot(contains('拒绝')));
      expect(sessionError(52, byId: true), contains('拒绝'));
      expect(
        sessionFailure(53, byId: true)?.action,
        FailureAction.requestAgain,
      );
      expect(sessionFailure(44, byId: true)?.steps, contains('重新打开'));
      expect(
        sessionError(23, byId: true, supportsAuto: false),
        isNot(contains('自动')),
      );
      expect(
        sessionError(34, byId: false, videoEnabled: false),
        contains('传输记录'),
      );
      expect(sessionProgress(2, videoEnabled: false), contains('打开文件夹'));
      expect(
        sessionProgress(2, videoEnabled: false, sending: true),
        contains('正在发送'),
      );
      expect(
        const DesktopInfo(
          remoteOs: 'macOS',
          notice: 'input_unavailable',
        ).inputRestriction,
        contains('辅助功能'),
      );
    },
  );

  test('unknown diagnostics and build metadata never echo raw values', () {
    const secret = '/Users/private/token';
    final fields = connectionDiagnostics(
      status: 35,
      byId: false,
      videoEnabled: true,
      sending: false,
      relayOnly: true,
      attempt: 0,
      engine: secret,
      path: secret,
      code: secret,
    );
    expect(fields.toString(), isNot(contains(secret)));
    expect(fields.containsKey('线路限制'), isFalse);
    expect(fields['尝试序号'], 1);
    final info = DesktopBuildInfo.parse(secret, {
      'version': secret,
      'build': secret,
      'architecture': secret,
    });
    expect(info.summary, isNot(contains(secret)));
    final clean = DesktopBuildInfo.parse('1.2.3', {
      'version': '1.2.4',
      'build': 87,
      'architecture': 'aarch64',
    });
    expect(clean.summary, contains('ARM64'));
    expect(clean.summary, contains('构建号 87'));
    expect(clean.summary, contains('核心 1.2.4'));
  });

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
    expect(find.textContaining('等待对方允许'), findsOneWidget);
    for (final (stage, hint) in const [
      ('accepted', '正在连接…'),
      ('ice_selected', '正在打开画面'),
      ('first_frame_wait', '正在打开画面'),
      ('first_frame_decoded', '正在打开画面'),
    ]) {
      native.info = DesktopInfo.fromJson({'native_startup_stage': stage});
      await tester.pump(const Duration(milliseconds: 110));
      expect(find.textContaining(hint), findsOneWidget);
      expect(find.textContaining('等待对方允许'), findsNothing);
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
      expect(sessionError(status, byId: true), contains('两台电脑'));
      final lan = sessionError(status, byId: false);
      expect(lan, contains('局域网'));
      expect(lan, isNot(contains('TURN')));
    }
  });

  test('first picture issues distinguish transport and decoder evidence', () {
    const issues = {
      'first_frame_no_packets': (34, '还没收到对方的数据'),
      'first_frame_incomplete': (34, '画面还没有传完整'),
      'first_frame_rejected': (34, '相互兼容'),
      'first_frame_needs_keyframe': (34, '仍在共享屏幕'),
      'first_frame_no_output': (34, '还没有显示出来'),
      'first_frame_decode_error': (34, '硬解优先'),
      'first_frame_decoder_unavailable': (35, '硬解优先'),
      'first_frame_closed': (35, '打开画面前连接已中断'),
      'first_frame_activation_failed': (35, '还没能通知对方'),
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
      contains('局域网'),
    );
  });

  testWidgets('both connection flows read the diagnostic before stopping', (
    tester,
  ) async {
    final native = _StartupDesktop(34);
    native.info = DesktopInfo.fromJson({
      'native_diagnostic_code': 'first_frame_no_packets',
      'attempted_engine': 'native_udp',
      'connection_attempt': 2,
      'route': 'relay',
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
    expect(find.textContaining('还没收到对方的数据'), findsOneWidget);
    expect(find.textContaining('private data'), findsNothing);
    expect(find.textContaining('ND-034'), findsNothing);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    const version = MethodChannel('dev.nexdesk/background');
    messenger.setMockMethodCallHandler(version, (_) async => '1.2.3');
    addTearDown(() => messenger.setMockMethodCallHandler(version, null));
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.text('查看详情'));
    await tester.pumpAndSettle();
    expect(copied, isNull);
    await tester.ensureVisible(find.text('复制问题详情'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制问题详情'));
    await tester.pumpAndSettle();
    expect(copied, contains('ND-034'));
    expect(copied, contains('Native UDP'));
    expect(copied, contains('中继'));
    expect(copied, contains('尝试序号　2'));
    expect(copied, isNot(contains('private data')));
    expect(copied, isNot(contains('127.0.0.1')));
    expect(copied, isNot(contains('测试设备')));
    expect(native.started, 1);
    await tester.tap(find.text('重新连接'));
    await tester.pump(const Duration(milliseconds: 110));
    await tester.pump(const Duration(milliseconds: 110));
    expect(native.started, 2);
    expect(find.textContaining('ND-034'), findsNothing);
    final source = WindowConnection(tab: 3, files: false, active: () => true);
    expect(await dialog.connectSilently(source), isNull);
    expect(source.error, contains('还没收到对方的数据'));
    expect(native.preview.stopped, [7, 7, 7]);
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
      42: ('remote_vp8', '编码格式'),
      43: ('native_negotiation_failed', '连接信息'),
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

  test('legacy profiles keep manager bits out of video offers only', () {
    for (final (control, saved, expected) in [
      (true, 63, 51),
      (true, 51, 51),
      (true, 35, 35),
      (true, 13, 1),
      (true, 0, 0),
      (false, 1, 1),
      (false, 4, 4),
      (false, 8, 8),
      (false, 12, 12),
      (false, 128, 128),
    ]) {
      final profile = DesktopPermissions.fromJson({
        'request_control': control,
        'request_capabilities': saved,
      });
      final request = ConnectionPassword.request(
        permissions: profile,
        offersCollaboration: true,
        stored: true,
      );
      expect(request.control, control);
      expect(request.capabilities, expected, reason: 'saved $saved');
      expect(profile.toJson()['request_capabilities'], saved);
      expect(profile.incoming.capabilities, 191);
    }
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
      expect(result?.capabilities, 51);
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
            canControl ? bits & ~12 : bits & 1,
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
      expect(find.textContaining('浏览、下载、上传、修改和删除文件'), findsNothing);
      expect(find.textContaining('可以看到画面并听到系统声音'), findsOneWidget);
      await tester.tap(find.text('允许控制'));
      expect(decision, ('control', 51, false));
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

  testWidgets(
    'quick file direction applies only to the current control approval',
    (tester) async {
      final grants = <QuickFiles>[];
      final replies = <String>[];
      Future<void> prompt(int id, QuickFiles limit) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ConnectionApprovalDialog(
                request: HostRequest(
                  id,
                  'office',
                  true,
                  true,
                  51,
                  false,
                  null,
                  quickLimit: limit,
                ),
                onQuickFiles: grants.add,
                onDecision: (action, bits, remember) => replies.add(action),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await prompt(1, QuickFiles.both);
      await tester.tap(find.text('允许双向传文件'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅接收对方发来的文件').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('同名保留两份'), findsOneWidget);
      await tester.tap(find.text('允许控制'));
      expect(grants, [QuickFiles.receive]);

      await prompt(2, QuickFiles.both);
      expect(find.text('允许双向传文件'), findsOneWidget);
      await tester.tap(find.text('仅允许观看'));
      await prompt(3, QuickFiles.receive);
      expect(find.text('允许双向传文件'), findsNothing);
      await tester.tap(find.text('拒绝'));
      await prompt(4, QuickFiles.off);
      expect(find.byType(NdSelect<QuickFiles>), findsNothing);
      await tester.tap(find.text('允许控制'));
      expect(grants.where((mode) => mode != QuickFiles.off), [
        QuickFiles.receive,
      ]);
      expect(replies, ['control', 'view', 'deny', 'control']);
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
    expect(find.textContaining('永久删除'), findsOneWidget);
    await tester.tap(find.text('仅浏览和下载'));
    expect(decision, ('view', 4, false));
    await tester.tap(find.text('允许读写'));
    expect(decision, ('view', 12, false));
  });

  testWidgets(
    'file approval reflects the negotiated scope, ceiling and trust',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 350));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      (String, int, bool)? decision;
      Future<void> prompt(
        int bits, {
        String? share = '',
        bool ask = false,
      }) async {
        decision = null;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ConnectionApprovalDialog(
                request: HostRequest(
                  1,
                  '设备',
                  false,
                  false,
                  bits,
                  false,
                  'controller',
                  videoEnabled: false,
                  share: share,
                  askFileAccess: ask,
                  canRememberFiles: true,
                ),
                onDecision: (mode, granted, remember) =>
                    decision = (mode, granted, remember),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(decision, isNull);
      }

      await prompt(12, ask: true);
      expect(find.textContaining('本机当前账号和邻窗可访问的全部目录'), findsOneWidget);
      expect(find.byType(NdCheckbox), findsNothing);
      for (final label in ['拒绝', '仅浏览和下载', '允许读写']) {
        expect(find.text(label).hitTestable(), findsOneWidget);
      }
      await tester.tap(find.text('拒绝'));
      expect(decision, ('deny', 0, false));
      await prompt(4, share: '/Users/shared');
      expect(find.text('允许读写'), findsNothing);
      expect(find.textContaining('永久删除'), findsNothing);
      final remember = find.text('记住此设备的文件权限 30 天');
      await tester.ensureVisible(remember);
      await tester.tap(remember);
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅浏览和下载'));
      expect(decision, ('view', 4, true));
      await prompt(8);
      expect(find.text('仅浏览和下载'), findsNothing);
      expect(find.text('允许读写'), findsNothing);
      expect(find.textContaining('不能下载'), findsOneWidget);
      await tester.tap(find.text('允许写入'));
      expect(decision, ('view', 8, false));
      await prompt(12, share: null);
      expect(find.text('仅浏览和下载'), findsNothing);
      expect(find.text('允许读写'), findsNothing);
      expect(find.byType(NdCheckbox), findsNothing);
      expect(find.textContaining('无法确认访问范围'), findsOneWidget);
    },
  );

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
