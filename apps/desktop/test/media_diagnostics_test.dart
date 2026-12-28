import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/lan/media_diagnostics.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/session/session_diagnostics_card.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/session/session_popovers.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/components/nd_popover.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

import '../test_support/session_menu_fixture.dart'
    show menuLocalSystem, menuRemoteSystem;

void main() {
  test('native ICE stages export only the allowed category', () {
    for (final entry in const {
      'local_gather_failed': 'ice_gather',
      'ice_failed': 'ice_connect',
      'ice_receive_closed': 'ice_transport',
      'ice_send_closed': 'ice_transport',
      'ice_failed private': null,
      'unknown': null,
    }.entries) {
      final report = SessionMediaReport.fromNative({
        'native_diagnostic': {'code': entry.key, 'detail': 'private'},
        'session': {
          'media': {'reliable_unacked_ms': 15},
        },
      }, ended: true);
      expect(report?.toJson(), {
        'ended': true,
        'reliable_unacked_ms': 15,
        'failure_stage': ?entry.value,
      });
    }
  });

  test('timings and failure stages do not disclose native details', () {
    final report = SessionMediaReport.fromNative({
      'timings': {
        'first_frame_ms': 920,
        'source_switch_ms': 33,
        'display': 'private',
      },
      'native_diagnostic': {
        'code': 'actor_reliable_timeout',
        'detail': 'private',
      },
      'session': {
        'media': {'reliable_unacked_ms': 1200},
      },
    }, ended: true);
    expect(report?.toJson(), {
      'ended': true,
      'first_frame_ms': 920,
      'source_switch_ms': 33,
      'failure_stage': 'transport',
      'reliable_unacked_ms': 1200,
    });
    expect(
      SessionMediaReport.fromNative({
        'timings': {'first_frame_ms': -1, 'source_switch_ms': 3600001},
        'native_diagnostic': {'code': 'private'},
        'session': {
          'media': {'reliable_unacked_ms': 30001},
        },
      }, ended: false),
      isNull,
    );
  });

  test('exports the transport engine from session media', () {
    final report = SessionMediaReport.fromNative({
      'transport_engine': 'webrtc',
      'session': {
        'media': {
          'transport_engine': 'native-udp-v1',
          'fec_recovered_shards': 7,
        },
      },
    }, ended: false);

    expect(report?.toJson(), {
      'ended': false,
      'transport_engine': 'native-udp-v1',
      'fec_recovered_shards': 7,
    });
  });

  test('supports the legacy export field and filters unknown engines', () {
    final report = SessionMediaReport.fromNative({
      'transport_engine': 'webrtc',
      'session': {'media': {}},
    }, ended: true);

    expect(report?.toJson(), {'ended': true, 'transport_engine': 'webrtc'});
    expect(
      SessionMediaReport.fromNative({
        'transport_engine': 'unrecognized',
        'session': {
          'media': {'transport_engine': 'unrecognized'},
        },
      }, ended: false),
      isNull,
    );
  });

  test('exports only known Native UDP fallback reasons for WebRTC', () {
    Map<String, Object?>? report(String engine, String reason) =>
        SessionMediaReport.fromNative({
          'transport_engine': engine,
          'native_fallback_reason': reason,
          'native_diagnostic': {'code': 'ice_send', 'detail': 'private detail'},
          'session': {'media': {}},
        }, ended: false)?.toJson();

    expect(report('webrtc', 'ice_timeout'), {
      'ended': false,
      'transport_engine': 'webrtc',
      'native_fallback_reason': 'ice_timeout',
    });
    expect(report('webrtc', 'opaque error details'), {
      'ended': false,
      'transport_engine': 'webrtc',
    });
    expect(report('native-udp-v1', 'ice_timeout'), {
      'ended': false,
      'transport_engine': 'native-udp-v1',
    });
  });

  testWidgets(
    'diagnostics starts with five rows and expands real media details',
    (tester) async {
      final session = _DiagnosticSession();
      await tester.binding.setSurfaceSize(const Size(560, 440));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _showPopovers(tester, session);
      await _tap(tester, '打开诊断');
      final panel = find.ancestor(
        of: find.byType(SessionDiagnosticsCard),
        matching: find.byType(NdPopoverSurface),
      );
      expect(tester.getSize(panel).width, 340);
      expect(find.text('网络诊断'), findsOneWidget);
      for (final label in ['连接时间', '连接方式', '连接质量', '帧率', '网络延时']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.textContaining(RegExp(r'^00:12:\d{2}$')), findsOneWidget);
      expect(find.text('P2P 直连 · Native UDP'), findsOneWidget);
      expect(find.text('流畅 · 118.6 KB/s'), findsOneWidget);
      expect(find.text('16 fps'), findsOneWidget);
      expect(find.text('22 ms'), findsOneWidget);
      expect(find.text('连接详情'), findsNothing);

      await _tap(tester, '展开');
      for (final label in [
        '连接详情',
        'Native UDP · FEC',
        'ChaCha20-Poly1305',
        '0.0% · FEC 恢复 3',
        '超清 · 上限 24 Mbps',
        '自动适应窗口',
        '硬编(Media Foundation) / 硬解(VideoToolbox)',
        'H.265 (HEVC)',
        'DXGI Desktop Duplication',
        'HDR',
        '已启用（实时视频）',
        '4:2:0 · BT.709',
        '分辨率&缩放',
        '2880×1600 Scale 200% · HiDPI (本地) /\n1920×1080 Scale 125% (远端)',
        '2.9 ms',
        '系统性能',
        'Apple M2 (本地) /\nIntel Core i7-12700 (远端)',
        'Apple M2 (本地) /\nNVIDIA GeForce RTX 3060 (远端)',
        '8.0 GB (本地) /\n15.9 GB (远端)',
        'macOS (本地) /\nWindows (远端)',
        '0.1.15 (本地) /\n0.1.14 (远端)',
      ]) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      final hdr = find.widgetWithText(Row, 'HDR').first;
      expect(
        find.descendant(of: hdr, matching: find.text('已关闭')),
        findsOneWidget,
      );
      expect(find.textContaining('1920×1080'), findsOneWidget);
      expect(find.textContaining('→'), findsNothing);
      expect(session.collaboration.diagnosticCalls, 1);
      final collapse = find.text('收起');
      final position = tester.getCenter(collapse);
      expect(position.dy, closeTo(tester.getCenter(find.text('网络延时')).dy, .01));
      await tester.ensureVisible(find.text('邻窗版本'));
      await tester.pumpAndSettle();
      expect(tester.getCenter(collapse), position);
      final panelBounds = tester.getRect(panel);
      expect(panelBounds.bottom, lessThanOrEqualTo(440));
      final viewport = tester.getRect(
        find.byKey(const ValueKey('session-diagnostics-details')),
      );
      expect(
        tester.getRect(find.text('邻窗版本')).bottom,
        lessThanOrEqualTo(viewport.bottom),
      );

      session.collaboration.sentSize = const (1280, 720);
      session.scale = SurfaceScale.original;
      session.info = const DesktopInfo(
        transportEngine: 'native-udp-v1',
        route: 'relay',
        decodeFps: 40,
        rttMs: 65,
        decodeMs: 0,
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('TURN 中继 · Native UDP'), findsOneWidget);
      expect(find.text('40 fps'), findsOneWidget);
      expect(find.text('65 ms'), findsOneWidget);
      expect(find.text('原始尺寸 1:1'), findsOneWidget);
      expect(find.text('解码耗时'), findsNothing);
      expect(find.textContaining('1280×720'), findsNothing);
      expect(session.collaboration.diagnosticCalls, 1);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(session.collaboration.diagnosticCalls, 2);
      expect(find.text('传输缩放'), findsOneWidget);
      expect(find.text('1920×1080 → 1280×720'), findsOneWidget);
      await _tap(tester, '收起');
      expect(find.text('连接详情'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets('target rate shows only the reason for the current request', (
    tester,
  ) async {
    final session = _DiagnosticSession()
      ..preferredQuality = SessionQualityPreset.ultra.at(120);
    await _showPopovers(tester, session);
    await _tap(tester, '打开诊断');
    await _tap(tester, '展开');
    const confirmed = '120 FPS · 被控端确认 60 FPS';
    expect(find.text(confirmed), findsOneWidget);
    for (final (requested, effective, reason, text) in [
      (120, 60, 'monitor_refresh', '$confirmed（受限于显示器刷新率）'),
      (120, 60, 'low_power_mode', '$confirmed（被控端低电量模式）'),
      (120, 60, 'bandwidth_limit', '$confirmed（手动带宽限制）'),
      (120, 60, 'platform_limit', '$confirmed（平台或编码上限）'),
      (120, 60, 'unknown_refresh', '$confirmed（未读取到刷新率）'),
      (120, 60, 'unrecognized', confirmed),
      (120, 60, null, confirmed),
      (120, 60, 'none', confirmed),
      (90, 45, 'monitor_refresh', confirmed),
      (120, 120, 'low_power_mode', '120 FPS'),
    ]) {
      session.info = DesktopInfo.fromJson({
        'desktop': {
          'display_rate': {
            'requested': requested,
            'effective': effective,
            'cap_reason': reason,
          },
        },
      });
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(
        find.text(text),
        findsOneWidget,
        reason: '$requested/$effective/$reason',
      );
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('diagnostics uses only the fields reported by older peers', (
    tester,
  ) async {
    final session = _DiagnosticSession();
    session.collaboration.reportRemoteHardware = false;
    await _showPopovers(tester, session);
    await _tap(tester, '打开诊断');
    await _tap(tester, '展开');
    expect(find.text('采集方式'), findsNothing);
    expect(find.text('HDR'), findsNothing);
    expect(find.text('系统性能'), findsOneWidget);
    expect(find.text('8.0 GB (本地)'), findsOneWidget);
    expect(find.textContaining('15.9 GB'), findsNothing);
    expect(find.textContaining('1920×1080 (远端)'), findsOneWidget);
    expect(find.textContaining('1920×1080 Scale'), findsNothing);
    expect(find.textContaining('null'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('diagnostics pins and drags without taking viewport input', (
    tester,
  ) async {
    final session = _DiagnosticSession();
    var remoteTaps = 0;
    await _showPopovers(tester, session, onRemoteTap: () => remoteTaps++);
    final header = find.byKey(const ValueKey('session-diagnostics-header'));
    final pin = find.byKey(const ValueKey('session-diagnostics-pin'));
    await _tap(tester, '打开诊断');
    await tester.tapAt(const Offset(600, 400));
    expect(remoteTaps, 1);
    expect(header, findsOneWidget);
    await tester.tap(pin);
    await tester.pumpAndSettle();
    expect(find.byTooltip('取消固定'), findsOneWidget);
    final start = tester.getTopLeft(header);
    await tester.dragFrom(start + const Offset(54, 13), const Offset(86, 60));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(header).dx, greaterThan(start.dx + 30));
    expect(tester.getTopLeft(header).dy, greaterThan(start.dy + 20));
    await _tap(tester, '工具栏空白');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(header, findsOneWidget);
    await tester.tap(pin);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(header, findsNothing);

    await _tap(tester, '打开诊断');
    await _tap(tester, '工具栏空白');
    expect(header, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'diagnostics copies full media JSON without file or path details',
    (tester) async {
      final session = _DiagnosticSession(engine: 'webrtc');
      String? clipboard;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _showPopovers(tester, session);
      await _tap(tester, '打开诊断');
      await _tap(tester, '展开');
      expect(find.text('WebRTC'), findsOneWidget);
      expect(find.text('DTLS / SRTP'), findsOneWidget);
      expect(find.text('等待首帧超时'), findsNothing);
      await _tap(tester, '复制完整诊断');
      expect(find.text('已复制完整诊断。'), findsOneWidget);
      final json = jsonDecode(clipboard!) as Map<String, dynamic>;
      expect(json['local']['native_fallback_reason'], 'first_frame_timeout');
      expect(json['local']['native_diagnostic']['code'], 'ice_receive_closed');
      expect(json['local']['system']['cpu'], 'Apple M2');
      expect(json['remote']['media']['bitrate_ceiling_bps'], 24000000);
      expect(
        json['remote']['media']['system']['gpu'],
        'NVIDIA GeForce RTX 3060',
      );
      expect(json['surface']['drawn'], {'width': 2880, 'height': 1478});
      expect(clipboard, isNot(contains('private-file')));
      expect(clipboard, isNot(contains('local_root')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('native control availability is distinct from the granted controls', () {
    final allowed = DesktopInfo.fromJson({'can_request_control': true});
    final blocked = DesktopInfo.fromJson({'can_request_control': false});
    expect(allowed.canInput, isFalse);
    expect(allowed.canRequestControl, isTrue);
    expect(allowed.matches(blocked), isFalse);
    expect(blocked.inputRestriction, isNotNull);
    for (final reason in [
      'input_disabled',
      'input_view_only',
      'input_unavailable',
      'input_requires_screen',
    ]) {
      final session = _DiagnosticSession(canInput: false)
        ..info = DesktopInfo.fromJson({
          'desktop': {'notice': reason},
        });
      expect(session.controlAction(true), SessionControlAction.view);
      expect(session.canRequestControl, isFalse);
    }
    final session = _DiagnosticSession(canInput: false)..info = allowed;
    expect(session.controlAction(true), SessionControlAction.request);
    expect(session.canRequestControl, isTrue);
    session.switchingDisplay = true;
    expect(session.canRequestControl, isFalse);
  });

  testWidgets('security reflects active grants and uses real session actions', (
    tester,
  ) async {
    final session = _DiagnosticSession(chroma444: true, fromWall: true);
    await _showPopovers(tester, session);
    await _tap(tester, '打开安全状态');
    expect(find.text('ChaCha20-Poly1305 已加密'), findsOneWidget);
    for (final (label, state) in [
      ('文件传输', '已授权'),
      ('剪贴板同步', '未授权'),
      ('远程终端', '未授权'),
      ('分辨率控制', '已授权'),
    ]) {
      final row = find.widgetWithText(Row, label);
      expect(
        find.descendant(of: row, matching: find.text(state)),
        findsOneWidget,
      );
    }
    await _tap(tester, '暂停操作');
    expect(find.text('键鼠控制 · 操作已暂停'), findsOneWidget);
    await _tap(tester, '恢复操作');
    expect(find.text('键鼠控制 · 可控制'), findsOneWidget);
    expect(session.collaboration.controlRequests, 0);
    await _tap(tester, '已外放');
    expect(session.volume, 0);
    await _tap(tester, '已静音');
    expect(session.volume, 45);
    expect(find.text('真彩 4:4:4'), findsNothing);
    expect(find.text('在屏幕墙中显示'), findsNothing);
    expect(find.byTooltip('被控端版本不支持会话锁屏。'), findsOneWidget);
    expect(session.collaboration.diagnosticCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('security requests control for a read-only WebRTC session', (
    tester,
  ) async {
    final session = _DiagnosticSession(
      engine: 'webrtc',
      canInput: false,
      sessionSecuritySupported: true,
    );
    await _showPopovers(tester, session);
    await _tap(tester, '打开安全状态');
    expect(find.text('DTLS / SRTP 已加密'), findsOneWidget);
    expect(find.text('在屏幕墙中显示'), findsNothing);
    expect(find.byTooltip('需要被控端授予键鼠控制权限。'), findsOneWidget);
    final lock = tester.widget<NdSwitch>(
      find.byKey(const ValueKey('session-lock-on-disconnect')),
    );
    expect(lock.onChanged, isNull);
    await _tap(tester, '申请控制');
    expect(find.textContaining('画面会暂时中断'), findsOneWidget);
    expect(session.collaboration.controlRequests, 0);
    await _tap(tester, '继续观看');
    expect(session.collaboration.controlRequests, 0);
    await _tap(tester, '申请控制');
    await _tap(tester, '确认申请');
    expect(session.collaboration.controlRequests, 1);
  });

  testWidgets('approval changes while confirming invalidate control requests', (
    tester,
  ) async {
    final session = _DiagnosticSession(canInput: false);
    await _showPopovers(tester, session);
    await _tap(tester, '打开安全状态');
    await _tap(tester, '申请控制');
    session.info = const DesktopInfo(
      canRequestControl: false,
      notice: 'input_disabled',
    );
    await _tap(tester, '确认申请');
    expect(session.collaboration.controlRequests, 0);
  });

  testWidgets('restricted sessions show the reason without a control action', (
    tester,
  ) async {
    final session = _DiagnosticSession(canInput: false)
      ..info = const DesktopInfo(
        canRequestControl: false,
        notice: 'input_unavailable',
      );
    await _showPopovers(tester, session);
    await _tap(tester, '打开安全状态');
    expect(find.text('对方电脑暂时无法接受键鼠操作'), findsOneWidget);
    expect(find.text('申请控制'), findsNothing);
    expect(find.text('恢复操作'), findsNothing);
  });

  testWidgets('network diagnostics updates the Native UDP FEC count', (
    tester,
  ) async {
    final start = DesktopInfo.fromJson({
      'transport_engine': 'native-udp-v1',
      'fec_recovered_shards': 0,
    });
    final updated = DesktopInfo.fromJson({
      'transport_engine': 'native-udp-v1',
      'fec_recovered_shards': 7,
    });
    expect(start.matches(updated), isFalse);

    final session = _DiagnosticSession()..info = start;
    await _showPopovers(tester, session);
    await _tap(tester, '打开诊断');
    await _tap(tester, '展开');
    expect(find.textContaining('FEC 恢复'), findsNothing);
    session.info = updated;
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.textContaining('FEC 恢复 7'), findsOneWidget);
    session.info = const DesktopInfo(transportEngine: 'webrtc');
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.textContaining('FEC 恢复'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('network diagnostics follows the active codec', (tester) async {
    final session = _DiagnosticSession();
    await _showPopovers(tester, session);
    await _tap(tester, '打开诊断');
    await _tap(tester, '展开');
    for (final (mime, label) in [
      ('video/H265', 'H.265 (HEVC)'),
      ('video/AV1', 'AV1'),
      ('video/H264', 'H.264'),
    ]) {
      session.info = DesktopInfo.fromJson({
        'transport_engine': 'native-udp-v1',
        'route': 'direct',
        'video_codec': mime,
      });
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('diagnostics identifies actual true color frames', (
    tester,
  ) async {
    final active = DesktopInfo.fromJson({
      'video_codec': 'video/H265',
      'chroma_444': true,
      'chroma_444_available': true,
      'render_backend': 'gpu_native',
    });
    expect(
      active.matches(const DesktopInfo(videoCodec: 'video/H265')),
      isFalse,
    );
    await _showPopovers(tester, _DiagnosticSession(chroma444: true));
    await _tap(tester, '打开诊断');
    await _tap(tester, '展开');
    expect(find.text('色度采样'), findsOneWidget);
    expect(find.text('4:4:4 真彩 · BT.709'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _DiagnosticSession extends Fake implements SessionDisplayController {
  _DiagnosticSession({
    String engine = 'native-udp-v1',
    bool chroma444 = false,
    bool fromWall = false,
    bool canInput = true,
    bool sessionSecuritySupported = false,
  }) : collaboration = _DiagnosticBackend(engine, chroma444),
       launch = SessionWindowLaunch(
         viewer: 1,
         address: '123456789',
         port: 0,
         origin: 'https://example.test',
         settings: const DesktopSettings(),
         saved: false,
         fromWall: fromWall,
       ),
       info = DesktopInfo(
         canInput: canInput,
         sessionSecuritySupported: sessionSecuritySupported,
         transportEngine: engine,
         route: 'direct',
         videoCodec: 'video/H265',
         hardwareEncoding: true,
         chroma444: chroma444,
         chroma444Available: chroma444,
         decodeFps: 16,
         receiveKbps: 948.8,
         rttMs: 22,
         decodeMs: 2.9,
         fecRecoveredShards: 3,
       ) {
    measurements.record(this, (
      frame: const Size(1920, 1080),
      viewport: const Size(2880, 1600),
      drawn: const Size(2880, 1478),
      scale: 1.369,
      dpr: 2,
      filter: FilterQuality.high,
    ));
  }

  @override
  final _DiagnosticBackend collaboration;
  @override
  final SessionWindowLaunch launch;
  @override
  DesktopInfo info;
  @override
  bool? get lockOnDisconnect => info.lockOnDisconnect;
  @override
  bool get canControl => info.canInput;
  @override
  final connectedAt = DateTime.now().subtract(const Duration(seconds: 754));
  @override
  final ready = true;
  @override
  final displayAvailable = true;
  @override
  bool switchingDisplay = false;
  @override
  final measurements = SurfaceMeasurements();
  @override
  SurfaceScale scale = SurfaceScale.fit;
  @override
  int? zoomPercent;
  @override
  final viewer = 1;
  @override
  final changingQuality = false;
  @override
  VideoQuality preferredQuality = SessionQualityPreset.ultra.at(60);
  @override
  VideoQuality appliedQuality = SessionQualityPreset.ultra.at(60);
  @override
  int volume = 45;
  @override
  int lastAudibleVolume = 45;
  @override
  bool allows(CollaborationCapability capability) => const {
    CollaborationCapability.fileRead,
    CollaborationCapability.audio,
    CollaborationCapability.display,
  }.contains(capability);
  @override
  Future<void> setVolume(int level, {bool remember = true}) async {
    volume = level;
    if (level > 0) lastAudibleVolume = level;
  }

  @override
  Future<VideoQuality> changeQuality(VideoQuality value) async =>
      appliedQuality = value;
  @override
  void release() {}
}

class _DiagnosticBackend extends Fake implements NativeCollaboration {
  _DiagnosticBackend(this.engine, this.chroma444);

  final String engine;
  final bool chroma444;
  (int, int) sentSize = const (1920, 1080);
  bool reportRemoteHardware = true;
  int diagnosticCalls = 0, controlRequests = 0;

  @override
  Map<String, Object?> inspect(int viewer) => {
    'transport_engine': engine,
    'system': menuLocalSystem,
    'render_backend': 'gpu_native',
    if (engine == 'webrtc') ...{
      'native_fallback_reason': 'first_frame_timeout',
      'native_diagnostic': {
        'code': 'ice_receive_closed',
        'detail': 'buffer: closed',
      },
    },
    'local_root': 'private-file-path',
    'tasks': [
      {'name': 'private-file'},
    ],
    'session': {
      'media': {
        if (engine == 'native-udp-v1') 'loss_rate_permille': 0,
        'codec_implementation': 'VideoToolbox',
        'chroma_444': chroma444,
        'color_conversion': chroma444
            ? 'YUV 4:4:4 · BT.709 全色域'
            : 'NV12 · BT.709 Full (0–255)',
        'still_rgb': true,
      },
    },
  };

  @override
  Future<Map<String, Object?>> remote(
    int viewer,
    String kind, {
    Map<String, Object?> fields = const {},
    bool remember = false,
  }) async {
    expect(kind, 'diagnostics');
    diagnosticCalls++;
    return {
      'ok': {
        'media': {
          'source_size': {'width': 1920, 'height': 1080},
          'frame_size': {'width': sentSize.$1, 'height': sentSize.$2},
          'bitrate_ceiling_bps': 24000000,
          if (reportRemoteHardware) ...{
            'codec_implementation': 'Media Foundation HEVC Main 4:2:0',
            'capture_backend': 'DXGI Desktop Duplication',
            'display_scale_percent': 125,
            'hdr': false,
            'system': menuRemoteSystem,
          },
        },
      },
    };
  }

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    expect(request, {'operation': 'request_control'});
    controlRequests++;
    return const {};
  }
}

Future<void> _showPopovers(
  WidgetTester tester,
  _DiagnosticSession session, {
  VoidCallback? onRemoteTap,
}) async {
  final controller = SessionPopoverController(focusRemote: () {});
  var paused = false;
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexDeskTheme(Brightness.light),
      home: Scaffold(
        body: NdToastOverlay(
          child: StatefulBuilder(
            builder: (context, update) => Focus(
              autofocus: true,
              onKeyEvent: (_, event) => controller.handleEscape(event)
                  ? KeyEventResult.handled
                  : KeyEventResult.ignored,
              child: Column(
                children: [
                  Row(
                    children: [
                      TapRegion(
                        groupId: controller.tapGroup,
                        child: NdButton(
                          onPressed: controller.toggleDiagnostics,
                          child: const Text('打开诊断'),
                        ),
                      ),
                      TapRegion(
                        groupId: controller.tapGroup,
                        child: NdButton(
                          onPressed: controller.toggleSecurity,
                          child: const Text('打开安全状态'),
                        ),
                      ),
                      const Text('工具栏空白'),
                    ],
                  ),
                  Expanded(
                    child: SessionPopovers(
                      controller: controller,
                      session: session,
                      paused: paused,
                      onToggleControl: () => update(() => paused = !paused),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onRemoteTap,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}
