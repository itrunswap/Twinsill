import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/assist_page.dart';
import 'package:twinsill_desktop/assist/enrollment_dialog.dart';
import 'package:twinsill_desktop/assist/mac_permission_panel.dart';
import 'package:twinsill_desktop/connection/desktop_maintenance.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/session_permissions.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/receiver_diagnostics.dart';
import 'package:twinsill_desktop/settings/feedback_page.dart';
import 'package:twinsill_desktop/settings/settings_page.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/host_file_access_bar.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

class _Desktop extends Fake implements NativeDesktop {
  Map<String, Object?> settings = const DesktopSettings().toJson();
  final trusted = <Map<String, Object?>>[];
  String? healthyDirectory;
  bool reviewPending = false;
  bool failDismiss = false;
  final filePeerCodes = <String>[];
  Future<void> Function(String)? writeFilePeer;

  @override
  bool get supportsDirectory => true;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] == 'access_review_pending') return reviewPending;
    if (request['operation'] == 'acknowledge_access_review') {
      if (failDismiss) throw StateError('write failed');
      reviewPending = false;
      return null;
    }
    if (request['operation'] == 'set_file_transfer_peer') {
      final code = request['code'] as String;
      await writeFilePeer?.call(code);
      filePeerCodes.add(code);
      return null;
    }
    if (request['operation'] == 'directory_health') {
      return request['origin'] == healthyDirectory ? 'ready' : 'unreachable';
    }
    if (request['operation'] == 'trusted_devices') return trusted;
    if (request['operation'] == 'revoke_trusted_device') {
      trusted.removeWhere(
        (device) =>
            device['scope'] == request['scope'] &&
            device['identity'] == request['identity'],
      );
      return null;
    }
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
  final stoppedFileSessions = <int>[];
  final changes = <Map<String, Object?>>[];
  final applied = <Map<String, Object?>>[];
  final statusQueries = <int>[];
  final refreshed = <String>[];
  int? directoryGeneration;
  final enrollments = <Map<String, Object?>>[];
  bool delayEnrollmentPresence = false;
  void Function()? beforeEnrollmentReply;
  bool delaySave = false;
  Completer<MacPermissionStatus>? nextPermissionCheck;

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
    } else if (command['command'] == 'set_quick_files') {
      changes.add(command);
    } else if (command['command'] == 'stop_file_access') {
      stoppedFileSessions.add(command['session'] as int);
    } else if (command['command'] == 'permission_status') {
      checks++;
      if (nextPermissionCheck case final pending?) {
        nextPermissionCheck = null;
        unawaited(
          pending.future.then(
            (result) => emit({
              'event': 'permission_status',
              'request': command['request'],
              'recording': result.recording,
              'accessibility': result.accessibility,
            }),
          ),
        );
        return;
      }
      emit({
        'event': 'permission_status',
        'request': command['request'],
        'recording': permissions?.recording,
        'accessibility': permissions?.accessibility,
      });
    } else if (command['command'] == 'enroll_directory') {
      expect(command['request'], isA<int>());
      enrollments.add(command);
      beforeEnrollmentReply?.call();
      emit({
        'event': 'settings_result',
        'request': command['request'],
        'ok': true,
      });
      if (delayEnrollmentPresence) return;
      emit({
        'event': 'directory',
        'generation': directoryGeneration,
        'status': 'connecting',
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
        'generation': directoryGeneration,
        'endpoint': '127.0.0.1:53980',
      });
    }
  });
}

void main() {
  test(
    'managed receiver excludes enrollment keys and preserves its environment',
    () {
      const parent = {
        'NEXDESK_ENROLLMENT_KEY': 'directory-a-marker',
        'NexDesk_Enrollment_Key': 'mixed-case-marker',
        'PATH': '/bin',
        'NEXDESK_DATA_DIR': 'test-data',
      };
      const expected = {'PATH': '/bin', 'NEXDESK_DATA_DIR': 'test-data'};
      expect(HostController.managedEnvironment(parent), expected);
      expect(HostController.managedEnvironment(expected), expected);
      expect(HostController.managedEnvironment(const {}), isEmpty);
    },
  );

  testWidgets('first-use review shows the current grants until acknowledged', (
    tester,
  ) async {
    final desktop = _Desktop()..reviewPending = true;
    final host = HostController.withReceiver(
      desktop,
      platform: 'windows',
      startReceiver: () async => _Receiver(),
    );
    await host.initialize();
    await tester.binding.setSurfaceSize(const Size(560, 520));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: host,
            builder: (_, _) => AssistPage(
              host: host,
              validator: null,
              connecting: false,
              active: true,
              onConnect: (_, _) async {},
              onReceiverChanged: (_) async {},
              onSettings: () {},
              onSecurity: () => opened = true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final text in ['无需本机再次同意', '允许控制键鼠', '全部目录', '覆盖、改名和删除', '远程终端已关闭']) {
      expect(find.textContaining(text), findsOneWidget);
    }
    await tester.tap(find.text('调整来访权限'));
    expect(opened, isTrue);
    expect(desktop.reviewPending, isTrue);
    desktop.failDismiss = true;
    expect(await host.acknowledgeAccessReview(), isFalse);
    expect(host.showAccessReview, isTrue);
    desktop.failDismiss = false;
    expect(
      await host.saveSettings(
        const DesktopSettings(
          approvalPolicy: ApprovalPolicy.trustedDevices,
          permissions: DesktopPermissions(incoming: SessionPermissions.viewing),
        ),
      ),
      isNull,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('文件管理已关闭'), findsOneWidget);
    expect(find.textContaining('不允许控制键鼠'), findsOneWidget);
    expect(find.textContaining('全部目录'), findsNothing);
    expect(find.textContaining('无需本机再次同意'), findsNothing);
    final saved = desktop.settings;
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.text('调整来访权限'), findsNothing);
    expect(desktop.reviewPending, isFalse);
    expect(desktop.settings, saved);
    await tester.pumpWidget(const SizedBox.shrink());
    host.dispose();
    await tester.pump();
  });

  for (final status in [
    'enrollment_required',
    'enrollment_invalid',
    'enrollment_retry',
  ]) {
    testWidgets('enrollment acknowledgement consumes $status before presence', (
      tester,
    ) async {
      const origin = 'https://a.test';
      final receiver = _Receiver()
        ..directoryGeneration = 1
        ..delayEnrollmentPresence = true;
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'windows',
        defaultDirectory: origin,
        startReceiver: () async => receiver,
      );
      await host.initialize();
      await tester.pump();
      void presence(String value) => receiver.emit({
        'event': 'directory',
        'status': value,
        'origin': origin,
        'generation': 1,
      });
      presence(status);
      await tester.pump();
      expect(host.shouldPromptEnrollment, isTrue);
      var prompts = 0;
      host.addListener(() {
        if (host.shouldPromptEnrollment) prompts++;
      });
      final submitted = host.enrollDirectory(origin, 'first-marker');
      expect(await host.enrollDirectory(origin, 'duplicate-marker'), isNotNull);
      expect(await submitted, isNull);
      expect(host.enrolling, isFalse);
      expect(host.needsEnrollment, isFalse);
      expect(host.shouldPromptEnrollment, isFalse);
      expect(host.registrationIssue, isNull);
      expect(host.directoryStatus, 'connecting');
      presence('connecting');
      await tester.pump();
      expect(prompts, 0);
      expect(receiver.enrollments.single['key'], 'first-marker');

      // The next attempt can instead get its new challenge before the ACK.
      presence(status);
      await tester.pump();
      receiver.beforeEnrollmentReply = () {
        presence('connecting');
        presence('enrollment_invalid');
      };
      expect(await host.enrollDirectory(origin, 'retry-marker'), isNull);
      expect(host.directoryStatus, 'enrollment_invalid');
      expect(host.registrationIssue, isNotNull);
      expect(host.needsEnrollment, isTrue);
      expect(receiver.enrollments, hasLength(2));
      host.dispose();
      await tester.pump();
    });
  }

  testWidgets('changing directories discards a waiting enrollment', (
    tester,
  ) async {
    const first = 'https://a.test';
    const second = 'https://b.test';
    final receiver = _Receiver()..directoryGeneration = 1;
    final host = HostController.withReceiver(
      _Desktop()..healthyDirectory = second,
      platform: 'windows',
      defaultDirectory: first,
      startReceiver: () async => receiver,
    );
    await host.initialize();
    await tester.pump();
    expect(host.directoryStatus, 'connecting');
    final pending = host.enrollDirectory(first, 'first-marker');
    receiver.directoryGeneration = 2;
    expect(
      await host.saveSettings(
        const DesktopSettings(useSelfHosted: true, directory: second),
      ),
      isNull,
    );
    expect(await pending, contains('已切换'));
    expect(receiver.enrollments, isEmpty);
    for (final (origin, generation) in [(first, 1), (second, 2)]) {
      receiver.emit({
        'event': 'directory',
        'status': 'enrollment_required',
        'origin': origin,
        'generation': generation,
      });
      await tester.pump();
      expect(host.needsEnrollment, generation == 2);
    }
    expect(await host.enrollDirectory(first, 'first-marker'), isNotNull);
    expect(await host.enrollDirectory(second, 'second-marker'), isNull);
    final sent = receiver.enrollments.single;
    expect(sent['origin'], second);
    expect(sent['generation'], 2);
    expect(sent['key'], 'second-marker');
    expect(jsonEncode(receiver.applied), isNot(contains('-marker')));
    host.dispose();
    await tester.pump();
  });

  test('overlay addresses are eligible for manual LAN binding', () {
    for (final ip in [
      '100.64.0.1',
      '100.127.255.254',
      '192.168.1.1',
      'fd00::1',
    ]) {
      expect(HostController.isLanInterfaceAddress(InternetAddress(ip)), isTrue);
    }
    for (final ip in ['100.63.255.255', '100.128.0.0', '8.8.8.8', '::']) {
      expect(
        HostController.isLanInterfaceAddress(InternetAddress(ip)),
        isFalse,
      );
    }
  });

  group('file peer publication', () {
    const origin = 'https://directory.example.test';
    const next = 'https://other.example.test';
    const firstId = '012345678';
    const nextId = '987654321';
    late _Receiver receiver;
    late _Desktop desktop;
    late HostController host;

    Future<void> start(
      WidgetTester tester, {
      String platform = 'windows',
    }) async {
      receiver = _Receiver()..directoryGeneration = 7;
      desktop = _Desktop()..healthyDirectory = next;
      host = HostController.withReceiver(
        desktop,
        platform: platform,
        defaultDirectory: origin,
        startReceiver: () async => receiver,
        onFileTransfer: (_) {},
      );
      await host.initialize();
      await tester.pump();
    }

    Future<void> status(WidgetTester tester, String state) async {
      final current = receiver.directoryGeneration == 7;
      receiver.emit({
        'event': 'directory',
        'status': state,
        'generation': receiver.directoryGeneration,
        'origin': current ? origin : next,
        if (state == 'online') 'device': current ? firstId : nextId,
      });
      await tester.pump();
    }

    for (final platform in ['windows', 'macos']) {
      testWidgets('$platform retries a failed clear after revocation', (
        tester,
      ) async {
        await start(tester, platform: platform);
        await status(tester, 'online');
        expect(desktop.filePeerCodes.last, firstId);
        final writes = <String>[];
        desktop.writeFilePeer = (code) async {
          writes.add(code);
          if (writes.length == 1) throw LocalSettingsIssue('unavailable');
        };
        await status(tester, 'revoked');
        expect(host.shareableDirectoryDevice, isNull);
        await status(tester, 'revoked');
        expect(writes, ['']);
        await tester.pump(const Duration(seconds: 1));
        expect(desktop.filePeerCodes.last, isEmpty);
        await status(tester, 'revoked');
        expect(writes, ['', '']);
        host.dispose();
      });
    }

    testWidgets('delayed old writes cannot overwrite a new directory', (
      tester,
    ) async {
      await start(tester);
      final gate = Completer<void>();
      final requests = <String>[];
      desktop.writeFilePeer = (code) async {
        requests.add(code);
        if (code == firstId) await gate.future;
      };
      await status(tester, 'online');
      await status(tester, 'revoked');
      receiver.directoryGeneration = 8;
      expect(
        await host.saveSettings(
          const DesktopSettings(useSelfHosted: true, directory: next),
        ),
        isNull,
      );
      await status(tester, 'online');
      expect(host.shareableDirectoryDevice, nextId);
      gate.complete();
      await tester.pump();
      expect(requests, [firstId, nextId]);
      expect(desktop.filePeerCodes.last, nextId);
      host.dispose();
    });

    testWidgets('a retry never clears a replacement or outlives the host', (
      tester,
    ) async {
      await start(tester);
      await status(tester, 'online');
      var clears = 0;
      desktop.writeFilePeer = (code) async {
        if (code.isEmpty) {
          clears++;
          throw LocalSettingsIssue('unavailable');
        }
      };
      await status(tester, 'revoked');
      receiver.directoryGeneration = 8;
      await host.saveSettings(
        const DesktopSettings(useSelfHosted: true, directory: next),
      );
      await status(tester, 'online');
      await tester.pump(const Duration(seconds: 5));
      expect(desktop.filePeerCodes.last, nextId);
      expect(clears, 1);
      await status(tester, 'revoked');
      host.dispose();
      await tester.pump(const Duration(seconds: 5));
      expect(clears, 2);
    });

    for (final unsupported in [true, false]) {
      testWidgets('bounds failures with unsupported=$unsupported', (
        tester,
      ) async {
        await start(tester);
        var attempts = 0;
        desktop.writeFilePeer = (code) async {
          attempts++;
          throw LocalSettingsIssue(
            unsupported ? 'invalid_request' : 'unavailable',
          );
        };
        await status(tester, 'online');
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(attempts, unsupported ? 1 : 3);
        expect(host.shareableDirectoryDevice, firstId);
        host.dispose();
      });
    }
  });

  for (final platform in ['windows', 'macos']) {
    testWidgets(
      '$platform directory revocation retires all sharing until a new generation',
      (tester) async {
        const origin = 'https://directory.example.test';
        const next = 'https://other.example.test';
        final receiver = _Receiver()..directoryGeneration = 7;
        final desktop = _Desktop()..healthyDirectory = next;
        final host = HostController.withReceiver(
          desktop,
          platform: platform,
          defaultDirectory: origin,
          startReceiver: () async => receiver,
          onFileTransfer: (_) {},
        );
        await host.initialize();
        host.directoryCode = 'sample';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(Brightness.light),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: host,
                builder: (_, _) => AssistPage(
                  host: host,
                  validator: null,
                  connecting: false,
                  active: true,
                  onConnect: (_, _) async {},
                  onReceiverChanged: (_) async {},
                  onSettings: () {},
                ),
              ),
            ),
          ),
        );
        Future<void> status(
          String value, {
          int generation = 7,
          String source = origin,
          String? device,
        }) async {
          receiver.emit({
            'event': 'directory',
            'status': value,
            'generation': generation,
            'origin': source,
            'device': device,
          });
          await tester.pumpAndSettle();
        }

        bool sharing() =>
            tester
                .widget<NdButton>(find.byKey(const ValueKey('assist-copy')))
                .onPressed !=
            null;
        await status('online', device: '012345678');
        expect(sharing(), isTrue);
        expect(desktop.filePeerCodes.last, '012345678');
        await status('offline');
        expect(host.directoryDevice, '012345678');
        expect(sharing(), isFalse);
        expect(desktop.filePeerCodes.last, isEmpty);
        await status('online', device: '012345678');
        await status('revoked', generation: 6);
        await status('revoked', source: next);
        expect(sharing(), isTrue);
        await status('revoked', device: '012345678');
        await status('online', device: '012345678');
        expect(host.directoryStatus, 'revoked');
        expect(host.directoryDevice, isNull);
        expect(host.shareableDirectoryDevice, isNull);
        expect(sharing(), isFalse);
        expect(desktop.filePeerCodes.last, isEmpty);
        expect(host.endpoint, '127.0.0.1:53980');
        receiver.directoryGeneration = 8;
        expect(
          await host.saveSettings(
            const DesktopSettings(useSelfHosted: true, directory: next),
          ),
          isNull,
        );
        await status('online', device: '012345678');
        expect(sharing(), isFalse);
        await status(
          'online',
          source: next,
          generation: 8,
          device: '987654321',
        );
        expect(sharing(), isTrue);
        expect(host.shareableDirectoryDevice, '987654321');
        expect(desktop.filePeerCodes.last, '987654321');
        await tester.pumpWidget(const SizedBox.shrink());
        host.dispose();
        await tester.pump();
      },
    );

    testWidgets(
      '$platform same-directory receiver replacement retires the old enrollment dialog',
      (tester) async {
        const origin = 'https://directory.example.test';
        final receiver = _Receiver()..directoryGeneration = 7;
        final host = HostController.withReceiver(
          _Desktop(),
          platform: platform,
          defaultDirectory: origin,
          startReceiver: () async => receiver,
        );
        await host.initialize();
        final nav = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            theme: buildNexDeskTheme(Brightness.light),
            home: const Scaffold(),
          ),
        );
        void require(int generation) => receiver.emit({
          'event': 'directory',
          'generation': generation,
          'status': 'enrollment_required',
          'origin': origin,
        });
        require(7);
        await tester.pump();
        unawaited(showEnrollmentDialog(nav.currentContext!, host));
        await tester.pumpAndSettle();
        final field = find.byKey(const ValueKey('directory-enrollment-key'));
        await tester.enterText(field, 'unsent-marker');
        receiver.directoryGeneration = 8;
        expect(
          await host.saveSettings(host.settings.withLanListener(port: 54002)),
          isNull,
        );
        require(8);
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        expect(receiver.enrollments, isEmpty);
        expect(host.needsEnrollment, isTrue);
        host.dispose();
        await tester.pump();
      },
    );

    testWidgets(
      '$platform registration prompts once, retries invalid key and never stores it',
      (tester) async {
        const origin = 'https://directory.example.test';
        final receiver = _Receiver()..directoryGeneration = 7;
        final desktop = _Desktop();
        if (platform == 'macos') {
          desktop.settings = const DesktopSettings(
            useSelfHosted: true,
            directory: origin,
          ).toJson();
        }
        final host = HostController.withReceiver(
          desktop,
          platform: platform,
          defaultDirectory: platform == 'windows'
              ? origin
              : 'https://default.example.test',
          startReceiver: () async => receiver,
        );
        await host.initialize();
        final nav = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            theme: buildNexDeskTheme(Brightness.light),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: host,
                builder: (_, _) => SettingsPage(
                  category: SettingsCategory.network,
                  onCategory: (_) {},
                  host: host,
                  preferences: const WorkspacePreferences(),
                  saving: false,
                  onSave: (_) async {},
                  onReceiverChanged: (_) async {},
                  onResetPresets: () {},
                  onSaveProxy: (_, _) async => false,
                  onTemporaryPassword: () {},
                ),
              ),
            ),
          ),
        );
        Future<void> status(String value, {int generation = 7}) async {
          receiver.emit({
            'event': 'directory',
            'status': value,
            'generation': generation,
            'origin': origin,
            if (value == 'online') 'device': '012345678',
          });
          await tester.pumpAndSettle();
        }

        for (final (state, message) in [
          ('enrollment_limited', '注册名额'),
          ('directory_unavailable', '暂未就绪'),
          ('enrollment_interrupted', '不会自动重发'),
        ]) {
          await status(state);
          expect(find.textContaining(message), findsOneWidget);
          expect(host.shouldPromptEnrollment, isFalse);
          expect(
            await host.enrollDirectory(origin, 'not-submitted'),
            contains(message),
          );
          expect(receiver.enrollments, isEmpty);
        }
        await status('enrollment_retry');
        expect(find.textContaining('上次注册未完成'), findsOneWidget);
        expect(host.shouldPromptEnrollment, isTrue);
        await status('connecting');
        await status('enrollment_required', generation: 6);
        expect(host.shouldPromptEnrollment, isFalse);
        await status('enrollment_required');
        if (platform == 'macos') {
          host.setPermissionGuideVisible(true);
          expect(host.shouldPromptEnrollment, isFalse);
          host.setPermissionGuideVisible(false);
        }
        expect(host.shouldPromptEnrollment, isTrue);
        void open() =>
            unawaited(showEnrollmentDialog(nav.currentContext!, host));
        open();
        open();
        await tester.pumpAndSettle();
        expect(find.text('注册这台设备'), findsOneWidget);
        await tester.tap(find.text('稍后设置'));
        await tester.pumpAndSettle();
        await status('enrollment_required');
        expect(host.shouldPromptEnrollment, isFalse);
        expect(host.needsEnrollment, isTrue);
        final input = find.byKey(const ValueKey('directory-enrollment-key'));
        if (host.settings.useSelfHosted) {
          const marker = '  optional-marker  ';
          for (final key in ['  ', marker]) {
            final edit = find.text('编辑地址');
            await tester.ensureVisible(edit);
            await tester.pumpAndSettle();
            await tester.tap(edit);
            await tester.pumpAndSettle();
            await tester.enterText(input, key);
            await tester.tap(find.text('确认'));
            await tester.pumpAndSettle();
          }
          expect(receiver.enrollments.single['key'], marker);
          expect(
            jsonEncode(receiver.applied),
            isNot(contains('optional-marker')),
          );
          await status('enrollment_required');
        }
        final manual = find.text('填写密钥');
        await tester.ensureVisible(manual);
        await tester.pumpAndSettle();
        await tester.tap(manual);
        await tester.pumpAndSettle();
        expect(find.text('注册这台设备'), findsOneWidget);
        expect(tester.widget<TextField>(input).obscureText, isTrue);
        await tester.enterText(input, '   ');
        await tester.tap(find.text('注册设备'));
        await tester.pumpAndSettle();
        expect(find.text('请输入注册密钥。'), findsOneWidget);
        for (final key in ['wrong', '  correct  ']) {
          await tester.enterText(input, key);
          await tester.tap(find.text('注册设备'));
          await tester.pumpAndSettle();
          expect(tester.widget<TextField>(input).controller!.text, isEmpty);
          expect(receiver.enrollments.last, containsPair('generation', 7));
          expect(receiver.enrollments.last, containsPair('origin', origin));
          expect(receiver.enrollments.last, containsPair('key', key));
          if (key == 'wrong') {
            await status('enrollment_invalid');
            final invalid = find.text('注册密钥错误，请重新输入。');
            expect(
              find.descendant(of: find.byType(Dialog), matching: invalid),
              findsOneWidget,
            );
            expect(
              find.descendant(of: find.byType(SettingsPage), matching: invalid),
              findsOneWidget,
            );
          }
        }
        await status('online');
        expect(find.text('注册这台设备'), findsNothing);
        expect(host.directoryDevice, '012345678');
        expect(find.text('本机已注册，无需再次填写。'), findsOneWidget);
        expect(host.shouldPromptEnrollment, isFalse);
        expect(jsonEncode(host.settings.toJson()), isNot(contains('correct')));
        expect(jsonEncode(receiver.applied), isNot(contains('correct')));
        await host.enrollDirectory(origin, 'unused');
        await status('revoked');
        expect(host.directoryDevice, isNull);
        expect(find.text('设备已被撤销，请联系管理员。'), findsOneWidget);
        expect(host.shouldPromptEnrollment, isFalse);
        expect(await host.enrollDirectory(origin, 'unused'), contains('撤销'));
        expect(
          receiver.enrollments,
          hasLength(host.settings.useSelfHosted ? 3 : 2),
        );
        host.dispose();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  }

  const neither = (recording: false, accessibility: false);
  const screenOnly = (recording: true, accessibility: false);
  const both = (recording: true, accessibility: true);

  testWidgets(
    'Mac startup and resume probe permissions without native prompts',
    (tester) async {
      final native = _Desktop();
      final requested = <MacPermission>[];
      for (final initial in [neither, screenOnly, both]) {
        final receiver = _Receiver(permissions: initial);
        final host = HostController.withReceiver(
          native,
          platform: 'macos',
          startReceiver: () async => receiver,
          permissions: (permission) async {
            if (permission != null) requested.add(permission);
            return initial;
          },
          openPrivacy: (_) async => throw StateError('unexpected redirect'),
        );
        await host.initialize();
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(host.permissionStatus, initial);
        expect(host.shouldShowPermissionGuide, initial != both);
        host.dispose();
        await tester.pump();
      }
      expect(requested, isEmpty);
    },
  );

  testWidgets(
    'security password card keeps only the mode and invitation controls',
    (tester) async {
      final native = _Desktop()
        ..settings = const DesktopSettings(
          approvalPolicy: ApprovalPolicy.password,
        ).toJson();
      final receiver = _Receiver();
      final host = HostController.withReceiver(
        native,
        platform: 'windows',
        startReceiver: () async => receiver,
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await host.initialize();
      receiver.emit({
        'event': 'password_policy',
        'directory': true,
        'mode': 'security_only',
        'configured': true,
      });
      await tester.pump();
      host.directoryDevice = '123456789';
      for (final size in [const Size(800, 550), const Size(1120, 770)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(Brightness.light),
            home: Scaffold(
              body: AssistPage(
                host: host,
                validator: null,
                connecting: false,
                active: true,
                onConnect: (_, _) async {},
                onReceiverChanged: (_) async {},
                onSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('连接模式-安全密码'), findsOneWidget);
        expect(find.text('仅支持安全密码连接'), findsNothing);
        expect(find.textContaining('修改权限'), findsNothing);
        expect(find.text(host.settings.accessNotice), findsNothing);
        expect(find.byTooltip('显示临时密码'), findsNothing);
        expect(find.text('复制邀请信息'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      host.dispose();
      await tester.pump();
    },
  );

  testWidgets('Mac guides one grant at a time and rechecks on resume', (
    tester,
  ) async {
    final receiver = _Receiver(permissions: neither);
    final requests = <MacPermission?>[];
    final opened = <MacPermission>[];
    final host = HostController.withReceiver(
      _Desktop(),
      defaultDirectory: 'https://example.com',
      platform: 'macos',
      startReceiver: () async => receiver,
      listSources: () async => receiver.permissions!.recording
          ? (
              sources: const [HostSource('screen:7', 'Main')],
              recordingDenied: false,
            )
          : (sources: const <HostSource>[], recordingDenied: true),
      permissions: (permission) async {
        if (permission != null) requests.add(permission);
        return receiver.permissions!;
      },
      openPrivacy: (permission) async {
        opened.add(permission);
        return true;
      },
    );
    await host.initialize();
    await tester.pump();
    host.directoryDevice = '123456789';
    host.directoryStatus = 'online';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: host,
            builder: (_, _) => AssistPage(
              host: host,
              validator: null,
              connecting: false,
              active: true,
              onConnect: (_, _) async {},
              onReceiverChanged: (_) async {},
              onSettings: () {},
            ),
          ),
        ),
      ),
    );
    expect(requests, isEmpty);
    expect(opened, isEmpty);
    expect(find.text('待授权'), findsOneWidget);
    final context = tester.element(find.byType(AssistPage));
    unawaited(showMacPermissionGuide(context, host));
    unawaited(showMacPermissionGuide(context, host));
    await tester.pumpAndSettle();
    expect(find.text('去开启'), findsNWidgets(2));
    expect(
      tester.getTopLeft(find.text('辅助功能')).dy,
      lessThan(tester.getTopLeft(find.text('屏幕录制')).dy),
    );
    expect(find.text('授权后自动检测。开启屏幕录制时，若系统提示请点击“退出并重新打开”。'), findsOneWidget);
    expect(requests, isEmpty);
    expect(find.text('检查系统权限'), findsNothing);
    await tester.tap(find.text('稍后设置'));
    await tester.pumpAndSettle();
    expect(host.shouldShowPermissionGuide, isFalse);
    expect(find.byType(MacPermissionGuideDialog), findsNothing);
    final dismissedChecks = receiver.checks;
    await tester.pump(const Duration(seconds: 4));
    expect(receiver.checks, dismissedChecks);
    await tester.tap(find.text('待授权'));
    await tester.pumpAndSettle();
    final accessibility = find.byKey(
      const ValueKey('mac-permission-accessibility'),
    );
    await tester.tap(accessibility);
    await tester.pumpAndSettle();
    expect(requests, [MacPermission.accessibility]);
    expect(opened, isEmpty);
    await tester.tap(accessibility);
    await tester.pumpAndSettle();
    expect(opened, [MacPermission.accessibility]);
    receiver.permissions = (recording: false, accessibility: true);
    await tester.pump(const Duration(milliseconds: 1200));
    await tester.pumpAndSettle();
    expect(find.text('已开启'), findsOneWidget);
    expect(find.text('去开启'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mac-permission-recording')));
    await tester.pumpAndSettle();
    expect(requests, [
      MacPermission.accessibility,
      MacPermission.accessibility,
      MacPermission.recording,
    ]);
    expect(opened, [MacPermission.accessibility]);
    expect(host.issue, isNull);
    receiver.permissions = both;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(host.permissionStatus, both);
    expect(receiver.refreshed, ['screen:7']);
    expect(host.needsPermissionSetup, isFalse);
    await host.checkSystemPermissions(request: MacPermission.recording);
    await host.checkSystemPermissions(request: MacPermission.accessibility);
    expect(requests, hasLength(3));
    expect(find.byType(MacPermissionGuideDialog), findsNothing);
    expect(find.text('可连接'), findsOneWidget);
    final checks = receiver.checks;
    await tester.pump(const Duration(seconds: 4));
    expect(receiver.checks, checks);
    receiver.permissions = neither;
    await host.checkSystemPermissions();
    expect(host.shouldShowPermissionGuide, isFalse);
    expect(receiver.refreshed.last, '');
    await tester.pumpWidget(const SizedBox.shrink());
    host.dispose();
    await tester.pump();
  });

  testWidgets('Mac remembers requests per permission across guide openings', (
    tester,
  ) async {
    final receiver = _Receiver(permissions: neither);
    const channel = MethodChannel('dev.nexdesk/mac_permissions');
    final prompts = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'request') prompts.add(call.arguments);
      return {'recording': false, 'accessibility': false};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => receiver,
      permissionChannel: channel,
    );
    await host.initialize();
    await tester.pump();
    expect(prompts, isEmpty);
    for (final repeated in [false, true]) {
      host.setPermissionGuideVisible(true);
      for (final permission in [
        MacPermission.accessibility,
        MacPermission.recording,
      ]) {
        await host.checkSystemPermissions(request: permission);
        expect(prompts.last, {
          'permission': permission.name,
          'openSettings': repeated,
        });
      }
      host.setPermissionGuideVisible(false);
    }
    expect(prompts, hasLength(4));
    host.dispose();
    await tester.pump();
  });

  testWidgets('Mac viewing only shows the screen recording row', (
    tester,
  ) async {
    final desktop = _Desktop()
      ..settings = const DesktopSettings(
        permissions: DesktopPermissions(incoming: SessionPermissions.viewing),
      ).toJson();
    final host = HostController.withReceiver(
      desktop,
      platform: 'macos',
      startReceiver: () async => _Receiver(permissions: neither),
      permissions: (_) async => neither,
    );
    await host.initialize();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: Scaffold(body: MacPermissionGuideDialog(host: host)),
      ),
    );
    expect(find.text('辅助功能'), findsNothing);
    expect(find.text('屏幕录制'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    host.dispose();
    await tester.pump();
  });

  testWidgets('Mac polls while visible and for 90s after a user request', (
    tester,
  ) async {
    final receiver = _Receiver(permissions: screenOnly);
    const channel = MethodChannel('dev.nexdesk/mac_permissions');
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return {'recording': true, 'accessibility': false};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => receiver,
      permissionChannel: channel,
    );
    await host.initialize();
    await tester.pump();
    expect(calls, isEmpty);
    final checks = receiver.checks;
    await tester.pump(const Duration(milliseconds: 1200));
    expect(receiver.checks, checks);
    host.setPermissionGuideVisible(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(receiver.checks, checks + 1);
    host.setPermissionGuideVisible(false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(receiver.checks, checks + 2);
    await tester.pump(const Duration(seconds: 3));
    expect(receiver.checks, checks + 2);
    expect(calls, isEmpty);
    await host.checkSystemPermissions(request: MacPermission.accessibility);
    expect(calls.single.method, 'request');
    expect(calls.single.arguments, {
      'permission': 'accessibility',
      'openSettings': false,
    });
    await tester.pump(const Duration(milliseconds: 1200));
    expect(receiver.checks, checks + 4);
    await host.checkSystemPermissions(request: MacPermission.accessibility);
    expect(calls.last.arguments, {
      'permission': 'accessibility',
      'openSettings': true,
    });
    await tester.pump(const Duration(milliseconds: 1200));
    expect(receiver.checks, checks + 6);
    await tester.pump(const Duration(seconds: 91));
    final stopped = receiver.checks;
    await tester.pump(const Duration(seconds: 3));
    expect(receiver.checks, stopped);
    receiver.permissions = both;
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('becameActive')),
      (_) {},
    );
    await tester.pump();
    expect(host.needsPermissionSetup, isFalse);
    host.dispose();
    await tester.pump();
  });

  testWidgets('a failed fresh probe still shows the guide without prompting', (
    tester,
  ) async {
    final receiver = _Receiver(permissions: neither);
    final delayed = Completer<MacPermissionStatus>();
    final prompts = <MacPermission>[];
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => receiver,
      permissions: (permission) async {
        if (permission != null) prompts.add(permission);
        return neither;
      },
      freshPermissions: () => delayed.future,
    );
    await host.initialize();
    await tester.pump();
    receiver.emit({'event': 'directory', 'status': 'online'});
    await tester.pump();
    expect(host.shouldShowPermissionGuide, isFalse);
    delayed.completeError(StateError('helper unavailable'));
    await tester.pump();
    expect(prompts, isEmpty);
    expect(host.shouldShowPermissionGuide, isTrue);
    host.dispose();
    await tester.pump();
  });

  testWidgets(
    'a timed-out probe after a restart recovers without a persistent host error',
    (tester) async {
      final old = _Receiver(permissions: neither);
      final delayed = Completer<MacPermissionStatus>();
      final replacement = _Receiver(permissions: both)
        ..nextPermissionCheck = delayed;
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async => old.stopped ? replacement : old,
        permissions: (_) async => both,
      );
      await host.initialize();
      await tester.pump();
      expect(old.stopped, isTrue);
      await tester.pump(const Duration(seconds: 12));
      expect(host.issue, isNull);
      expect(host.permissionIssue, contains('正在自动重试'));
      host.setPermissionGuideVisible(true);
      delayed.complete(neither);
      await tester.pump(const Duration(milliseconds: 1200));
      expect(host.permissionStatus, both);
      expect(host.permissionIssue, isNull);
      expect(host.issue, isNull);
      expect(replacement.stopped, isFalse);
      host.dispose();
      await tester.pump();
    },
  );

  for (final stuck in [false, true]) {
    testWidgets('Mac fresh grant restarts once, stale replacement: $stuck', (
      tester,
    ) async {
      final first = _Receiver(permissions: neither);
      final replacement = _Receiver(permissions: stuck ? neither : both);
      var launched = 0;
      var fresh = neither;
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async => ++launched == 1 ? first : replacement,
        permissions: (_) async => neither,
        freshPermissions: () async => fresh,
        listSources: () async => (
          sources: const [HostSource('screen:7', 'Main')],
          recordingDenied: !fresh.recording,
        ),
      );
      await host.initialize();
      await tester.pump();
      host.setPermissionGuideVisible(true);
      fresh = both;
      await tester.pump(const Duration(milliseconds: 1200));
      expect(first.stopped, isTrue);
      expect(replacement.applied.single['save'], isFalse);
      expect(host.issue, isNull);
      expect(host.needsPermissionSetup, stuck);
      if (stuck) {
        expect(host.permissionIssue, contains('重新打开'));
      } else {
        expect(replacement.refreshed, ['screen:7']);
        expect(host.sourceIssue, isNull);
      }
      await tester.pump(const Duration(seconds: 6));
      expect(launched, 2);
      expect(replacement.stopped, isFalse);
      host.dispose();
      await tester.pump();
    });
  }

  testWidgets(
    'Mac waits for pending approval and all file and desktop sessions',
    (tester) async {
      final first = _Receiver(permissions: neither);
      final second = _Receiver(permissions: both);
      var system = neither;
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async => first.stopped ? second : first,
        permissions: (_) async => system,
      );
      await host.initialize();
      await tester.pump();
      first.emit({'event': 'request', 'request': 1, 'peer': 'peer'});
      await tester.pump();
      system = both;
      await host.checkSystemPermissions();
      expect(host.permissionIssue, contains('会话结束后自动生效'));
      expect(host.recordingGranted, isTrue);
      expect(first.stopped, isFalse);
      host.decide(host.request!, 'view');
      first.emit({'event': 'request_closed', 'request': 1});
      await tester.pump();
      expect(first.stopped, isFalse);
      for (final id in [1, 2]) {
        first.emit({
          'event': 'active',
          'request': id,
          'peer': 'peer',
          'grant': 'view',
          'video_enabled': id == 1,
          'capabilities': HostRequest.fileMask,
        });
      }
      first.emit({'event': 'ended', 'request': 1});
      await tester.pump();
      expect(first.stopped, isFalse);
      expect(host.fileSessions, hasLength(1));
      first.emit({'event': 'ended', 'request': 2});
      await tester.pump();
      expect(first.stopped, isTrue);
      expect(second.applied, hasLength(1));
      expect(host.needsPermissionSetup, isFalse);
      host.dispose();
      await tester.pump();
    },
  );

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
    expect(host.shouldShowPermissionGuide, isTrue);
    expect(requests, isEmpty);
    host.dispose();
    await tester.pump();
  });

  testWidgets('Mac never attributes helper grants to an old live receiver', (
    tester,
  ) async {
    final calls = <MacPermission?>[];
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'macos',
      startReceiver: () async => _Receiver(),
      permissions: (request) async {
        calls.add(request);
        return both;
      },
    );
    await host.initialize();
    await tester.pump();
    expect(calls, isEmpty);
    expect(host.permissionStatus, isNull);
    expect(host.permissionIssue, contains('请更新邻窗'));
    expect(find.text('设置录屏'), findsNothing);
    expect(find.text('设置辅助功能'), findsNothing);
    expect(host.issue, isNull);
    host.dispose();
    await tester.pump();
  });

  testWidgets(
    'Mac ignores a stale probe and a prompt completed after shutdown',
    (tester) async {
      final first = Completer<MacPermissionStatus>();
      final requested = Completer<MacPermissionStatus>();
      final receiver = _Receiver(permissions: screenOnly)
        ..nextPermissionCheck = first;
      final calls = <MacPermission?>[];
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'macos',
        startReceiver: () async => receiver,
        permissions: (request) async {
          calls.add(request);
          return requested.future;
        },
      );
      await host.initialize();
      final pending = host.checkSystemPermissions();
      first.complete(both);
      await tester.pump();
      expect(host.permissionStatus, screenOnly);
      expect(calls, isEmpty);
      final prompt = host.checkSystemPermissions(
        request: MacPermission.accessibility,
      );
      await tester.pump();
      expect(receiver.checks, 2);
      expect(calls, [MacPermission.accessibility]);
      host.dispose();
      requested.complete(both);
      await pending;
      await prompt;
      await tester.pump();
      expect(calls, hasLength(1));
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

  testWidgets('a slow screen probe does not block the device ID or LAN', (
    tester,
  ) async {
    final screens = Completer<HostSourceProbe?>();
    final receiver = _Receiver(permissions: both);
    const selected = HostSource('screen:7', 'chosen');
    final desktop = _Desktop()
      ..settings = const DesktopSettings(source: 'screen:7').toJson();
    var probes = 0;
    final host = HostController.withReceiver(
      desktop,
      platform: 'macos',
      defaultDirectory: 'https://example.com',
      startReceiver: () async => receiver,
      permissions: (_) async => both,
      interfaces: () async => ['192.168.1.10'],
      listSources: () {
        probes++;
        return screens.future;
      },
    );
    final initialized = host.initialize();
    await tester.pump();
    expect(host.loading, isFalse);
    await initialized;
    receiver.emit({
      'event': 'directory',
      'status': 'online',
      'device': '123456789',
    });
    await tester.pump();
    expect(host.directoryDevice, '123456789');
    expect(host.directoryStatus, 'online');
    expect(receiver.applied.single['lan_address'], '192.168.1.10');
    expect(receiver.applied.single['source'], isEmpty);
    expect(host.sourceIssue, isNull);
    expect(probes, 1);
    screens.complete((
      sources: const [HostSource('screen:1', 'other'), selected],
      recordingDenied: false,
    ));
    await tester.pump();
    expect(receiver.refreshed, [selected.id]);
    expect(receiver.applied, hasLength(1));
    expect(host.sourceIssue, isNull);
    host.dispose();
    await tester.pump();
  });

  for (final overlap in [false, true]) {
    testWidgets(
      'a late interface binds before the network timer (overlaps source sync: $overlap)',
      (tester) async {
        final addresses = Completer<List<String>>();
        final screens = Completer<HostSourceProbe?>();
        final receiver = _Receiver();
        final desktop = _Desktop()
          ..settings = const DesktopSettings(address: '192.168.1.24').toJson();
        final host = HostController.withReceiver(
          desktop,
          platform: 'windows',
          startReceiver: () async => receiver,
          interfaces: () => addresses.future,
          listSources: overlap ? () => screens.future : null,
        );
        final initialized = host.initialize();
        await tester.pump();
        expect(host.loading, isFalse);
        await initialized;
        expect(receiver.applied.single['lan_address'], isNull);
        if (overlap) {
          screens.complete((
            sources: const [HostSource('screen:1', 'one')],
            recordingDenied: false,
          ));
        }
        addresses.complete(['192.168.1.23', '192.168.1.24']);
        await tester.pump();
        expect(receiver.applied, hasLength(2));
        expect(receiver.applied.last['lan_address'], '192.168.1.24');
        expect(receiver.applied.last['source'], 'screen:1');
        expect(receiver.applied.last['save'], isFalse);
        expect(receiver.stopped, isFalse);
        host.dispose();
        await tester.pump();
      },
    );
  }

  for (final disposed in [false, true]) {
    testWidgets(
      'ignore late startup discovery after ${disposed ? 'dispose' : 'refresh'}',
      (tester) async {
        final startup = Completer<HostSourceProbe?>();
        final receiver = _Receiver();
        const current = HostSource('screen:2', 'new');
        var probes = 0;
        final host = HostController.withReceiver(
          _Desktop(),
          platform: 'windows',
          startReceiver: () async => receiver,
          listSources: () async => probes++ == 0
              ? startup.future
              : (sources: const [current], recordingDenied: false),
        );
        final initialized = host.initialize();
        await tester.pump();
        expect(host.loading, isFalse);
        await initialized;
        if (disposed) {
          host.dispose();
        } else {
          await host.refreshDevices();
        }
        startup.complete((
          sources: const [HostSource('screen:1', 'stale')],
          recordingDenied: false,
        ));
        await tester.pump();
        expect(host.sources, disposed ? isEmpty : [current]);
        expect(receiver.refreshed, disposed ? isEmpty : [current.id]);
        if (!disposed) host.dispose();
        await tester.pump();
      },
    );
  }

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
        if (request == 1) 'share': '/Users/shared',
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

  testWidgets(
    'file approval requires a scope, caps the decision and separates trust',
    (tester) async {
      final receiver = _Receiver();
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'windows',
        startReceiver: () async => receiver,
      );
      await host.initialize();
      for (final id in [1, 2, 3, 4]) {
        host.settings = DesktopSettings(
          fileAccessScope: id == 2
              ? FileAccessScope.fullSystem
              : FileAccessScope.askEachTime,
          permissions: const DesktopPermissions(
            incoming: SessionPermissions(control: true, capabilities: 4 | 128),
          ),
        );
        receiver.emit({
          'event': 'request',
          'request': id,
          'peer': '127.0.0.1',
          'video_enabled': false,
          'capabilities': 12,
          'controller': 'candidate',
          'ask_file_access': id != 2,
          'can_remember_files': true,
          if (id != 3) 'share': '',
        });
        await tester.pump();
        final request = host.request!;
        expect(request.capabilities, 4);
        expect(request.canRemember, id == 2);
        host.decide(
          request,
          id == 4 ? 'deny' : 'view',
          capabilities: 255,
          rememberController: true,
        );
        expect(receiver.decisions.last, {
          'command': 'decide',
          'request': id,
          'decision': id >= 3 ? 'deny' : 'view',
          if (id < 3) 'capabilities': 4,
          if (id == 1) 'confirm_file_access': true,
          if (id == 2) 'remember_controller': true,
        });
        receiver.emit({'event': 'request_closed', 'request': id});
      }
      host.dispose();
      await tester.pump();
    },
  );

  testWidgets('only pending quick file requests show an approval bar', (
    tester,
  ) async {
    final receiver = _Receiver();
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'windows',
      startReceiver: () async => receiver,
    );
    await host.initialize();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 430, child: HostFileAccessBar(host: host)),
        ),
      ),
    );
    const incoming = {
      'event': 'request',
      'peer': '测试设备',
      'request_input': true,
      'can_input': true,
      'displays': true,
      'capabilities': 51,
      'quick_limit': 'both',
    };
    receiver.emit({...incoming, 'request': 4});
    await tester.pump();
    expect(host.request!.quickLimit, QuickFiles.both);
    host.decide(
      host.request!,
      'view',
      capabilities: 51,
      quickFiles: QuickFiles.both,
    );
    expect(receiver.decisions.last.containsKey('quick_files'), isFalse);
    receiver.emit({'event': 'request_closed', 'request': 4});
    receiver.emit({...incoming, 'request': 5});
    await tester.pump();
    host.decide(
      host.request!,
      'control',
      capabilities: 51,
      quickFiles: QuickFiles.receive,
    );
    expect(receiver.decisions.last['quick_files'], 'receive');
    const active = {
      'event': 'active',
      'peer': '设备',
      'request': 5,
      'grant': 'control',
      'video_enabled': true,
      'capabilities': 51,
    };
    receiver.emit(active);
    receiver.emit({
      'event': 'quick_request',
      'request': 5,
      'quick_limit': 'both',
    });
    await tester.pumpAndSettle();
    expect(host.fileSessions, isEmpty);
    expect(host.quickSessions.single.limit, QuickFiles.both);
    final bar = find.byType(HostFileAccessBar);
    expect(find.text('设备 申请本次传文件'), findsOneWidget);
    expect(find.text('仅接收'), findsNothing);
    expect(find.textContaining('不会开放目录浏览'), findsNothing);
    await tester.tap(find.text('允许双向'));
    expect(receiver.changes.single, {
      'command': 'set_quick_files',
      'session': 5,
      'mode': 'both',
    });
    for (final mode in ['both', 'receive']) {
      receiver.emit({...active, 'quick_files': mode});
      await tester.pumpAndSettle();
      expect(host.quickSessions.single.mode.name, mode);
      expect(tester.getSize(bar).height, 0);
      expect(find.text('停止传文件'), findsNothing);
      expect(find.text('仅接收'), findsNothing);
    }
    host.setQuickFiles(5, QuickFiles.both);
    expect(receiver.changes, hasLength(1));
    receiver.emit({...active, 'quick_files': 'off'});
    receiver.emit({
      'event': 'quick_request',
      'request': 5,
      'quick_limit': 'receive',
    });
    await tester.pumpAndSettle();
    expect(find.text('允许双向'), findsNothing);
    await tester.tap(find.text('允许接收'));
    expect(receiver.changes.last['mode'], 'receive');
    receiver.emit({...active, 'quick_files': 'off'});
    receiver.emit({
      'event': 'quick_request',
      'request': 5,
      'quick_limit': 'both',
    });
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝'));
    expect(receiver.changes.last['mode'], 'off');
    receiver.emit({...active, 'quick_files': 'off'});
    await tester.pumpAndSettle();
    expect(host.quickSessions, isEmpty);
    expect(host.peer, '设备');
    expect(receiver.stoppedFileSessions, isEmpty);
    host.dispose();
    await tester.pump();
  });

  testWidgets(
    'stop a single file manager while another, a delivery and desktop are open',
    (tester) async {
      final receiver = _Receiver();
      final host = HostController.withReceiver(
        _Desktop(),
        platform: 'windows',
        startReceiver: () async => receiver,
      );
      await host.initialize();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(width: 360, child: HostFileAccessBar(host: host)),
          ),
        ),
      );
      for (final (id, caps) in [(1, 51), (2, 128), (3, 4), (4, 12)]) {
        receiver.emit({
          'event': id == 3 ? 'starting' : 'active',
          'request': id,
          'peer': '设备$id',
          'video_enabled': id == 1,
          'grant': id == 1 ? 'control' : 'view',
          'capabilities': caps,
          'unattended': id == 4,
          'allow_file_changes': false,
          'share': id == 3 ? '/Users/shared' : '',
        });
      }
      await tester.pumpAndSettle();
      expect(host.peer, '设备1');
      expect(host.fileSessions.map((s) => s.id), [3, 4]);
      final restricted = host.settings.withLanListener(
        fileAccessScope: FileAccessScope.shareRoot,
        shareRoot: '/Users/sandbox',
        permissions: const DesktopPermissions(
          incoming: SessionPermissions(
            control: true,
            capabilities: 51 | 4 | 128,
          ),
        ),
      );
      expect(host.affectsCurrentSession(restricted), isTrue);
      expect(
        host.affectsCurrentSession(restricted, ignoreFileAccess: true),
        isFalse,
      );
      expect(
        host.affectsCurrentSession(
          restricted.withLanListener(port: 54001),
          ignoreFileAccess: true,
        ),
        isTrue,
      );
      expect(find.text('设备3 正在连接文件管理'), findsOneWidget);
      expect(find.text('/Users/shared'), findsOneWidget);
      expect(find.text('设备4 正在访问本机文件'), findsOneWidget);
      expect(find.text('全部目录'), findsOneWidget);
      expect(find.textContaining('免确认'), findsNothing);
      expect(find.textContaining('下载与新建'), findsNothing);
      final stop = find.text('停止访问');
      expect(stop, findsNWidgets(2));
      host.stopFileAccess(1);
      host.stopFileAccess(2);
      host.stopFileAccess(99);
      await tester.tap(stop.first);
      receiver.emit({'event': 'ended', 'request': 3});
      await tester.pumpAndSettle();
      host.stopFileAccess(3);
      expect(receiver.stoppedFileSessions, [3]);
      expect(host.peer, '设备1');
      expect(stop, findsOneWidget);
      expect(find.textContaining('设备4'), findsOneWidget);
      receiver.emit({'event': 'ended', 'request': 4});
      await tester.pumpAndSettle();
      expect(stop, findsNothing);
      expect(host.peer, '设备1');
      await tester.pumpWidget(const SizedBox.shrink());
      host.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'file-only trust shows scope and expires independently of desktop trust',
    (tester) async {
      final desktop = _Desktop();
      desktop.trusted.addAll([
        {
          'identity': '0123456789abcdef',
          'scope': 'lan',
          'desktop_trusted': false,
          'file_capabilities': 4,
          'file_expires_at': 2208988800,
          'file_access_scope': 'share_root',
          'share_root': '/Users/shared',
        },
        {
          'identity': '0123456789abcdef',
          'scope': 'https://twinsill.example',
          'desktop_trusted': true,
          'input': true,
          'expires_at': 2208988800,
          'file_capabilities': 12,
          'file_expires_at': 2240611200,
          'file_access_scope': 'full_system',
        },
      ]);
      final host = HostController(desktop, defaultDirectory: '');
      addTearDown(host.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TrustedDevicesDialog(host: host)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('仅观看'), findsNothing);
      expect(find.textContaining('桌面 · 可控制'), findsOneWidget);
      expect(find.textContaining('文件 · 只读 · /Users/shared'), findsOneWidget);
      expect(find.textContaining('文件 · 读写 · 本机全部可用目录'), findsOneWidget);
      await tester.tap(find.text('撤销').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('全部桌面和文件授权'), findsOneWidget);
      await tester.tap(find.text('撤销授权'));
      await tester.pumpAndSettle();
      expect(desktop.trusted.single['scope'], 'https://twinsill.example');
      expect(find.textContaining('/Users/shared'), findsNothing);
      expect(find.text('撤销'), findsOneWidget);
    },
  );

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
