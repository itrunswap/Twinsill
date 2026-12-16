import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/mac_permission_panel.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/session_permissions.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/receiver_diagnostics.dart';
import 'package:twinsill_desktop/settings/feedback_page.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

class _Desktop extends Fake implements NativeDesktop {
  Map<String, Object?> settings = const DesktopSettings().toJson();

  @override
  bool get supportsDirectory => true;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] == 'save_desktop_preferences') {
      settings = request['settings'] as Map<String, Object?>;
    }
    return settings;
  }
}

class _Input extends Fake implements IOSink {
  _Input(this.command);
  final void Function(Map<String, Object?>) command;

  @override
  Future<void> get done => Future.value();

  @override
  Future<void> close() async {}

  @override
  void writeln([Object? obj = '']) =>
      command(jsonDecode(obj as String) as Map<String, Object?>);
}

class _Receiver extends Fake implements Process {
  _Receiver({
    bool ready = true,
    this.permissions,
    this.crashOnApply = false,
    this.brokenInput = false,
  }) {
    if (ready) {
      emit({
        'event': 'ready',
        'managed': true,
        'code': 'aBc123',
        'supports_permission_status': permissions != null,
      });
    }
  }

  final bool crashOnApply;
  MacPermissionStatus? permissions;
  int checks = 0;
  final bool brokenInput;
  final _events = StreamController<List<int>>();
  final _status = Completer<int>();
  bool stopped = false;
  final decisions = <Map<String, Object?>>[];
  final applied = <Map<String, Object?>>[];
  final statusQueries = <int>[];
  final refreshed = <String>[];
  bool delaySave = false;

  void emit(Map<String, Object?> event) =>
      _events.add(utf8.encode('${jsonEncode(event)}\n'));

  void finish(int code) {
    _status.complete(code);
    unawaited(_events.close());
  }

  @override
  Future<int> get exitCode => _status.future;

  @override
  Stream<List<int>> get stdout => _events.stream;

  @override
  Stream<List<int>> get stderr => Stream.value(utf8.encode('private path'));

  @override
  late final IOSink stdin = _Input((command) {
    if (command['command'] == 'stop') {
      if (brokenInput) throw StateError('closed pipe');
      stopped = true;
      finish(0);
    } else if (command['command'] == 'decide') {
      decisions.add(command);
    } else if (command['command'] == 'permission_status') {
      checks++;
      emit({
        'event': 'permission_status',
        'request': command['request'],
        'recording': permissions?.recording,
        'accessibility': permissions?.accessibility,
      });
    } else if (command['command'] == 'settings_status') {
      statusQueries.add(command['request'] as int);
    } else if (command['command'] == 'refresh_source') {
      refreshed.add(command['source'] as String);
      emit({'event': 'settings_result', 'request': command['request']});
    } else if (command['command'] == 'apply_settings') {
      if (crashOnApply) {
        finish(-6);
        return;
      }
      final config = command['config'] as Map<String, Object?>;
      applied.add(config);
      if (delaySave && config['save'] == true) return;
      emit({
        'event': 'settings_result',
        'request': config['request'],
        'settings': config['settings'],
        'endpoint': '127.0.0.1:53980',
      });
    }
  });
}

void main() {
  const neither = (recording: false, accessibility: false);
  const screenOnly = (recording: true, accessibility: false);
  const both = (recording: true, accessibility: true);

  Widget permissionPanel(HostController host, {bool settings = false}) =>
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(
          body: SizedBox(
            width: 305,
            child: MacPermissionPanel(host: host, settings: settings),
          ),
        ),
      );

  testWidgets('Mac guides one grant at a time and rechecks on resume', (
    tester,
  ) async {
    final receiver = _Receiver(permissions: neither);
    final requests = <MacPermission?>[];
    final opened = <MacPermission>[];
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => receiver,
      listSources: () async => receiver.permissions!.recording
          ? (
              sources: const [HostSource('screen:7', 'Main')],
              recordingDenied: false,
            )
          : (sources: const <HostSource>[], recordingDenied: true),
      permissions: (permission) async {
        requests.add(permission);
        if (permission == MacPermission.recording) {
          receiver.permissions = screenOnly;
        }
        return receiver.permissions!;
      },
      openPrivacy: (permission) async {
        opened.add(permission);
        return true;
      },
    );
    await host.initialize();
    await tester.pumpWidget(permissionPanel(host));
    await tester.pump();
    expect(receiver.checks, 1);
    expect(requests, isEmpty);
    expect(opened, isEmpty);
    expect(find.text('设置录屏'), findsOneWidget);
    expect(find.text('设置辅助功能'), findsOneWidget);
    await tester.tap(find.text('稍后设置'));
    await tester.pump();
    expect(find.text('设置录屏'), findsNothing);
    await tester.tap(find.text('继续设置'));
    await tester.pump();
    await tester.tap(find.text('设置录屏'));
    await tester.pumpAndSettle();
    expect(requests, [MacPermission.recording]);
    expect(opened, isEmpty);
    expect(find.text('设置录屏'), findsNothing);
    expect(find.text('设置辅助功能'), findsOneWidget);
    expect(receiver.refreshed, ['screen:7']);
    await tester.tap(find.text('设置辅助功能'));
    await tester.pumpAndSettle();
    expect(requests, [MacPermission.recording, MacPermission.accessibility]);
    expect(opened, [MacPermission.accessibility]);
    expect(host.issue, isNull);
    receiver.permissions = both;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(host.permissionStatus, both);
    expect(host.needsPermissionSetup, isFalse);
    expect(find.text('设置辅助功能'), findsNothing);
    await tester.pumpWidget(permissionPanel(host, settings: true));
    expect(find.text('录屏与辅助功能均已授权。'), findsOneWidget);
    receiver.permissions = neither;
    await tester.tap(find.text('检查系统权限'));
    await tester.pumpAndSettle();
    expect(find.text('设置录屏'), findsOneWidget);
    expect(receiver.refreshed.last, '');
    expect(requests, hasLength(2));
    host.dispose();
    await tester.pump();
  });

  testWidgets('Mac uses the live receiver even after helper grants', (
    tester,
  ) async {
    final receiver = _Receiver(permissions: screenOnly);
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => receiver,
      permissions: (permission) async => both,
    );
    await host.initialize();
    await tester.pump();
    await host.checkSystemPermissions(request: MacPermission.accessibility);
    expect(host.permissionStatus, screenOnly);
    expect(host.permissionIssue, contains('重新打开'));
    receiver.permissions = null;
    await host.checkSystemPermissions();
    expect(host.permissionStatus, isNull);
    expect(host.permissionIssue, contains('无法确认'));
    expect(host.issue, isNull);
    receiver.permissions = both;
    await host.checkSystemPermissions();
    expect(host.permissionIssue, isNull);
    expect(host.needsPermissionSetup, isFalse);
    host.dispose();
    await tester.pump();
  });

  testWidgets('Mac outgoing only stays passive until receiving is enabled', (
    tester,
  ) async {
    final desktop = _Desktop()
      ..settings = const DesktopSettings(
        idReceiveDisabled: true,
        lanAllowed: false,
        permissions: DesktopPermissions(incoming: SessionPermissions.viewing),
      ).toJson();
    final receiver = _Receiver(permissions: screenOnly);
    final requests = <MacPermission?>[];
    final host = HostController.withReceiver(
      desktop,
      platform: 'macos',
      startReceiver: () async => receiver,
      permissions: (item) async {
        requests.add(item);
        return both;
      },
    );
    await host.initialize();
    await tester.pump();
    expect(receiver.checks, 0);
    expect(host.needsPermissionSetup, isFalse);
    expect(
      await host.saveSettings(host.settings.withLanListener(lanAllowed: true)),
      isNull,
    );
    await tester.pump();
    expect(receiver.checks, 1);
    expect(host.needsPermissionSetup, isFalse);
    await host.checkSystemPermissions(request: MacPermission.accessibility);
    expect(requests, isEmpty);
    expect(
      await host.saveSettings(
        host.settings.withLanListener(permissions: const DesktopPermissions()),
      ),
      isNull,
    );
    await tester.pump();
    expect(host.needsPermissionSetup, isTrue);
    expect(requests, isEmpty);
    host.dispose();
    await tester.pump();
  });

  testWidgets(
    'Mac ignores a stale probe and a prompt completed after shutdown',
    (tester) async {
      final first = Completer<MacPermissionStatus>();
      final requested = Completer<MacPermissionStatus>();
      final calls = <MacPermission?>[];
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async => _Receiver(),
        permissions: (request) async {
          calls.add(request);
          if (request != null) return requested.future;
          if (calls.length == 1) return first.future;
          return screenOnly;
        },
      );
      await host.initialize();
      await host.checkSystemPermissions();
      first.complete(both);
      await tester.pump();
      expect(host.permissionStatus, screenOnly);
      final pending = host.checkSystemPermissions(
        request: MacPermission.accessibility,
      );
      await host.checkSystemPermissions(request: MacPermission.accessibility);
      expect(calls, [null, null, MacPermission.accessibility]);
      host.dispose();
      requested.complete(both);
      await pending;
      await tester.pump();
      expect(calls, hasLength(3));
    },
  );

  for (final enabling in [true, false]) {
    testWidgets(
      'late LAN ${enabling ? 'enable' : 'disable'} reconciles only its own revision',
      (tester) async {
        final desktop = _Desktop()
          ..settings = DesktopSettings(
            lanAllowed: !enabling,
            idReceiveDisabled: true,
          ).toJson();
        final process = _Receiver()..delaySave = true;
        final host = HostController.withReceiver(
          desktop,
          platform: 'windows',
          startReceiver: () async => process,
        );
        await host.initialize();
        final previous = host.settings;
        final update = host.saveSettings(
          previous.withLanListener(lanAllowed: enabling),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 12));
        expect(await update, contains('正在确认'));
        final last = process.applied.last;
        expect(process.statusQueries, [last['request']]);
        expect(host.confirmingSettings, isTrue);
        expect(host.applying, isTrue);
        expect(await host.saveSettings(previous), isNotNull);
        final reply = {
          'event': 'settings_result',
          'request': last['request'],
          'settings': last['settings'],
          'endpoint': enabling ? '127.0.0.1:53980' : null,
        };
        await tester.pump(const Duration(seconds: 1));
        process.emit(reply);
        await tester.pump(const Duration(seconds: 30));
        expect(host.settings.lanAllowed, enabling);
        expect(host.endpoint, reply['endpoint']);
        expect(host.applying, isFalse);
        expect(host.issue, isNull);
        expect(process.applied, hasLength(2));
        process.delaySave = false;
        expect(await host.saveSettings(previous), isNull);
        process.emit(reply);
        await tester.pump();
        expect(host.settings.lanAllowed, !enabling);
        host.dispose();
        await tester.pump();
      },
    );
  }

  testWidgets(
    'restarting after an uncertain save reads persisted listener policy before binding',
    (tester) async {
      final desktop = _Desktop();
      final process = _Receiver()..delaySave = true;
      var starts = 0;
      final host = HostController.withReceiver(
        desktop,
        platform: 'windows',
        startReceiver: () async => starts++ == 0 ? process : _Receiver(),
      );
      await host.initialize();
      final off = host.settings.withLanListener(
        lanAllowed: false,
        idReceiveDisabled: true,
      );
      final update = host.saveSettings(off);
      await tester.pump();
      await tester.pump(const Duration(seconds: 12));
      expect(await update, contains('正在确认'));
      desktop.settings = off.toJson();
      process.finish(15);
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      expect(starts, 1);
      expect(host.settings.lanAllowed, isFalse);
      expect(host.confirmingSettings, isFalse);
      host.dispose();
    },
  );

  testWidgets(
    'failed discovery preserves a pinned screen until removal is confirmed',
    (tester) async {
      final desktop = _Desktop()
        ..settings = const DesktopSettings(source: 'screen:1').toJson();
      final process = _Receiver();
      const first = HostSource('screen:1', 'one');
      List<HostSource>? screens = [first];
      var denied = false;
      final host = HostController.withReceiver(
        desktop,
        platform: 'windows',
        startReceiver: () async => process,
        listSources: () async => screens == null
            ? null
            : (sources: screens, recordingDenied: denied),
      );
      await host.initialize();
      expect(process.applied.single['source'], first.id);
      screens = null;
      await host.refreshDevices();
      expect(host.sources, [first]);
      expect(host.sourceIssue, contains('无法获取'));
      expect(process.refreshed, isEmpty);
      screens = [first];
      await tester.pump(const Duration(seconds: 15));
      expect(host.sourceIssue, isNull);
      expect(process.refreshed, [first.id]);
      process.refreshed.clear();
      screens = [const HostSource('screen:2', 'two')];
      await host.refreshDevices();
      expect(host.sourceIssue, contains('指定的显示器'));
      expect(process.refreshed, ['']);
      screens = [first];
      await host.refreshDevices();
      expect(host.sourceIssue, isNull);
      expect(process.refreshed, ['', first.id]);
      denied = true;
      screens = [];
      await host.refreshDevices();
      expect(process.refreshed.last, '');
      expect(host.sourceIssue, contains('系统未授权'));
      denied = false;
      await host.refreshDevices();
      expect(host.sourceIssue, contains('指定的显示器'));
      host.dispose();
      await tester.pump();
    },
  );

  Map<String, Object?> stage(String code, {int id = 1, bool video = true}) => {
    'event': 'session_stage',
    'stage': code,
    'engine': 'native_udp',
    'request': id,
    'video_enabled': video,
    'elapsed_ms': 12,
    'detail': '/Users/private',
    'peer': '10.8.1.9',
  };

  test(
    'feedback separates concurrent attempts and exports only known codes',
    () {
      final log = ReceiverDiagnostics()
        ..add(stage('approved', id: 1234))
        ..add(stage('approved', id: 5678, video: false))
        ..add(stage('route_direct', id: 1234))
        ..add(stage('control_ready', id: 5678, video: false))
        ..add(stage('cursor_arrow_missing', id: 1234))
        ..add(stage('cursor_embedded', id: 1234))
        ..add(stage('first_frame_confirmed', id: 1234))
        ..add(stage('untrusted', id: 1234))
        ..add(stage('approved')..['engine'] = 'untrusted')
        ..add(stage('approved')..['elapsed_ms'] = -1)
        ..add(stage('receiver_exited', id: 1234));
      addTearDown(log.dispose);
      expect(log.stages.map((s) => s.attempt), [1, 2, 1, 2, 1, 1, 1]);
      expect(log.stages[3].summary, contains('文件'));
      expect(log.stages.last.summary, contains('主控已确认首帧'));
      final report = sanitizedDesktopDiagnostics(
        platform: 'macos',
        version: null,
        receiverReady: true,
        directoryStatus: null,
        history: const [],
        receiverStages: log.stages,
      );
      final json = jsonEncode(report['receiver_stages']);
      for (final secret in [
        'untrusted',
        '/Users',
        '10.8.1.9',
        '1234',
        '5678',
      ]) {
        expect(json, isNot(contains(secret)));
      }
      for (var i = 0; i < 100; i++) {
        log.add(stage('approved', id: i + 20));
      }
      expect(log.stages, hasLength(48));
    },
  );

  testWidgets(
    'startup is revocable and a crash preserves the last observed stage',
    (tester) async {
      final receivers = <_Receiver>[];
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async {
          receivers.add(_Receiver());
          return receivers.last;
        },
      );
      await host.initialize();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: FeedbackPage(host: host)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('暂无会话事件。'), findsOneWidget);
      String? visibleStages() =>
          tester.widget<SelectableText>(find.byType(SelectableText)).data;
      const details = {'request': 1, 'peer': '10.1.0.1', 'grant': 'view'};
      receivers.single
        ..emit(stage('approved'))
        ..emit({'event': 'starting', ...details})
        ..emit(stage('route_relay'))
        ..emit(stage('cursor_init'));
      await tester.pumpAndSettle();
      expect(host.incomingStarting, isTrue);
      expect(host.peer, details['peer']);
      expect(visibleStages(), contains('正在初始化光标'));
      expect(find.text('暂无会话事件。'), findsNothing);
      receivers.single.finish(-6);
      await tester.pumpAndSettle();
      expect(host.receiverExitStatus, 'signal 6');
      expect(visibleStages(), contains('接收程序异常退出'));
      expect(host.peer, isNull);
      expect(host.incomingStarting, isFalse);
      expect(host.receiverStages.map((s) => s.code), [
        'approved',
        'route_relay',
        'cursor_init',
        'receiver_exited',
      ]);
      await tester.pump(const Duration(seconds: 5));
      expect(receivers, hasLength(2));
      receivers.last
        ..emit(stage('approved'))
        ..emit({'event': 'starting', ...details})
        ..emit(stage('first_frame_confirmed'))
        ..emit({'event': 'active', ...details})
        ..emit(stage('control_ready'));
      await tester.pump();
      expect(host.receiverStages.last.attempt, 2);
      expect(host.incomingStarting, isFalse);
      expect(host.peer, details['peer']);
      host.clearReceiverDiagnostics();
      await tester.pump();
      expect(find.text('暂无会话事件。'), findsOneWidget);
      expect(host.receiverExitStatus, isNull);
      expect(host.receiverStages, isEmpty);
      expect(host.peer, details['peer']);
      await tester.pumpWidget(const SizedBox.shrink());
      host.dispose();
      await tester.pump();
    },
  );

  testWidgets('closing during a broken pipe does not restart the helper', (
    tester,
  ) async {
    final receiver = _Receiver(brokenInput: true);
    var launches = 0;
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async {
        launches++;
        return receiver;
      },
    );
    await host.initialize();
    host.dispose();
    receiver.finish(-6);
    await tester.pump(const Duration(seconds: 30));
    expect(launches, 1);
  });

  testWidgets('manual desktop viewing is bounded before saving a trust grant', (
    tester,
  ) async {
    final receiver = _Receiver();
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => receiver,
    );
    await host.initialize();
    const event = {
      'event': 'request',
      'peer': '10.0.0.1',
      'request_input': true,
      'can_input': false,
      'displays': true,
      'capabilities': 63,
      'controller': 'trusted-candidate',
    };
    receiver.emit({...event, 'request': 1});
    await tester.pump();
    final unavailable = host.request!;
    expect(unavailable.controlNotice, contains('辅助功能'));
    expect(unavailable.canControl, isFalse);
    host.decide(
      unavailable,
      'view',
      capabilities: 255,
      rememberController: true,
    );
    expect(receiver.decisions.single, {
      'command': 'decide',
      'request': 1,
      'decision': 'view',
      'capabilities': 1,
      'remember_controller': true,
    });
    receiver.emit({'event': 'request_closed', 'request': 1});
    receiver.emit({
      ...event,
      'request': 2,
      'can_input': true,
      'capabilities': 62,
    });
    await tester.pump();
    expect(host.request!.canControl, isTrue);
    host.decide(host.request!, 'view', capabilities: 63);
    expect(receiver.decisions.last, {
      'command': 'decide',
      'request': 2,
      'decision': 'view',
    });
    receiver.emit({'event': 'request_closed', 'request': 2});
    host.settings = const DesktopSettings(
      permissions: DesktopPermissions(incoming: SessionPermissions.viewing),
    );
    receiver.emit({...event, 'request': 3, 'can_input': true});
    await tester.pump();
    expect(host.request!.canControl, isFalse);
    expect(host.request!.controlNotice, contains('本机已关闭'));
    host.decide(
      host.request!,
      'control',
      capabilities: 63,
      rememberController: true,
    );
    expect(receiver.decisions.last, {
      'command': 'decide',
      'request': 3,
      'decision': 'deny',
    });
    host.dispose();
    await tester.pump();
  });

  testWidgets(
    'approval uses the receiver input reason and supports older receivers',
    (tester) async {
      final receiver = _Receiver();
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async => receiver,
      );
      await host.initialize();
      for (final (request, reason, displays, expected) in [
        (1, 'input_disabled', true, '本机已关闭'),
        (2, 'input_requires_screen', false, '选择具体显示器'),
        (3, 'input_unavailable', true, '辅助功能'),
        (4, null, false, '选择具体显示器'),
        (5, null, true, '辅助功能'),
        (6, null, true, null),
      ]) {
        receiver.emit({
          'event': 'request',
          'request': request,
          'peer': '127.0.0.1',
          'request_input': expected != null,
          'can_input': false,
          'displays': displays,
          'input_notice': ?reason,
        });
        await tester.pump();
        expect(host.request!.canControl, isFalse);
        expect(
          host.request!.controlNotice,
          expected == null ? isNull : contains(expected),
        );
        receiver.emit({'event': 'request_closed', 'request': request});
      }
      host.dispose();
      await tester.pump();
    },
  );

  testWidgets('file consent and terminal consent never inherit desktop trust', (
    tester,
  ) async {
    final receiver = _Receiver();
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'windows',
      startReceiver: () async => receiver,
    );
    await host.initialize();
    for (final (request, requested, granted) in [
      (1, 12, 12),
      (2, 128, 128),
      (3, 66, 64),
    ]) {
      receiver.emit({
        'event': 'request',
        'request': request,
        'peer': '127.0.0.1',
        'video_enabled': request == 3,
        'capabilities': requested,
        'controller': 'candidate',
        if (request == 2)
          'delivery': [
            ['hello.txt', 4],
          ],
      });
      await tester.pump();
      host.decide(
        host.request!,
        'view',
        capabilities: 255,
        rememberController: true,
        saveTo: 'test-inbox',
      );
      expect(receiver.decisions.last, {
        'command': 'decide',
        'request': request,
        'decision': 'view',
        'capabilities': granted,
        if (request == 2) 'save_to': 'test-inbox',
      });
      receiver.emit({'event': 'request_closed', 'request': request});
    }
    host.dispose();
    await tester.pump();
  });

  testWidgets('only the current receiver can accept a recycled request ID', (
    tester,
  ) async {
    final receivers = <_Receiver>[];
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async {
        receivers.add(_Receiver());
        return receivers.last;
      },
    );
    await host.initialize();
    const event = {
      'event': 'request',
      'request': 1,
      'peer': '10.0.0.1',
      'request_input': true,
      'can_input': true,
      'displays': true,
    };
    receivers.single.emit(event);
    await tester.pump();
    final previous = host.request!;
    receivers.single.finish(-6);
    await tester.pump();
    expect(host.request, isNull);
    await tester.pump(const Duration(seconds: 5));
    expect(receivers, hasLength(2));
    receivers.last.emit(event);
    await tester.pump();
    final current = host.request!;
    expect(current.canControl, isTrue);
    host.decide(previous, 'control', rememberController: true);
    host.decide(previous, 'deny');
    expect(receivers.last.decisions, isEmpty);
    host.decide(current, 'control');
    expect(receivers.last.decisions.single, {
      'command': 'decide',
      'request': 1,
      'decision': 'control',
    });
    host.dispose();
    await tester.pump();
  });

  testWidgets('macOS bounds crashes across ready events and manual recovery', (
    tester,
  ) async {
    final receivers = <_Receiver>[];
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async {
        receivers.add(_Receiver());
        return receivers.last;
      },
    );
    await host.initialize();
    // Crash one second before a network refresh. Polling must honor backoff.
    await tester.pump(const Duration(seconds: 14));
    receivers.single.finish(-6);
    await tester.pump();
    expect(host.receiverExitStatus, 'signal 6');
    expect(host.issue, contains('SIGABRT'));
    expect(host.issue, contains('5 秒后自动重试'));
    expect(host.issue, isNot(contains('private path')));
    expect(host.code, isNull);
    await tester.pump(const Duration(seconds: 4));
    expect(receivers, hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(receivers, hasLength(2));
    expect(host.code, 'aBc123');
    expect(host.issue, isNull);

    receivers.last.finish(-11);
    await tester.pump();
    expect(host.receiverExitStatus, 'signal 11');
    expect(host.issue, contains('SIGSEGV'));
    expect(host.issue, contains('自动重试已暂停'));
    await host.saveSettings(host.settings.withLanListener(port: 54001));
    await tester.pump(const Duration(minutes: 3));
    expect(host.settings.port, 54001);
    expect(receivers, hasLength(2));
    expect(host.issue, contains('自动重试已暂停'));

    await host.saveSettings(host.settings.withLanListener(lanAllowed: false));
    expect(receivers, hasLength(2));
    await host.saveSettings(host.settings.withLanListener(lanAllowed: true));
    expect(receivers, hasLength(3));
    expect(host.issue, isNull);
    receivers.last.finish(23);
    await tester.pump();
    expect(host.receiverExitStatus, 'exit 23');
    expect(host.issue, contains('5 秒后自动重试'));
    host.dispose();
    await tester.pump(const Duration(seconds: 20));
    expect(receivers, hasLength(3));
  });

  testWidgets('macOS startup faults count before ready and during apply', (
    tester,
  ) async {
    var attempts = 0;
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async {
        if (++attempts == 1) return _Receiver(ready: false)..finish(-6);
        return _Receiver(crashOnApply: true);
      },
    );
    await host.initialize();
    expect(host.issue, contains('5 秒后自动重试'));
    await tester.pump(const Duration(seconds: 5));
    expect(host.issue, contains('自动重试已暂停'));
    expect(host.receiverExitStatus, 'signal 6');
    await tester.pump(const Duration(minutes: 1));
    expect(attempts, 2);
    host.dispose();
  });

  for (final lan in [true, false]) {
    testWidgets(
      're-enabling ${lan ? 'LAN' : 'ID'} restarts with both modes configured',
      (tester) async {
        var attempts = 0;
        final host = HostController.withReceiver(
          _Desktop(),
          defaultDirectory: 'https://directory.example.test',
          platform: 'macos',
          startReceiver: () async => _Receiver(crashOnApply: ++attempts <= 2),
        );
        await host.initialize();
        await tester.pump(const Duration(seconds: 5));
        expect(host.issue, contains('自动重试已暂停'));
        final enabled = host.settings;
        final disabled = lan
            ? enabled.withLanListener(lanAllowed: false)
            : enabled.withLanListener(idReceiveDisabled: true);
        await host.saveSettings(disabled);
        await tester.pump(const Duration(seconds: 25));
        expect(attempts, 2);
        await host.saveSettings(enabled);
        expect(attempts, 3);
        expect(host.issue, isNull);
        host.dispose();
        await tester.pump();
      },
    );
  }

  testWidgets(
    'applying deferred settings on exit never skips the retry delay',
    (tester) async {
      final desktop = _Desktop()
        ..settings = const DesktopSettings(idReceiveDisabled: true).toJson();
      final first = _Receiver();
      var attempts = 0;
      final host = HostController.withReceiver(
        desktop,
        defaultDirectory: 'https://directory.example.test',
        platform: 'macos',
        startReceiver: () async => attempts++ == 0 ? first : _Receiver(),
      );
      await host.initialize();
      first.emit({
        'event': 'active',
        'request': 4,
        'peer': '10.0.0.1',
        'grant': 'view',
      });
      await tester.pump();
      await host.saveSettings(
        host.settings.withLanListener(port: 54002, idReceiveDisabled: false),
        afterSession: true,
      );
      expect(host.hasDeferredSettings, isTrue);
      first.finish(-6);
      await tester.pump();
      expect(host.hasDeferredSettings, isFalse);
      expect(host.settings.port, 54002);
      expect(host.peer, isNull);
      expect(attempts, 1);
      await tester.pump(const Duration(seconds: 5));
      expect(attempts, 2);
      host.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'startup timeout counts exactly once even when stop closes stdout',
    (tester) async {
      final children = <_Receiver>[];
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async {
          children.add(_Receiver(ready: false));
          return children.last;
        },
      );
      final initialized = host.initialize();
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      await initialized;
      expect(children.single.stopped, isTrue);
      expect(host.issue, contains('5 秒后自动重试'));
      await tester.pump(const Duration(seconds: 14));
      expect(children, hasLength(2));
      expect(children.last.stopped, isTrue);
      expect(host.issue, contains('自动重试已暂停'));
      host.dispose();
    },
  );

  testWidgets('Windows keeps its existing fault format and retry policy', (
    tester,
  ) async {
    var attempts = 0;
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'windows',
      startReceiver: () async {
        attempts++;
        return _Receiver(ready: false)..finish(0xc0000005);
      },
    );
    await host.initialize();
    expect(host.receiverExitStatus, '0xC0000005');
    expect(host.issue, contains('稍后将自动重试'));
    await tester.pump(const Duration(seconds: 14));
    expect(attempts, 1);
    await tester.pump(const Duration(seconds: 20));
    expect(attempts, 2);
    expect(host.issue, contains('自动重试已暂停'));
    await host.saveSettings(host.settings);
    expect(attempts, 3);
    host.dispose();
  });

  testWidgets('a stable lifetime restores one retry and disabling cancels it', (
    tester,
  ) async {
    final receivers = <_Receiver>[];
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async {
        receivers.add(_Receiver());
        return receivers.last;
      },
    );
    await host.initialize();
    receivers.single.finish(-6);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(minutes: 2));
    receivers.last.finish(-6);
    await tester.pump();
    expect(host.issue, contains('5 秒后自动重试'));
    await host.saveSettings(host.settings.withLanListener(lanAllowed: false));
    await tester.pump(const Duration(minutes: 1));
    expect(receivers, hasLength(2));
    host.dispose();
  });

  testWidgets('normal exit during a network probe cannot revive the agent', (
    tester,
  ) async {
    final probe = Completer<List<String>>();
    final first = _Receiver();
    var attempts = 0;
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      interfaces: () async => attempts == 0 ? ['127.0.0.1'] : probe.future,
      startReceiver: () async => attempts++ == 0 ? first : _Receiver(),
    );
    await host.initialize();
    await tester.pump(const Duration(seconds: 15));
    first.finish(0);
    await tester.pump();
    probe.complete(['127.0.0.1']);
    await tester.pump(const Duration(minutes: 1));
    expect(host.receiverExitStatus, isNull);
    expect(host.issue, contains('已退出'));
    expect(attempts, 1);
    host.dispose();
  });

  testWidgets('disposing a pending startup stops the child before ready', (
    tester,
  ) async {
    final child = _Receiver(ready: false);
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => child,
    );
    final initialized = host.initialize();
    await tester.pump();
    host.dispose();
    await initialized;
    expect(child.stopped, isTrue);
  });
}
