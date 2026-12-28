import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/add_device_dialogs.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/connection/transport_engine.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/connection/window_connection.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/components/nd_popover.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/ui/window_title_bar.dart';
import 'package:twinsill_desktop/ui/workspace_sidebar.dart';
import 'package:twinsill_desktop/wall/focus_session_view.dart';
import 'package:twinsill_desktop/wall/screen_tile.dart';
import 'package:twinsill_desktop/wall/wall_controller.dart';
import 'package:twinsill_desktop/wall/wall_page.dart';
import 'package:twinsill_desktop/wall/wall_window.dart';
import 'package:twinsill_desktop/wall/wall_window_screen.dart';

import '../test_support/session_menu_fixture.dart';

const _wall = MethodChannel('dev.nexdesk/wall_window');
const _deck = MethodChannel('dev.nexdesk/session_window');
const _files = MethodChannel('dev.nexdesk/file_transfer_window');
const _texture = MethodChannel('dev.nexdesk/m1_texture');
const _codec = StandardMethodCodec();

SessionWindowLaunch _launch(int id) => SessionWindowLaunch(
  viewer: id,
  address: '192.168.1.$id',
  port: 53980,
  origin: null,
  settings: const DesktopSettings(),
  saved: true,
);

String _wallSnapshot(String launch, {int attempt = 1}) => jsonEncode({
  ...jsonDecode(launch) as Map,
  'connection_attempt': attempt,
  'source_generation': 1,
  'connected_at_ms': 4242,
  'virtual_startup': 'active',
});

Future<Object?> _event(
  WidgetTester tester,
  String method, [
  Object? arguments,
  MethodChannel channel = _wall,
]) async {
  Object? result;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    _codec.encodeMethodCall(MethodCall(method, arguments)),
    (data) {
      if (data != null) result = _codec.decodeEnvelope(data);
    },
  );
  return result;
}

Future<void> _mount(
  WidgetTester tester,
  Widget home, {
  TargetPlatform platform = TargetPlatform.windows,
  Size size = const Size(1160, 720),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: nexdeskTheme(Brightness.light).copyWith(platform: platform),
      home: home,
    ),
  );
  await tester.pumpAndSettle();
}

WorkspaceSidebar _sidebar(WidgetTester tester) =>
    tester.widget<WorkspaceSidebar>(find.byType(WorkspaceSidebar));

class _SlowHistory extends _HomeDesktop {
  final gate = Completer<void>();
  bool pending = false;
  @override
  Future<Object?> local(Map<String, Object?> req) async {
    if (req['operation'] == 'recent') {
      pending = true;
      await gate.future;
    }
    return super.local(req);
  }
}

class _ConnectionPreview extends MenuPreviewFixture {
  final status = <int, int>{};
  @override
  PreviewState inspect(int id) =>
      PreviewState(status: status[id] ?? 2, width: 1920, height: 1080);
}

class _SeparateGrants extends MenuCollaborationFixture {
  @override
  ToolbarState toolbarState(int viewer) => (
    grant: viewer == 107 ? CollaborationCapability.fileRead.bit : 51,
    volume: 0,
  );
}

class _ConnectionDesktop extends _HomeDesktop {
  _ConnectionDesktop() : super(preview: _ConnectionPreview());
  @override
  DesktopInfo inspect(int viewer) => switch (viewer) {
    9 || 107 => const DesktopInfo(identity: 'host-9'),
    8 || 108 => const DesktopInfo(identity: 'host-8'),
    _ => super.inspect(viewer),
  };
  @override
  _ConnectionPreview get preview => super.preview as _ConnectionPreview;
  final passwords = <ConnectionPassword>[];
  @override
  int connectCompanionFiles(int viewer) {
    companions.add(viewer);
    return viewer == 9 ? 107 : 108;
  }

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
    passwords.add(password);
    return 6 + passwords.length;
  }
}

Future<void> _homeWithFiles(
  WidgetTester tester,
  _ConnectionDesktop native,
  List<int> opened,
) async {
  native.collaboration.grant |= CollaborationCapability.fileWrite.bit;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_files, (
    call,
  ) async {
    if (call.method == 'open') opened.add(call.arguments['id']);
    return true;
  });
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _files,
      null,
    ),
  );
  await _mount(
    tester,
    AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
  );
  await _event(tester, 'wallCountChanged', {
    'count': 2,
    'targets': [_launch(9).encode(), _launch(8).encode()],
  });
  expect(
    await _event(tester, 'requestFiles', {'tab': 9, 'viewer': 9, 'paths': []}),
    107,
  );
}

void main() {
  testWidgets(
    'identity expiry revokes only the matching child prompt and unblocks the next request',
    (tester) async {
      final native = _HomeDesktop()
        ..info = const DesktopInfo(identity: 'AB-CD');
      native.preview.state = const PreviewState(status: 12);
      final reply = Completer<bool>();
      final prompts = <Map>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_deck, (call) async {
        if (call.method != 'connectionPrompt') return true;
        final data = call.arguments[2] as Map;
        prompts.add(data);
        if (data.containsKey('cancelPrompt')) return true;
        return reply.future;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_deck, null));
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      const targets = [
        {'recent': true, 'address': '192.168.1.7', 'port': 53980},
      ];
      final pending = _event(tester, 'connectTargets', targets);
      await tester.pump();
      await tester.pump(const Duration(seconds: 16));
      expect(prompts, hasLength(1));
      await tester.pump(const Duration(seconds: 2));
      expect(await pending, contains('确认超时'));
      expect(prompts.last['cancelPrompt'], prompts.first['promptId']);
      expect(native.preview.stopped, [7]);
      native.preview.state = const PreviewState(status: 3);
      expect(await _event(tester, 'connectTargets', targets), contains('已结束'));
      reply.complete(true);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'canceling an identity prompt under a close confirmation leaves the confirmation open',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_wall, (_) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(_wall, null));
      await _mount(
        tester,
        WallWindowScreen(
          native: _HomeDesktop(),
          initial: WallWindowLaunch(sessions: [_launch(7)]),
        ),
      );
      final prompt = _event(tester, 'connectionPrompt', {
        'target': 'test',
        'fingerprint': 'AB',
        'promptId': 92,
      });
      await tester.pumpAndSettle();
      await _event(tester, 'connectionPrompt', {'cancelPrompt': 91});
      expect(find.text('核对设备指纹'), findsOneWidget);
      final close = _event(tester, 'requestCloseWindow');
      await tester.pumpAndSettle();
      await _event(tester, 'connectionPrompt', {'cancelPrompt': 92});
      await tester.pumpAndSettle();
      expect(await prompt, isNull);
      expect(find.text('核对设备指纹'), findsNothing);
      expect(find.text('关闭屏幕墙？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await close;
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('sending selects the live device without starting a transfer', (
    tester,
  ) async {
    final native = _HomeDesktop(collaboration: _SeparateGrants());
    await _mount(
      tester,
      AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
    );
    await _event(tester, 'wallCountChanged', {
      'count': 2,
      'targets': [_launch(8).encode(), _launch(9).encode()],
    });
    expect(await _event(tester, 'openSender', 42), false);
    expect(find.byKey(const ValueKey('file-center-workspace')), findsNothing);
    expect(await _event(tester, 'openSender', 9), true);
    await tester.pumpAndSettle();
    bool selected(int tab) {
      final target = sessionTarget(null, '192.168.1.$tab', 53980);
      return tester
          .widget<Semantics>(
            find.byKey(ValueKey(('file-center-select', target))),
          )
          .properties
          .selected!;
    }

    expect(selected(9), isTrue);
    expect(selected(8), isFalse);
    expect(find.text('0 项 → 1 台设备'), findsOneWidget);
    await tester.tap(find.textContaining('传输记录').first);
    await tester.pumpAndSettle();
    expect(await _event(tester, 'fromRemote', [8, 8, 'send'], _files), true);
    await tester.pumpAndSettle();
    expect(selected(8), isTrue);
    expect(selected(9), isFalse);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _texture,
      (call) async => call.method == 'selectFiles' ? [r'C:\example.txt'] : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(_texture, null));
    await tester.tap(find.text('添加文件'));
    await tester.pumpAndSettle();
    expect(find.text('1 项 → 1 台设备'), findsOneWidget);
    expect(await _event(tester, 'openSender', 9), true);
    await tester.pumpAndSettle();
    expect(selected(8), isTrue);
    expect(selected(9), isFalse);
    expect(find.textContaining('已保留其他设备的待发项目'), findsOneWidget);
    expect(find.text('1 项 → 1 台设备'), findsOneWidget);
    expect(native.explicitRequests, isEmpty);
    expect(native.companions, isEmpty);
    expect(native.preview.stopped, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a wall viewer without file access requests it once on click', (
    tester,
  ) async {
    final native = _HomeDesktop(collaboration: _SeparateGrants())
      ..info = const DesktopInfo(identity: 'host-9');
    final opened = <int>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_files, (call) async {
      if (call.method == 'open') opened.add(call.arguments['id']);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_files, null));
    await _mount(
      tester,
      AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
    );
    await _event(tester, 'wallCountChanged', {
      'count': 1,
      'targets': [_launch(9).encode()],
    });
    Future<void> blockedUpload() => expectLater(
      _event(tester, 'requestFiles', {
        'tab': 9,
        'viewer': 9,
        'paths': ['sample.txt'],
      }),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'denied')),
    );

    await blockedUpload();
    expect(native.explicitRequests, isEmpty);
    for (var i = 0; i < 2; i++) {
      expect(
        await _event(tester, 'requestFiles', {
          'tab': 9,
          'viewer': 9,
          'paths': [],
        }),
        107,
      );
    }
    await blockedUpload();
    expect(native.explicitRequests, [9]);
    expect(native.companions, isEmpty);
    expect(opened, [107]);
    expect(native.collaboration.toolbarState(9).grant, 51);
    expect(native.preview.stopped, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('pending companion after source file deck is closed', (
    tester,
  ) async {
    final native = _ConnectionDesktop();
    final opened = <int>[];
    await _homeWithFiles(tester, native, opened);
    native.preview.status[108] = 1;
    final request = _event(tester, 'quickConnect', [
      107,
      '192.168.1.8',
      53980,
      null,
    ], _files);
    await tester.pump();
    expect(native.companions, [9, 8]);
    await _event(tester, 'closed', 107, _files);
    await tester.pump();
    native.preview.status[108] = 2;
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await request;
    expect(native.preview.stopped, [107, 108]);
    expect(opened, [107]);
    final newRequest = await _event(tester, 'requestFiles', {
      'tab': 8,
      'viewer': 8,
      'paths': [],
    });
    expect(newRequest, 108);
    expect(opened, [107, 108]);
    expect(native.companions, [9, 8, 8]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('a second requester keeps a pending companion alive', (
    tester,
  ) async {
    final native = _ConnectionDesktop();
    final opened = <int>[];
    await _homeWithFiles(tester, native, opened);
    native.preview.status[108] = 1;
    final request = _event(tester, 'quickConnect', [
      107,
      '192.168.1.8',
      53980,
      null,
    ], _files);
    await tester.pump();
    expect(native.companions, [9, 8]);

    final second = _event(tester, 'requestFiles', {
      'tab': 8,
      'viewer': 8,
      'paths': [],
    });
    await tester.pump();
    await _event(tester, 'closed', 107, _files);
    native.preview.status[108] = 2;
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await request;
    expect(await second, 108);
    expect(native.preview.stopped, [107]);
    expect(opened, [107, 108]);
    expect(native.companions, [9, 8]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final status in [4, 14, 21]) {
    testWidgets(
      'file window replaces a rejected stored credential once ($status)',
      (tester) async {
        final native = _ConnectionDesktop();
        final opened = <int>[];
        await _homeWithFiles(tester, native, opened);
        native.preview.status[7] = status;
        final prompts = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_deck, (
          call,
        ) async {
          if (call.method != 'connectionPrompt') return true;
          prompts.add(call);
          expect(native.preview.stopped, [7]);
          return {'code': 'Ab12Cd', 'remember': true};
        });
        final result = await _event(tester, 'quickConnect', [
          107,
          '192.168.1.7',
          53980,
          null,
        ], _files);
        expect(result, isNull);
        expect((prompts.single.arguments as List).take(2), [107, true]);
        expect(native.passwords.map((password) => password.stored), [
          true,
          false,
        ]);
        expect(native.passwords.last.code, 'Ab12Cd');
        expect(opened, [107, 8]);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
  for (final scenario in ['cancel', 'second failure', 'changed identity']) {
    testWidgets('file password retry stops on $scenario', (tester) async {
      final native = _ConnectionDesktop();
      final opened = <int>[];
      await _homeWithFiles(tester, native, opened);
      native.preview.status[7] = scenario == 'changed identity' ? 5 : 4;
      native.preview.status[8] = 4;
      var prompts = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_deck, (
        call,
      ) async {
        if (call.method != 'connectionPrompt') return true;
        prompts++;
        return scenario == 'cancel'
            ? null
            : {'code': 'Ab12Cd', 'remember': false};
      });
      final result = await _event(tester, 'quickConnect', [
        107,
        '192.168.1.7',
        53980,
        null,
      ], _files);
      expect(prompts, scenario == 'changed identity' ? 0 : 1);
      expect(
        result,
        scenario == 'cancel'
            ? isNull
            : contains(scenario == 'changed identity' ? '指纹' : '密码'),
      );
      expect(
        native.preview.stopped,
        scenario == 'second failure' ? [7, 8] : [7],
      );
      expect(opened, [107]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('rejected selection of existing external wall and group update', (
    tester,
  ) async {
    final native = _ConnectionDesktop();
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _deck,
      (_) async => false,
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
      call,
    ) async {
      calls.add(call);
      return call.method != 'snapshotSession';
    });
    await _mount(
      tester,
      AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
    );
    await _event(tester, 'wallCountChanged', {
      'count': 1,
      'targets': [_launch(7).encode()],
    });
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('添加设备'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('局域网 IP'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(AddDeviceDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), '192.168.1.7');
    await tester.enterText(fields.at(2), 'Ab12Cd');
    await tester.enterText(fields.at(3), '新分组');
    await tester.pump();
    await tester.tap(find.text('添加并连接'));
    await tester.pumpAndSettle();
    expect(
      calls.where((call) => call.method == 'snapshotSession'),
      hasLength(1),
    );
    expect(
      native.localCalls.where((op) => op['operation'] == 'set_recent_group'),
      isEmpty,
    );
    expect(native.passwords, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('connection dies behind unanswered fingerprint', (tester) async {
    final native = _HomeDesktop()
      ..info = const DesktopInfo(identity: '01-02-03');
    native.preview.state = const PreviewState(status: 12);
    final prompt = Completer<bool>();
    final prompts = <Map>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_deck, (
      call,
    ) async {
      if (call.method != 'connectionPrompt') return true;
      prompts.add(call.arguments[2]);
      if (prompts.last.containsKey('cancelPrompt')) return true;
      return prompt.future;
    });
    await _mount(
      tester,
      AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
    );
    const devices = [
      {'recent': true, 'address': '192.168.1.7', 'port': 53980},
    ];
    final first = _event(tester, 'connectTargets', devices);
    await tester.pump();
    expect(prompts.single['fingerprint'], '01-02-03');
    native.preview.state = const PreviewState(status: 3);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(native.preview.stopped, [7]);
    expect(prompts.last['cancelPrompt'], prompts.first['promptId']);
    expect(await first, contains('已结束'));
    final other = await _event(tester, 'connectTargets', devices);
    expect(other, contains('已结束'));
    prompt.complete(true);
    await tester.pumpAndSettle();
    expect(native.preview.stopped, [7, 7]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('wall ID dialog during pending close', (tester) async {
    final native = _SlowHistory();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _wall,
      (_) async => true,
    );
    await _mount(
      tester,
      WallWindowScreen(
        native: native,
        validator: _Validator(),
        initial: WallWindowLaunch(sessions: [_launch(1)]),
      ),
    );
    await tester.tap(find.text('添加设备'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(NdPopoverSurface),
        matching: find.text('通过设备 ID 添加'),
      ),
    );
    await tester.pumpAndSettle();
    expect(native.pending, isTrue);
    final closing = _event(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    expect(find.text('关闭屏幕墙？'), findsOneWidget);
    native.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AddDeviceDialog), findsNothing);
    expect(find.text('断开并关闭').hitTestable(), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await closing;
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('home broadcasts disabled password saving to open windows', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_deck, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_deck, null));
    await _mount(
      tester,
      AppShell(
        desktop: _HomeDesktop()..savePasswords = false,
        validator: _Validator(),
        defaultDirectory: '',
      ),
    );
    expect(
      calls.where((call) => call.method == 'savePasswords').single.arguments,
      isFalse,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'only a rejected prompt in a live window reports a routing error',
    (tester) async {
      var active = true;
      Object? reply = false;
      var closeOnReply = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_deck, (
        call,
      ) async {
        expect(call.method, 'connectionPrompt');
        if (closeOnReply) active = false;
        return reply;
      });
      Future<String?> prompt() async {
        final source = WindowConnection(
          tab: 0,
          files: false,
          active: () => active,
        );
        expect(await source.confirmIdentity('工作站', '01-02'), isFalse);
        return source.error;
      }

      expect(await prompt(), '无法在当前窗口完成验证。');
      reply = null;
      expect(await prompt(), isNull);
      reply = false;
      closeOnReply = true;
      expect(await prompt(), isNull);
    },
  );

  testWidgets(
    'a duplicate arriving during connection stops only the new viewer and skips grouping',
    (tester) async {
      final native = _HomeDesktop();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _deck,
        (_) async => true,
      );
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('添加设备'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('局域网 IP'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(AddDeviceDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), '192.168.1.7');
      await tester.enterText(fields.at(2), 'Ab12Cd');
      await tester.enterText(fields.at(3), '研发部');
      await tester.pump();
      native.preview.state = const PreviewState(status: 1);
      await tester.tap(find.text('添加并连接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('正在连接'), findsOneWidget);

      // A wall session for the same target has already popped into a deck.
      final existing = const SessionWindowLaunch(
        viewer: 9,
        address: '192.168.1.7',
        port: 53980,
        origin: null,
        settings: DesktopSettings(),
        saved: true,
      ).encode();
      await _event(tester, 'wallCountChanged', {
        'count': 1,
        'targets': [existing],
      });
      expect(
        await _event(tester, 'popOutSession', _wallSnapshot(existing)),
        isFalse,
      );
      native.preview.state = const PreviewState(
        status: 2,
        width: 1920,
        height: 1080,
      );
      expect(await _event(tester, 'popOutSession', existing), isFalse);
      expect(
        await _event(
          tester,
          'popOutSession',
          _wallSnapshot(existing, attempt: 2),
        ),
        isFalse,
      );
      expect(
        await _event(tester, 'popOutSession', _wallSnapshot(existing)),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(native.preview.stopped, [7]);
      expect(
        native.localCalls.where((r) => r['operation'] == 'set_recent_group'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'file quick connect asks for a missing password in the originating file deck',
    (tester) async {
      final native = _HomeDesktop();
      native.collaboration.grant |= CollaborationCapability.fileWrite.bit;
      final prompts = <MethodCall>[];
      final files = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_files, (call) async {
        files.add(call);
        return true;
      });
      messenger.setMockMethodCallHandler(_deck, (call) async {
        if (call.method != 'connectionPrompt') return true;
        prompts.add(call);
        return {'code': 'Ab12Cd', 'remember': false};
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await _event(tester, 'wallCountChanged', {
        'count': 1,
        'targets': [_launch(9).encode()],
      });
      expect(
        await _event(tester, 'requestFiles', {
          'tab': 9,
          'viewer': 9,
          'paths': [],
        }),
        107,
      );
      final page = _sidebar(tester).destination;
      final result = _event(tester, 'quickConnect', [
        107,
        '192.168.1.8',
        53980,
        null,
      ], _files);
      await tester.pumpAndSettle();
      expect(await result, isNull);
      expect(prompts.single.arguments.take(2), [107, true]);
      expect(prompts.single.arguments.last['target'], '192.168.1.8:53980');
      expect(prompts.single.arguments.last['video'], isFalse);
      expect(
        files
            .where((call) => call.method == 'open')
            .map((call) => call.arguments['id']),
        [107, 7],
      );
      expect(find.byType(NdModal), findsNothing);
      expect(_sidebar(tester).destination, page);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'unsaved recent credentials stay inside the wall and a failed request returns a local toast',
    (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        calls.add(call);
        return call.method == 'connectTargets' ? '未能连接测试设备' : true;
      });
      await _mount(
        tester,
        WallWindowScreen(
          native: _HomeDesktop()..remembered = false,
          validator: _Validator(),
          initial: const WallWindowLaunch(),
        ),
      );
      await tester.tap(find.text('从近期连接添加'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('工作站'));
      await tester.pump();
      await tester.tap(find.text('加入屏幕墙 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('输入连接密码'), findsOneWidget);
      expect(calls.any((call) => call.method == 'connectTargets'), isFalse);
      await tester.enterText(
        find.byKey(const ValueKey('connection-password')),
        'Ab12Cd',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认连接'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'connectTargets');
      expect(calls.last.arguments.single['code'], 'Ab12Cd');
      expect(calls.any((call) => call.method == 'requestConnect'), isFalse);
      expect(find.text('未能连接测试设备'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a structured deck request routes the new viewer back to the initiating tab',
    (tester) async {
      final native = _HomeDesktop();
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_deck, (
        call,
      ) async {
        calls.add(call);
        return true;
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      final launch = _launch(9).encode();
      await _event(tester, 'wallCountChanged', {
        'count': 1,
        'targets': [launch],
      });
      expect(
        await _event(tester, 'popOutSession', _wallSnapshot(launch)),
        isTrue,
      );
      await tester.pumpAndSettle();
      final currentPage = _sidebar(tester).destination;
      final request = _event(tester, 'quickConnect', [
        9,
        {'address': '192.168.1.7', 'port': 53980, 'recent': true},
      ], _deck);
      await tester.pumpAndSettle();
      expect(await request, isNull);
      final opened = calls.where((call) => call.method == 'open');
      expect(opened, hasLength(2));
      expect(opened.last.arguments['inDeck'], 9);
      expect(opened.last.arguments['id'], 7);
      expect(native.preview.attached, isEmpty);
      expect(find.byType(NdModal), findsNothing);
      expect(_sidebar(tester).destination, currentPage);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'closing a wall during fingerprint verification cancels the viewer and ignores a late reply',
    (tester) async {
      final native = _HomeDesktop()
        ..info = const DesktopInfo(identity: '01-02-03');
      native.preview.state = const PreviewState(status: 12);
      final prompt = Completer<bool>();
      final requests = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_deck, (
        call,
      ) async {
        if (call.method != 'connectionPrompt') return true;
        requests.add(call);
        return prompt.future;
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      final request = _event(tester, 'connectTargets', [
        {
          'recent': true,
          'address': '192.168.1.7',
          'port': 53980,
          'group': '不应写入',
        },
      ]);
      await tester.pump();
      expect(requests.single.arguments, [
        0,
        false,
        {'target': '工作站', 'fingerprint': '01-02-03', 'promptId': isA<int>()},
      ]);
      expect(find.byType(NdModal), findsNothing);
      await _event(tester, 'wallClosed');
      await tester.pump(const Duration(milliseconds: 300));
      expect(native.preview.stopped, [7]);
      prompt.complete(true);
      await tester.pumpAndSettle();
      await request;
      expect(
        native.localCalls.any((op) => op['operation'] == 'set_recent_group'),
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'wall menus open locally and send targets without requesting home',
    (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        calls.add(call);
        return true;
      });
      await _mount(
        tester,
        WallWindowScreen(
          native: _HomeDesktop(),
          validator: _Validator(),
          initial: const WallWindowLaunch(),
        ),
      );
      Future<void> choose(String item) async {
        await tester.tap(find.text('添加设备'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(NdPopoverSurface),
            matching: find.text(item),
          ),
        );
        await tester.pumpAndSettle();
      }

      await choose('通过设备 ID 添加');
      expect(find.byType(AddDeviceDialog), findsOneWidget);
      expect(find.text('9 位设备 ID（例如 731 048 295）'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, '731048295');
      await tester.enterText(find.byType(TextField).at(1), 'Ab12Cd');
      await tester.enterText(find.byType(TextField).last, '工作组');
      await tester.pump();
      await tester.tap(find.text('添加并加入屏幕墙'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'connectTargets');
      expect(calls.last.arguments, [
        {
          'lan': false,
          'address': '731048295',
          'port': 0,
          'code': 'Ab12Cd',

          'remember': true,
          'group': '工作组',
        },
      ]);
      await choose('通过局域网 IP 添加');
      expect(find.text('远端 IP 与端口'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, '192.168.1.2:53990');
      await tester.enterText(find.byType(TextField).at(2), 'Ab12Cd');
      await _event(tester, 'savePasswords', false);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<NdCheckbox>(find.widgetWithText(NdCheckbox, '记住密码'))
            .onChanged,
        isNull,
      );
      await tester.tap(find.text('添加并加入屏幕墙'));
      await tester.pumpAndSettle();
      expect(calls.last.arguments.single['port'], 53990);
      expect(calls.last.arguments.single['remember'], isFalse);
      await _event(tester, 'savePasswords', true);
      await choose('从近期连接添加');
      expect(find.byType(RecentDevicePickerDialog), findsOneWidget);
      await tester.tap(find.text('工作站'));
      await tester.pump();
      await tester.tap(find.text('加入屏幕墙 (1)'));
      await tester.pumpAndSettle();
      expect(calls.last.arguments.single['recent'], isTrue);
      expect(
        calls.where((call) => call.method == 'connectTargets'),
        hasLength(3),
      );
      expect(calls.any((call) => call.method == 'requestConnect'), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'home connects silently and persists the optional group after success',
    (tester) async {
      final native = _HomeDesktop();
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        calls.add(call);
        return true;
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      final before = _sidebar(tester).destination;
      final result = _event(tester, 'connectTargets', [
        {
          'recent': true,
          'address': '192.168.1.7',
          'port': 53980,
          'group': ' 工作组 ',
        },
      ]);
      await tester.pumpAndSettle();
      expect(await result, isNull);
      expect(calls.map((call) => call.method), contains('addSession'));
      expect(_sidebar(tester).destination, before);
      expect(
        native.localCalls
            .where((row) => row['operation'] == 'set_recent_group')
            .single,
        {
          'operation': 'set_recent_group',
          'origin': null,
          'target': '192.168.1.7:53980',
          'name': '工作组',
        },
      );
      expect(find.byType(NdModal), findsNothing);
      expect(native.preview.attached, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  test(
    'wall launch carries the theme and sessions without duplicating a cold add',
    () {
      final session = _launch(7);
      final preferences = const WorkspacePreferences().withThemeMode(
        ThemeMode.dark,
      );
      final initial = WallWindowLaunch(
        preferences: preferences,
        sessions: [session],
      );
      final restored = WallWindowLaunch.decode(initial.encode());
      expect(restored.preferences.themeMode, ThemeMode.dark);
      expect(restored.sessions.single.viewer, 7);
      expect(WallWindowLaunch.decode(session.encode()).sessions, isEmpty);
    },
  );

  for (final supported in [true, false]) {
    testWidgets(
      'sidebar opens the wall in place with native support $supported',
      (tester) async {
        final calls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
          call,
        ) async {
          calls.add(call);
          return supported;
        });
        await _mount(
          tester,
          AppShell(validator: null, desktop: _HomeDesktop()),
        );
        final home = _sidebar(tester).destination;
        await tester.tap(find.byKey(const ValueKey('workspace-nav-wall')));
        await tester.pumpAndSettle();
        expect(calls.single.method, 'open');
        expect(
          WallWindowLaunch.decode(calls.single.arguments['launch']).sessions,
          isEmpty,
        );
        if (supported) {
          expect(_sidebar(tester).destination, home);
          expect(find.byType(WallPage), findsNothing);
          await tester.tap(find.byKey(const ValueKey('workspace-commands')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('打开屏幕墙'));
          await tester.pumpAndSettle();
          expect(calls.map((call) => call.method), ['open', 'open']);
          expect(_sidebar(tester).destination, home);
          await _event(tester, 'wallCountChanged', {
            'count': 2,
            'targets': [_launch(1).encode(), _launch(2).encode()],
          });
          await tester.pumpAndSettle();
          expect(_sidebar(tester).sessions, 2);
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('workspace-nav-wall')),
              matching: find.text('2'),
            ),
            findsOneWidget,
          );
          await tester.binding.setSurfaceSize(const Size(720, 520));
          await tester.pumpAndSettle();
          expect(_sidebar(tester).compact, isTrue);
          expect(
            find.descendant(
              of: find.byType(WorkspaceSidebar),
              matching: find.text('2'),
            ),
            findsOneWidget,
          );
          await _event(tester, 'wallClosed');
          await tester.pumpAndSettle();
          expect(_sidebar(tester).sessions, 0);
          expect(_sidebar(tester).destination, home);
        } else {
          expect(_sidebar(tester).destination, WorkspaceDestination.wall);
          expect(find.byType(WallPage), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('missing plugin keeps ownership in the calling engine', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _wall,
      (_) async => throw MissingPluginException(),
    );
    expect(await WallWindow.open(), isFalse);
    expect(await WallWindow.addSession(_launch(7)), isNull);
    expect(await WallWindow.popOutSession(_launch(7)), isFalse);
    expect(await WallWindow.requestFiles(7, 7, []), isNull);
  });

  testWidgets('a null native reply explicitly rejects a wall session', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _wall,
      (_) async => null,
    );
    expect(await WallWindow.addSession(_launch(7)), isFalse);
  });

  for (final outcome in ['rejected', 'unsupported', 'full']) {
    testWidgets('wall admission and fallback ownership when $outcome', (
      tester,
    ) async {
      final native = _HomeDesktop();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        if (call.method != 'addSession') return true;
        if (outcome == 'rejected') return false;
        if (outcome == 'full') {
          // The last slots were taken while the admission request was in flight.
          await _event(tester, 'wallCountChanged', {
            'count': 16,
            'targets': [for (var id = 10; id < 26; id++) _launch(id).encode()],
          });
        }
        throw MissingPluginException();
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdTappable, '工作站'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙'));
      await tester.pumpAndSettle();
      if (outcome == 'unsupported') {
        expect(find.byType(WallPage), findsOneWidget);
        expect(_sidebar(tester).sessions, 1);
        expect(native.preview.stopped, isEmpty);
      } else {
        expect(find.byType(WallPage), findsNothing);
        expect(_sidebar(tester).destination, WorkspaceDestination.devices);
        expect(_sidebar(tester).sessions, outcome == 'full' ? 16 : 0);
        expect(native.preview.stopped, [7]);
        expect(
          find.text(outcome == 'full' ? '已打开 16 路会话，请先断开一项。' : '屏幕墙未接收该会话。'),
          findsOneWidget,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'terminal status removes the stale tile but keeps the reconnectable tab until close',
    (tester) async {
      final native = _ConnectionDesktop();
      final deck = <MethodCall>[], wall = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final (channel, calls) in [(_deck, deck), (_wall, wall)]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });
      }
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      final launch = _launch(7).encode();
      final snapshot = {
        'count': 1,
        'targets': [launch],
      };
      await _event(tester, 'wallCountChanged', snapshot);
      expect(
        await _event(tester, 'popOutSession', _wallSnapshot(launch)),
        isTrue,
      );
      native.preview.status[7] = 11;
      await tester.pump(const Duration(seconds: 1));
      expect(_sidebar(tester).sessions, 1);
      expect(native.preview.forced, isEmpty);
      native.preview.status[7] = 3;
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(deck.where((c) => c.method == 'removeTab'), isEmpty);
      expect(wall.singleWhere((c) => c.method == 'removeSession').arguments, 7);
      expect(native.preview.forced, isEmpty);
      expect(await _event(tester, 'focusDeckTab', 7), isTrue);
      await _event(tester, 'closed', 7, _deck);
      await _event(tester, 'wallCountChanged', snapshot);
      await tester.pumpAndSettle();
      expect(_sidebar(tester).sessions, 0);
      expect(
        await _event(tester, 'popOutSession', _wallSnapshot(launch)),
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'replacement releases only an embedded tile and preserves tab ownership',
    (tester) async {
      final native = _ConnectionDesktop();
      final wall = WallController(native, onEnded: (_) {});
      addTearDown(wall.dispose);
      final old = wall.add(_launch(7), inDeck: true)!;
      old.tabEpoch = 31;
      native.preview.retain(7);
      native.preview.release(7); // The reconnecting tab releases its old view.
      expect(wall.replaceViewer(7, 7), isFalse);
      expect(wall.replaceViewer(7, 8), isTrue);
      expect(wall.byViewer(7), isNull);
      expect(wall.byViewer(8)?.tabEpoch, 31);
      expect(wall.byViewer(8)?.inDeck, isTrue);
      expect(wall.tiles, isEmpty);
      expect(native.preview.released, [7, 7]);
      expect(native.preview.detached, [7]);
      expect(native.preview.stopped, [7]);
      expect(
        wall.windowClosed(const SessionTabReturn(7, tabEpoch: 31)),
        isFalse,
      );
      expect(
        wall.windowClosed(const SessionTabReturn(8, tabEpoch: 30)),
        isFalse,
      );
      expect(
        wall.windowClosed(const SessionTabReturn(8, tabEpoch: 31)),
        isTrue,
      );
      expect(native.preview.released, [7, 7]);
      expect(wall.count, 0);
    },
  );

  for (final stillShared in [true, false]) {
    testWidgets(
      'a reconnected deck pins its new viewer and retires the old route, shared=$stillShared',
      (tester) async {
        final native = _ConnectionDesktop();
        final deck = <MethodCall>[], wall = <MethodCall>[];
        final messenger = tester.binding.defaultBinaryMessenger;
        for (final (channel, calls) in [(_deck, deck), (_wall, wall)]) {
          messenger.setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return true;
          });
        }
        await _mount(
          tester,
          AppShell(
            desktop: native,
            validator: _Validator(),
            defaultDirectory: '',
          ),
        );
        final launch = _launch(7).encode();
        final old = {
          'count': 1,
          'targets': [launch],
        };
        await _event(tester, 'wallCountChanged', old);
        expect(
          await _event(tester, 'popOutSession', _wallSnapshot(launch)),
          isTrue,
        );
        final epoch = SessionWindowLaunch.decode(
          deck.singleWhere((c) => c.method == 'open').arguments['launch'],
        ).tabEpoch;
        expect(native.preview.refs[7], 2);
        if (!stillShared) {
          native.preview.release(7);
          await _event(tester, 'wallClosed');
        }
        native.preview.release(7); // The failed deck connection.
        expect(await _event(tester, 'replaceViewer', [7, 0], _deck), isFalse);
        expect(await _event(tester, 'replaceViewer', [7, 8], _deck), isTrue);
        expect(native.preview.refs[7], stillShared ? 1 : 0);
        expect(
          wall
              .where((c) => c.method == 'removeSession')
              .map((c) => c.arguments),
          stillShared ? [7] : <int>[],
        );
        if (stillShared) native.preview.release(7);
        expect(await _event(tester, 'pinToWall', 7, _deck), isFalse);
        expect(await _event(tester, 'pinToWall', 8, _deck), isTrue);
        final added = SessionWindowLaunch.decode(
          wall.singleWhere((c) => c.method == 'addSession').arguments,
        );
        expect(added.viewer, 8);
        expect(added.tabEpoch, epoch);
        expect(native.preview.refs[8], 2);
        await _event(tester, 'wallCountChanged', old);
        await _event(tester, 'viewerEnded', 7, _deck);
        await _event(tester, 'closed', 7, _deck);
        expect(await _event(tester, 'focusDeckTab', 8), isTrue);
        native.preview.release(8);
        await _event(
          tester,
          'closed',
          SessionTabReturn(8, tabEpoch: epoch).encode(),
          _deck,
        );
        expect(await _event(tester, 'focusDeckTab', 8), isFalse);
        expect(native.preview.refs[8], 1);
        expect(native.preview.forced, isEmpty);
        expect(native.preview.stopped, [7]);
        native.preview.release(8);
        await _event(tester, 'wallClosed');
        await tester.pumpAndSettle();
        expect(_sidebar(tester).sessions, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('a reply from a closed wall cannot remove a newer shared tile', (
    tester,
  ) async {
    final native = _ConnectionDesktop();
    final messenger = tester.binding.defaultBinaryMessenger;
    final pending = Completer<bool>();
    var admissions = 0;
    messenger.setMockMethodCallHandler(_deck, (_) async => true);
    messenger.setMockMethodCallHandler(_wall, (call) async {
      if (call.method == 'addSession' && ++admissions == 1) {
        return pending.future;
      }
      return true;
    });
    await _mount(
      tester,
      AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
    );
    final launch = _launch(7).encode();
    await _event(tester, 'wallCountChanged', {
      'count': 1,
      'targets': [launch],
    });
    expect(
      await _event(tester, 'popOutSession', _wallSnapshot(launch)),
      isTrue,
    );
    native.preview.release(7);
    await _event(tester, 'wallClosed');
    final first = _event(tester, 'pinToWall', 7, _deck);
    await tester.pump();
    expect(admissions, 1);
    await _event(tester, 'wallClosed');
    expect(await _event(tester, 'pinToWall', 7, _deck), isTrue);
    pending.complete(false);
    expect(await first, isFalse);
    await tester.pumpAndSettle();
    expect(admissions, 2);
    expect(native.preview.refs[7], 2);
    expect(_sidebar(tester).sessions, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final accepted in [true, false]) {
    testWidgets(
      'adding an existing tab reuses its viewer and balances references (accepted=$accepted)',
      (tester) async {
        final native = _ConnectionDesktop();
        final messenger = tester.binding.defaultBinaryMessenger;
        final offers = <SessionWindowLaunch>[];
        final tabs = <MethodCall>[];
        messenger.setMockMethodCallHandler(_deck, (call) async {
          tabs.add(call);
          return true;
        });
        messenger.setMockMethodCallHandler(_wall, (call) async {
          if (call.method != 'addSession') return true;
          offers.add(SessionWindowLaunch.decode(call.arguments));
          return accepted;
        });
        await _mount(
          tester,
          AppShell(
            desktop: native,
            validator: _Validator(),
            defaultDirectory: '',
          ),
        );
        await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(NdTappable, '工作站'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(NdButton, '远程控制'));
        await tester.pumpAndSettle();
        final id = tabs.singleWhere((c) => c.method == 'open').arguments['id'];
        final attempts = native.passwords.length;
        final result = await _event(tester, 'connectTargets', [
          {
            'address': '192.168.1.7',
            'port': 53980,
            'recent': true,
            'reuseOnly': true,
          },
        ]);
        await tester.pumpAndSettle();
        expect(result, accepted ? isNull : isNotNull);
        expect(offers.single.viewer, id);
        expect(native.passwords, hasLength(attempts));
        expect(native.preview.retained, [id]);
        expect(native.preview.refs[id], accepted ? 2 : 1);
        expect(native.preview.stopped, isEmpty);
        expect(_sidebar(tester).sessions, accepted ? 1 : 0);
        if (accepted) {
          expect(await _event(tester, 'pinToWall', id, _deck), isTrue);
          expect(native.preview.retained, [id]);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('the wall picker marks a deck target and skips its password', (
    tester,
  ) async {
    final native = _HomeDesktop()..remembered = false;
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
      call,
    ) async {
      calls.add(call);
      return call.method == 'connectTargets' ? null : true;
    });
    await _mount(
      tester,
      WallWindowScreen(native: native, initial: const WallWindowLaunch()),
    );
    await _event(tester, 'deckState', [
      [null, '192.168.1.7', 53980, 7],
    ]);
    await tester.tap(find.text('从近期连接添加'));
    await tester.pumpAndSettle();
    expect(find.text('远控中'), findsOneWidget);
    await tester.tap(find.text('工作站').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入屏幕墙 (1)'));
    await tester.pumpAndSettle();
    final request =
        (calls.singleWhere((c) => c.method == 'connectTargets').arguments
                as List)
            .single;
    expect(request['reuseOnly'], isTrue);
    expect(request['code'], anyOf(isNull, isEmpty));
    expect(find.byType(NdModal), findsNothing);
    await _event(tester, 'addSession', _launch(7).encode(inDeck: true));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加设备'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从近期连接添加'));
    await tester.pumpAndSettle();
    expect(find.text('已在屏幕墙'), findsOneWidget);
    expect(find.text('远控中'), findsNothing);
    await tester.tap(find.text('工作站').last);
    await tester.pumpAndSettle();
    expect(find.text('加入屏幕墙 (1)'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('external wall exports live state and a view-only launch', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _wall,
      (call) async => true,
    );
    await _mount(
      tester,
      WallWindowScreen(
        native: native,
        initial: WallWindowLaunch(sessions: [_launch(7)]),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    final response = await _event(tester, 'snapshotSession', {
      'viewer': 7,

      'viewOnly': true,
    });
    final snapshot = SessionWindowLaunch.decode(response as String);
    expect(snapshot.viewer, 7);
    expect(snapshot.sourceGeneration, native.info.generation);
    expect(snapshot.connectionAttempt, 1);
    expect(snapshot.connectedAt, isNotNull);
    expect(snapshot.controlPaused, isTrue);
    expect(snapshot.virtualStartup, isNotNull);
    expect(await _event(tester, 'snapshotSession', {'viewer': 8}), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final attempt in <int?>[null, 0]) {
    testWidgets('unverified wall attempt $attempt never opens a tab', (
      tester,
    ) async {
      final native = _HomeDesktop()
        ..info = DesktopInfo(generation: 1, connectionAttempt: attempt);
      final messenger = tester.binding.defaultBinaryMessenger;
      var snapshots = 0, opened = 0;
      messenger.setMockMethodCallHandler(_wall, (call) async {
        if (call.method == 'snapshotSession') snapshots++;
        return true;
      });
      messenger.setMockMethodCallHandler(_deck, (call) async {
        if (call.method == 'open') opened++;
        return true;
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdTappable, '工作站'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '远程控制'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(snapshots, 0);
      expect(opened, 0);
      expect(
        find.textContaining('当前核心不支持跨窗口交接'),
        attempt == null ? findsOneWidget : findsNothing,
      );
      expect(
        find.textContaining('未能打开已有会话'),
        attempt == null ? findsNothing : findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'home requests a fresh wall snapshot before opening a shared tab',
    (tester) async {
      final native = _HomeDesktop();
      final messenger = tester.binding.defaultBinaryMessenger;
      final opened = <SessionWindowLaunch>[];
      String? initial;
      var snapshots = 0;
      messenger.setMockMethodCallHandler(_wall, (call) async {
        if (call.method == 'addSession') initial = call.arguments;
        if (call.method == 'snapshotSession') {
          snapshots++;
          expect(call.arguments['viewer'], 7);
          if (snapshots == 1) return false;
          return jsonEncode({
            ...jsonDecode(initial!) as Map,
            'connected_at_ms': 4242,
            'virtual_startup': snapshots == 2 ? 'creating' : 'active',
            'source_generation': snapshots == 3 ? 0 : 1,
            if (snapshots != 4) 'connection_attempt': snapshots == 5 ? 2 : 1,
            'sync_clipboard': false,
          });
        }
        return true;
      });
      messenger.setMockMethodCallHandler(_deck, (call) async {
        if (call.method == 'open') {
          opened.add(SessionWindowLaunch.decode(call.arguments['launch']));
        }
        return true;
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdTappable, '工作站'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙'));
      await tester.pumpAndSettle();
      expect(initial, isNotNull);
      for (var i = 1; i <= 6; i++) {
        await tester.tap(find.widgetWithText(NdButton, '远程控制'));
        await tester.pumpAndSettle();
        expect(opened, hasLength(i == 6 ? 1 : 0));
      }
      expect(snapshots, 6);
      expect(opened.single.connectionAttempt, 1);
      expect(opened.single.viewer, 7);
      expect(opened.single.connectedAt!.millisecondsSinceEpoch, 4242);
      expect(opened.single.syncClipboard, isFalse);
      expect(opened.single.virtualStartup?.name, 'active');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final epoch in <int?>[null, 2]) {
    testWidgets(
      'empty deck retires a pop-out with unknown return epoch ($epoch)',
      (tester) async {
        final native = MenuDesktopFixture(control: true);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          _wall,
          (call) async => true,
        );
        final initial = _launch(7);
        await _mount(
          tester,
          WallWindowScreen(
            native: native,
            initial: WallWindowLaunch(sessions: [initial]),
          ),
        );
        final wall = tester.widget<WallPage>(find.byType(WallPage)).wall;
        final tile = wall.tiles.single;
        final quality = tile.preferredQuality;
        expect(tile.canControl, isTrue);
        expect(await wall.popOut(tile), isTrue);
        if (epoch != null) {
          await _event(tester, 'deckState', {
            'revision': 1,
            'tabs': [
              [null, initial.address, initial.port, initial.viewer, epoch],
            ],
          });
        }
        expect(tile.inDeck, isTrue);
        expect(tile.tabEpoch, epoch);
        final returned = SessionTabReturn(
          7,
          tabEpoch: 9,
          connectionAttempt: 1,
          controlPaused: false,
          preferredQuality: SessionQualityPreset.high.at(30).withMaxMbps(3),
        );
        await _event(tester, 'deckState', {
          'revision': 2,
          'tabs': [],
          'returned': returned.encode(),
        });
        expect(tile.inDeck, isFalse);
        expect(tile.controlPaused, isTrue);
        expect(tile.canControl, isFalse);
        expect(tile.preferredQuality, quality);
        expect(await wall.popOut(tile), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('home forwards the tab return in the wall ownership update', (
    tester,
  ) async {
    final native = _HomeDesktop()
      ..info = MenuDesktopFixture(control: true).info;
    final messenger = tester.binding.defaultBinaryMessenger;
    final states = <Object>[];
    late SessionWindowLaunch opened;
    messenger.setMockMethodCallHandler(_wall, (call) async {
      if (call.method == 'deckState') states.add(call.arguments);
      return true;
    });
    messenger.setMockMethodCallHandler(_deck, (call) async {
      if (call.method == 'open') {
        opened = SessionWindowLaunch.decode(call.arguments['launch']);
      }
      return true;
    });
    await _mount(
      tester,
      AppShell(desktop: native, validator: _Validator(), defaultDirectory: ''),
    );
    final initial = _launch(7);
    await _event(tester, 'wallCountChanged', {
      'count': 1,
      'targets': [initial.encode()],
    });
    expect(
      await _event(tester, 'popOutSession', _wallSnapshot(initial.encode())),
      isTrue,
    );
    final active = states.last;
    expect(opened.tabEpoch, isNotNull);
    final returned = SessionTabReturn(
      7,
      tabEpoch: opened.tabEpoch,
      connectionAttempt: 1,
      controlPaused: true,
      preferredQuality: SessionQualityPreset.high.at(30).withMaxMbps(3),
    );
    final before = states.length;
    await _event(tester, 'closed', returned.encode(), _deck);
    expect(states, hasLength(before + 1));
    final closed = states.last;
    await _event(tester, 'closed', returned.encode(), _deck);
    expect(states, hasLength(before + 1));
    await tester.pumpWidget(const SizedBox.shrink());

    // A separate engine consumes the actual serialized home messages.
    await _mount(
      tester,
      WallWindowScreen(
        native: native,
        initial: WallWindowLaunch(sessions: [initial]),
      ),
    );
    final wall = tester.widget<WallPage>(find.byType(WallPage)).wall;
    final tile = wall.tiles.single;
    expect(tile.canControl, isTrue);
    await _event(tester, 'deckState', active);
    expect(tile.inDeck, isTrue);
    expect(tile.canControl, isFalse);
    expect(tile.tabEpoch, opened.tabEpoch);
    expect(
      await _event(tester, 'deckState', {
        'revision': (closed as Map)['revision'],
        'tabs': [
          [null, initial.address, initial.port, initial.viewer, 'bad'],
        ],
      }),
      isFalse,
    );
    expect(tile.inDeck, isTrue);
    await _event(tester, 'deckState', closed);
    expect(tile.inDeck, isFalse);
    expect(tile.controlPaused, isTrue);
    expect(tile.canControl, isFalse);
    final snapshot = SessionWindowLaunch.decode(
      await _event(tester, 'snapshotSession', {'viewer': 7}) as String,
    );
    expect(snapshot.controlPaused, isTrue);
    expect(
      snapshot.preset.quality!.toPreference(),
      returned.preferredQuality!.toPreference(),
    );
    tile.toggleControl();
    expect(tile.canControl, isTrue);
    expect(await _event(tester, 'deckState', active), isFalse);
    expect(await _event(tester, 'deckState', closed), isFalse);
    expect(tile.canControl, isTrue);
    expect(tile.preferredQuality.maxMbps, 3);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final scenario in ['reconnected', 'new reply', 'timeout', 'closed']) {
    testWidgets('wall rejects a pending snapshot after $scenario', (
      tester,
    ) async {
      final preview = _ConnectionPreview();
      final native = _HomeDesktop(preview: preview)
        ..info = const DesktopInfo(generation: 1, connectionAttempt: 1);
      final completion = Completer<void>();
      final messenger = tester.binding.defaultBinaryMessenger;
      final opened = <SessionWindowLaunch>[];
      String? initial;
      var snapshots = 0;
      messenger.setMockMethodCallHandler(_wall, (call) async {
        if (call.method == 'addSession') initial = call.arguments;
        if (call.method == 'snapshotSession') {
          snapshots++;
          expect(call.arguments['viewer'], 7);
          await completion.future;
          return _wallSnapshot(
            initial!,
            attempt: scenario == 'new reply' ? 2 : 1,
          );
        }
        return true;
      });
      messenger.setMockMethodCallHandler(_deck, (call) async {
        if (call.method == 'open') {
          opened.add(SessionWindowLaunch.decode(call.arguments['launch']));
        }
        return true;
      });
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdTappable, '工作站'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙'));
      await tester.pumpAndSettle();
      expect(initial, isNotNull);
      await tester.tap(find.widgetWithText(NdButton, '远程控制'));
      await tester.pump();
      expect(snapshots, 1);
      switch (scenario) {
        case 'reconnected':
        case 'new reply':
          if (scenario == 'reconnected') {
            preview.status[7] = 11;
            await tester.pump(const Duration(milliseconds: 1100));
            preview.status[7] = 2;
          }
          // The first picture of the new connection also has generation 1.
          native.info = const DesktopInfo(generation: 1, connectionAttempt: 2);
          await tester.pump();
        case 'timeout':
          await tester.pump(const Duration(milliseconds: 3250));
        case 'closed':
          await _event(tester, 'wallClosed');
          await tester.pump();
      }
      completion.complete();
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(native.preview.retained, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'a device shares one viewer with the deck and force disconnect clears both views',
    (tester) async {
      final native = _HomeDesktop();
      native.collaboration.grant |= CollaborationCapability.fileWrite.bit;
      final messages = <MethodCall>[];
      final deck = <MethodCall>[];
      final files = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final (channel, calls) in [
        (_wall, messages),
        (_deck, deck),
        (_files, files),
      ]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });
      }
      await _mount(
        tester,
        AppShell(
          desktop: native,
          validator: _Validator(),
          defaultDirectory: '',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdTappable, '工作站'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙'));
      await tester.pumpAndSettle();
      final added = messages.singleWhere((call) => call.method == 'addSession');
      final launch = SessionWindowLaunch.decode(added.arguments);
      expect(launch.viewer, 7);
      expect(_sidebar(tester).sessions, 1);
      expect(_sidebar(tester).destination, WorkspaceDestination.devices);
      expect(find.text('查看屏幕墙'), findsOneWidget);
      expect(find.byType(WallPage), findsNothing);
      expect(native.preview.attached, isEmpty);
      expect(
        await _event(tester, 'requestFiles', {
          'tab': 7,
          'viewer': 7,
          'paths': [],
        }),
        107,
      );
      expect(native.companions, [7]);
      expect(
        files.singleWhere((call) => call.method == 'open').arguments['id'],
        107,
      );
      expect(
        await _event(tester, 'popOutSession', _wallSnapshot(launch.encode())),
        isTrue,
      );
      expect(
        deck.singleWhere((call) => call.method == 'open').arguments['id'],
        7,
      );
      await tester.pumpAndSettle();
      expect(_sidebar(tester).sessions, 1);
      expect(native.preview.refs[7], 2);
      expect(find.text('会话中'), findsNWidgets(2));
      expect(await _event(tester, 'focusDeckTab', 7), isTrue);
      expect(deck.last.method, 'focus');
      expect(native.preview.attached, isEmpty);
      expect(native.preview.stopped, isEmpty);
      await _event(tester, 'viewerEnded', 7, _deck);
      await tester.pumpAndSettle();
      expect(native.preview.forced, [7]);
      expect(
        messages.singleWhere((c) => c.method == 'removeSession').arguments,
        7,
      );
      expect(deck.singleWhere((c) => c.method == 'removeTab').arguments, 7);
      expect(_sidebar(tester).sessions, 0);
      final connecting = _event(tester, 'requestConnect');
      await tester.pumpAndSettle();
      expect(find.byType(AddDeviceDialog), findsOneWidget);
      expect(find.text('添加设备到屏幕墙'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await connecting;
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'standalone wall keeps rendering and restores input when the deck tab closes',
    (tester) async {
      final appearance = ValueNotifier(ThemeMode.light);
      addTearDown(appearance.dispose);
      final native = _HomeDesktop();
      final counts = <int>[];
      final messages = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        messages.add(call.method);
        if (call.method == 'wallCountChanged') {
          counts.add(call.arguments['count']);
          expect(call.arguments['targets'], hasLength(counts.last));
        } else if (call.method == 'popOutSession') {
          expect(native.preview.detached, isEmpty);
          final launch = SessionWindowLaunch.decode(call.arguments);
          expect(launch.viewer, 7);
          expect(launch.preferences.themeMode, ThemeMode.dark);
          expect(launch.preferences.tabShowDeviceCode, isTrue);
          expect(launch.preferences.savePasswords, isFalse);
        }
        return true;
      });
      await _mount(
        tester,
        WallWindowScreen(
          native: native,
          initial: const WallWindowLaunch(),
          appearance: appearance,
        ),
        size: const Size(720, 460),
      );
      expect(messages.first, 'wallReady');
      expect(
        tester.getSize(find.byKey(const ValueKey('wall-window-bar'))).height,
        38,
      );
      expect(
        tester
            .widget<WindowCaptionButtons>(find.byType(WindowCaptionButtons))
            .allowMaximize,
        isTrue,
      );
      expect(
        tester
            .widget<WindowDragRegion>(find.byType(WindowDragRegion))
            .allowMaximize,
        isTrue,
      );
      await tester.tap(find.text('通过 ID / IP 添加'));
      await tester.pumpAndSettle();
      expect(find.byType(AddDeviceDialog), findsOneWidget);
      expect(messages, isNot(contains('requestConnect')));
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(await _event(tester, 'addSession', _launch(7).encode()), isTrue);
      expect(await _event(tester, 'addSession', _launch(7).encode()), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));
      await tester.pumpAndSettle();
      await _event(tester, 'tabShowDeviceCode', true);
      await _event(tester, 'savePasswords', false);
      appearance.value = ThemeMode.dark;
      await tester.pump();
      expect(native.preview.attached, [7]);
      expect(find.text('监控 1 台'), findsOneWidget);
      final tile = find.byType(ScreenTile);
      await tester.tap(tile);
      await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 10));
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(messages, contains('popOutSession'));
      expect(counts, [0, 1]);
      expect(find.byType(ScreenTile), findsOneWidget);
      expect(find.text('独立窗控制中'), findsOneWidget);
      expect(native.preview.detached, isEmpty);
      await tester.tap(tile);
      await tester.pump(kDoubleTapTimeout);
      await tester.pumpAndSettle();
      expect(messages, contains('focusDeckTab'));
      await _event(tester, 'deckState', []);
      await tester.pumpAndSettle();
      expect(find.text('独立窗控制中'), findsNothing);
      expect(native.preview.attached, [7]);
      expect(native.preview.stopped, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(native.preview.stopped, [7]);
    },
  );

  testWidgets(
    'close confirmation keeps live sessions on cancel and stops all on approval',
    (tester) async {
      final native = MenuDesktopFixture();
      final messages = <MethodCall>[];
      List<int>? stoppedAtClose;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        messages.add(call);
        if (call.method == 'close') {
          stoppedAtClose = List.of(native.preview.stopped);
        }
        return true;
      });
      await _mount(
        tester,
        WallWindowScreen(
          native: native,
          initial: WallWindowLaunch(sessions: [_launch(1), _launch(2)]),
        ),
        platform: TargetPlatform.macOS,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('wall-traffic-lights'))).width,
        76,
      );
      expect(find.byType(WindowCaptionButtons), findsNothing);
      final page = tester.widget<WallPage>(find.byType(WallPage));
      expect(page.wall.columnsFor(1920, 16), 6);
      page.wall.setColumns(8);
      expect(page.wall.columnsFor(1920, 16), 8);
      page.wall.setColumns(0);
      final closing = _event(tester, 'requestCloseWindow');
      await tester.pumpAndSettle();
      expect(find.text('关闭屏幕墙？'), findsOneWidget);
      final blocked = _event(tester, 'connectionPrompt', {
        'target': '工作站',
        'fingerprint': '01-02',
      });
      await tester.pumpAndSettle();
      expect(find.text('核对设备指纹'), findsNothing);
      expect(await blocked, isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(await closing, isFalse);
      expect(native.preview.stopped, isEmpty);
      final confirmed = _event(tester, 'requestCloseWindow');
      await tester.pumpAndSettle();
      await tester.tap(find.text('断开并关闭'));
      await tester.pumpAndSettle();
      expect(stoppedAtClose, [
        1,
        2,
      ], reason: messages.map((m) => m.method).toString());
      expect(await confirmed, isTrue);
      expect(messages.last.method, 'close');
      expect(
        messages
            .where((call) => call.method == 'wallCountChanged')
            .last
            .arguments['count'],
        0,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'application quit waits for approval before tearing down the wall engine',
    (tester) async {
      final native = MenuDesktopFixture();
      final methods = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_wall, (
        call,
      ) async {
        methods.add(call.method);
        return true;
      });
      await _mount(
        tester,
        WallWindowScreen(
          native: native,
          initial: WallWindowLaunch(sessions: [_launch(1)]),
        ),
      );
      final response = _event(tester, 'requestCloseWindow', true);
      await tester.pumpAndSettle();
      expect(native.preview.stopped, isEmpty);
      await tester.tap(find.text('断开并退出'));
      await tester.pumpAndSettle();
      expect(await response, isTrue);
      expect(native.preview.stopped, [1]);
      expect(methods, isNot(contains('close')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a drop reaches its tile and rejected pop-out restores the active surface',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant |= CollaborationCapability.fileWrite.bit;
      final requests = <Object?>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_texture, (_) async => null);
      messenger.setMockMethodCallHandler(_wall, (call) async {
        if (call.method == 'requestFiles') {
          requests.add(call.arguments);
          return 109;
        }
        return call.method != 'popOutSession';
      });
      await _mount(
        tester,
        WallWindowScreen(
          native: native,
          initial: WallWindowLaunch(sessions: [_launch(7), _launch(9)]),
        ),
      );
      await tester.pump(const Duration(milliseconds: 240));
      await tester.pumpAndSettle();
      final second = find.byType(ScreenTile).last;
      final position = tester.getCenter(second);
      await _event(tester, 'filesDropped', ['no-position.txt'], _texture);
      await tester.pump();
      expect(requests, isEmpty);
      await _event(tester, 'filesDropped', {
        'paths': ['test.txt'],
        'position': [position.dx, position.dy],
      }, _texture);
      await tester.pump();
      expect(requests, [
        {
          'tab': 9,
          'viewer': 9,
          'paths': ['test.txt'],
        },
      ]);
      final wall = tester.widget<WallPage>(find.byType(WallPage)).wall;
      final selected = wall.tiles.last;
      expect(selected.texture, 9);
      expect(await wall.popOut(selected), isFalse);
      await tester.pumpAndSettle();
      expect(
        selected.texture,
        9,
        reason:
            'attached ${native.preview.attached}, detached ${native.preview.detached}',
      );
      expect(wall.wallCount, 2);
      wall.focus(selected);
      await tester.pumpAndSettle();
      expect(find.byType(FocusSessionView), findsOneWidget);
      await _event(tester, 'fullscreenChanged', true);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wall-window-bar')), findsNothing);
      await _event(tester, 'fullscreenChanged', false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wall-window-bar')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

class _Validator extends Fake implements TargetValidator {
  @override
  TargetIssue? checkDeviceId(String id) => null;
  @override
  int get defaultLanPort => 53980;
  @override
  TargetIssue? checkLan(String address, String port) => null;
}

class _HomeDesktop extends MenuDesktopFixture {
  _HomeDesktop({super.preview, super.collaboration});
  bool remembered = true;
  bool? savePasswords;
  final companions = <int>[];
  final explicitRequests = <int>[];
  @override
  int requestCompanionFiles(int viewer) {
    explicitRequests.add(viewer);
    return 107;
  }

  @override
  bool get supportsDirectory => false;
  @override
  Future<Object?> local(Map<String, Object?> request) async =>
      switch (request['operation']) {
        'workspace_preferences' when savePasswords != null => {
          'save_passwords': savePasswords,
        },
        'desktop_preferences' => throw StateError(
          'Receiver unavailable in test',
        ),
        'recent' => [
          {
            'address': '192.168.1.7',
            'port': 53980,
            'endpoint': '192.168.1.7:53980',
            'label': '工作站',
            'remembered': remembered,
            'connected_at': 7,
          },
        ],
        _ => super.local(request),
      };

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

  @override
  int connectCompanionFiles(int viewer) {
    companions.add(viewer);
    return 107;
  }
}
