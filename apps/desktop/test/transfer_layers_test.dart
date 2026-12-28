import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/connection/transport_engine.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
import 'package:twinsill_desktop/devices/devices_page.dart';
import 'package:twinsill_desktop/lan/connect_dialog.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_screen.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/session/session_clipboard.dart';
import 'package:twinsill_desktop/session/session_file_overlay.dart';
import 'package:twinsill_desktop/session/transfer_mini_pill.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/file_session_manager.dart';
import 'package:twinsill_desktop/transfer/file_transfer_window.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/transfer/transfer_page.dart';
import 'package:twinsill_desktop/transfer/window_file_drop.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';
import 'package:twinsill_desktop/wall/wall_controller.dart';
import 'package:twinsill_desktop/wall/wall_page.dart';

import '../test_support/session_menu_fixture.dart';

const _texture = MethodChannel('dev.nexdesk/m1_texture');
const _fileWindow = MethodChannel('dev.nexdesk/file_transfer_window');
const _target = (viewer: 7, label: '测试设备');
final _read = CollaborationCapability.fileRead.bit;
final _write = CollaborationCapability.fileWrite.bit;

Future<void> _nativeEvent(WidgetTester tester, String method, Object? args) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _texture.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );

void main() {
  late String selectedPath;
  setUp(() {
    selectedPath = r'C:\sample.txt';
    useEmbeddedWall();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _texture,
          (call) async => switch (call.method) {
            'selectDirectory' => r'C:\Other',
            'selectFiles' => [selectedPath],
            'defaultDownloadDirectory' => r'C:\Downloads',
            _ => null,
          },
        );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_texture, null);
  });

  testWidgets(
    'the file center opens and focuses an independent file tab without a wall slot',
    (tester) async {
      final backend = _FileBackend(fullSystem: true)
        ..grant = _read | _write
        ..mediaSample = const {'tasks': <Object?>[]};
      final native = _FileOnlyDesktop(backend);
      final wall = WallController(native, onEnded: (_) {})..show(true);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final files = _files(native, center);
      final messenger = tester.binding.defaultBinaryMessenger;
      final opened = <FileTransferWindowLaunch>[];
      final focused = <int>[];
      messenger.setMockMethodCallHandler(_fileWindow, (call) async {
        if (call.method == 'open') {
          opened.add(
            FileTransferWindowLaunch.decode(
              (call.arguments as Map)['launch'] as String,
            ),
          );
        } else if (call.method == 'focus') {
          focused.add(call.arguments as int);
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_fileWindow, null));
      await tester.binding.setSurfaceSize(const Size(1060, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TransferPage(
                  files: files,
                  transfers: center,
                  devices: const [_centerDevice],
                  connectDevice: (device, {required openWindow, batch}) async {
                    expect(openWindow, isTrue);
                    final existing = files.sessionFor(recentTarget(device));
                    if (existing != null) {
                      await files.show(existing);
                      return existing;
                    }
                    final launch = await NdModal.show<SessionWindowLaunch>(
                      context,
                      barrierDismissible: false,
                      builder: (_) => ConnectDialog(
                        native: native,
                        address: '192.168.0.7',
                        port: 53980,
                        origin: null,
                        label: _target.label,
                        password: ConnectionPassword(
                          code: 'A1b2C3',
                          control: false,
                          remember: false,
                          stored: false,
                          capabilities: _read | _write,
                        ),
                        settings: const DesktopSettings(),
                        videoEnabled: false,
                      ),
                    );
                    if (launch == null) return null;
                    final session = await files.add(launch);
                    if (session != null) await files.show(session);
                    return session;
                  },
                ),
              ),
            ),
          ),
        );
        final device = find.byKey(
          ValueKey(('file-center-open', _centerDevice.target)),
        );
        await tester.tap(device);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 160));
        await tester.pumpAndSettle();
        expect(native.requestedVideo, isFalse);
        expect(native.requestedCapabilities, _read | _write);
        expect(wall.count, 0);
        expect(wall.tiles, isEmpty);
        expect(files.sessions.single.launch.videoEnabled, isFalse);
        expect(native.preview.attached, isEmpty);
        expect(find.byType(DualPaneFileBrowser), findsNothing);
        expect(opened.single.viewer, _target.viewer);
        expect(opened.single.session.videoEnabled, isFalse);
        await tester.tap(device);
        await tester.pumpAndSettle();
        expect(opened, hasLength(1));
        expect(focused, [_target.viewer]);
        expect(native.connections, 1);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
        files.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'a delivery retries with a fresh manifest and never uses a manager grant',
    (tester) async {
      selectedPath = File('pubspec.yaml').absolute.path;
      final backend = _FileBackend()..grant = 0;
      final native = _FileOnlyDesktop(backend)..recent = [_recentJson];
      await tester.binding.setSurfaceSize(const Size(1060, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => NdToastOverlay(child: child!),
          home: AppShell(
            validator: _LanValidator(),
            desktop: native,
            defaultDirectory: '',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('workspace-nav-transfer')));
      await tester.pumpAndSettle();
      final files = tester
          .widget<TransferPage>(find.byType(TransferPage))
          .files;

      await tester.tap(find.text('添加文件'));
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('file-center-target'));
      final send = find.byKey(const ValueKey('file-center-confirm-send'));
      await tester.tap(
        find.byKey(ValueKey(('file-center-select', _centerDevice.target))),
      );
      await tester.enterText(input, '192.168.0.7：53980');
      await tester.pumpAndSettle();
      expect(find.text('1 项 → 1 台设备'), findsOneWidget);
      expect(find.text('已匹配下方勾选设备，发送时自动去重'), findsOneWidget);
      expect(find.byType(NdDeviceCollection), findsOneWidget);
      expect(find.byType(NdViewModeToggle), findsOneWidget);

      Future<void> connect() async {
        await tester.ensureVisible(send);
        await tester.tap(send);
        for (
          var i = 0;
          i < 5 &&
              find
                  .byKey(const ValueKey('connection-password'))
                  .evaluate()
                  .isEmpty;
          i++
        ) {
          await tester.runAsync(() => File(selectedPath).readAsString());
          await tester.pump();
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('仅请求对方接收所选文件或文件夹'), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('connection-password')),
          'A1b2C3',
        );
        await tester.pump();
        await tester.tap(find.text('确认连接'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
      }

      await connect();
      expect(native.requestedVideo, isFalse);
      expect(
        native.requestedCapabilities,
        CollaborationCapability.fileDrop.bit,
      );
      expect(native.manifest, [
        ('pubspec.yaml', File(selectedPath).lengthSync()),
      ]);
      expect(native.connections, 1);
      expect(find.text('被控端尚未授权文件传输。'), findsOneWidget);
      expect(
        tester.getBottomRight(find.text('被控端尚未授权文件传输。')).dy,
        lessThan(tester.getTopLeft(send).dy),
      );
      expect(native.preview.stopped, [_target.viewer]);
      expect(files.sessions, isEmpty);

      backend.grant = _read;
      await connect();
      expect(native.connections, 2);
      expect(files.sessions, isEmpty);
      expect(
        backend.requests.where((item) => item['operation'] == 'upload_path'),
        isEmpty,
      );
      expect(find.byType(DualPaneFileBrowser), findsNothing);

      backend.grant = CollaborationCapability.fileDrop.bit;
      await connect();
      expect(native.connections, 3);
      expect(native.endpoints, List.filled(3, _centerDevice.target));
      expect(
        backend.requests.where((item) => item['operation'] == 'upload_path'),
        [containsPair('path', selectedPath)],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a bare IP does not borrow the saved password for another port', (
    tester,
  ) async {
    selectedPath = File('pubspec.yaml').absolute.path;
    final backend = _FileBackend()..grant = 0;
    final native = _FileOnlyDesktop(backend)
      ..recent = [
        {
          ..._recentJson,
          'port': 60000,
          'endpoint': '192.168.0.7:60000',
          'remembered': true,
        },
      ];
    await tester.binding.setSurfaceSize(const Size(1060, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => NdToastOverlay(child: child!),
        home: AppShell(
          validator: _LanValidator(),
          desktop: native,
          defaultDirectory: '',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('workspace-nav-transfer')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加文件'));
    await tester.pumpAndSettle();
    final saved = sessionTarget(null, '192.168.0.7', 60000);
    final tile = find.byKey(ValueKey(('file-center-select', saved)));
    await tester.tap(tile);
    await tester.enterText(
      find.byKey(const ValueKey('file-center-target')),
      '192.168.0.7',
    );
    await tester.pumpAndSettle();
    expect(find.text('1 项 → 2 台设备'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('file-center-confirm-send')));
    final password = find.byKey(const ValueKey('connection-password'));
    for (var i = 0; i < 30 && password.evaluate().isEmpty; i++) {
      await tester.runAsync(() => File(selectedPath).readAsString());
      await tester.pump(const Duration(milliseconds: 150));
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(native.endpoints, [saved]);
    expect(native.stored, [true]);
    expect(password, findsOneWidget);
    backend.grant = CollaborationCapability.fileDrop.bit;
    await tester.enterText(password, 'A1b2C3');
    await tester.pump();
    await tester.tap(find.text('确认连接'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(native.endpoints, [saved, _centerDevice.target]);
    expect(native.stored, [true, false]);
    expect(
      backend.requests.where((r) => r['operation'] == 'upload_path'),
      hasLength(1),
    );
    expect(tester.widget<Semantics>(tile).properties.selected, isTrue);
    expect(find.text('1 项 → 1 台设备'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('only the window requesting files shows the viewer limit', (
    tester,
  ) async {
    final native = _FileOnlyDesktop(_FileBackend()..grant = _read | _write)
      ..full = true;
    await tester.binding.setSurfaceSize(const Size(1060, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => NdToastOverlay(child: child!),
        home: AppShell(
          validator: _LanValidator(),
          desktop: native,
          defaultDirectory: '',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('workspace-nav-wall')));
    await tester.pumpAndSettle();
    final page = find.byType(WallPage);
    final wall = tester.widget<WallPage>(page).wall;
    wall.add(_FileSession(native.collaboration).launch);
    await tester.pumpAndSettle();

    // A detached window receives the error through the platform channel.
    const codec = StandardMethodCodec();
    PlatformException? forwarded;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _fileWindow.name,
      codec.encodeMethodCall(const MethodCall('fromRemote', [7, 7, []])),
      (reply) {
        try {
          codec.decodeEnvelope(reply!);
        } on PlatformException catch (error) {
          forwarded = error;
        }
      },
    );
    await tester.pumpAndSettle();
    expect(forwarded?.code, 'file_connect');
    expect(forwarded?.message, NativeDesktop.viewerLimitMessage);
    expect(find.text(NativeDesktop.viewerLimitMessage), findsNothing);

    expect(
      await requestSessionFiles(tester.element(page), wall.sessions.single),
      isNull,
    );
    await tester.pumpAndSettle();
    expect(native.companionRequests, [7, 7]);
    expect(find.text(NativeDesktop.viewerLimitMessage), findsOneWidget);
    expect(find.text(fileConnectionFailure), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reconnect identifies a full viewer pool after password entry', (
    tester,
  ) async {
    final native = _FileOnlyDesktop(_FileBackend())..full = true;
    await tester.pumpWidget(
      MaterialApp(
        home: LanSessionScreen(
          native: native,
          launch: _FileSession(native.collaboration).launch,
        ),
      ),
    );
    await tester.pumpAndSettle();
    native.preview.state = const PreviewState(status: 3);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新连接'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('connection-password')),
      'A1b2C3',
    );
    await tester.pump();
    await tester.tap(find.text('确认连接'));
    await tester.pumpAndSettle();
    expect(native.connections, 1);
    expect(find.text(NativeDesktop.viewerLimitMessage), findsOneWidget);
    expect(find.text('请输入有效的连接密码。'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the device file button reuses the active desktop credentials', (
    tester,
  ) async {
    final backend = _FileBackend()..grant = _read | _write;
    final native = _FileOnlyDesktop(backend)
      ..info = const DesktopInfo(identity: 'verified')
      ..companionViewer = 17
      ..recent = [
        {
          'label': _target.label,
          'address': '192.168.0.7',
          'endpoint': '192.168.0.7:53980',
          'port': 53980,
        },
      ];
    final messenger = tester.binding.defaultBinaryMessenger;
    final opened = <FileTransferWindowLaunch>[];
    messenger.setMockMethodCallHandler(_fileWindow, (call) async {
      if (call.method != 'open') return false;
      opened.add(
        FileTransferWindowLaunch.decode(
          (call.arguments as Map)['launch'] as String,
        ),
      );
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_fileWindow, null));
    await tester.binding.setSurfaceSize(const Size(1060, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(
          validator: _LanValidator(),
          desktop: native,
          defaultDirectory: '',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('workspace-nav-wall')));
    await tester.pumpAndSettle();
    final wall = tester.widget<WallPage>(find.byType(WallPage)).wall;
    wall.add(
      const SessionWindowLaunch(
        viewer: 7,
        address: '192.168.0.7',
        port: 53980,
        origin: null,
        settings: DesktopSettings(),
        saved: false,
        displayName: '测试设备',
      ),
    );
    await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
    await tester.pumpAndSettle();
    tester.widget<DevicesPage>(find.byType(DevicesPage)).host!
      ..directoryStatus = 'online'
      ..directoryDevice = '123456789';
    await tester.tap(find.text(_target.label));
    await tester.pumpAndSettle();
    final files = find.descendant(
      of: find.byType(DevicesPage),
      matching: find.text('文件传输'),
    );
    await tester.tap(files);
    await tester.pumpAndSettle();
    expect(native.connections, 0);
    expect(native.companionRequests, [7]);
    expect(opened.single.viewer, 17);
    expect(opened.single.session.videoEnabled, isFalse);
    expect(opened.single.localDeviceCode, '123 456 789');

    await messenger.handlePlatformMessage(
      _fileWindow.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('closed', 17),
      ),
      (_) {},
    );
    native.companionViewer = 0;
    await tester.pumpAndSettle();
    await tester.tap(files);
    await tester.pumpAndSettle();
    expect(native.companionRequests, [7, 7]);
    expect(native.connections, 0);
    expect(find.byKey(const ValueKey('connection-password')), findsNothing);
    expect(find.textContaining('无法建立独立文件连接'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'the workbench delegates close confirmation and only prompts if the window route fails',
    (tester) async {
      final backend = _FileBackend()..grant = _read;
      final native = _FileOnlyDesktop(backend);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final files = _files(native, center);
      final messenger = tester.binding.defaultBinaryMessenger;
      var handlesClose = true;
      final requests = <int>[];
      messenger.setMockMethodCallHandler(_fileWindow, (call) async {
        if (call.method == 'requestClose') {
          requests.add(call.arguments as int);
          return handlesClose;
        }
        return call.method == 'open';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_fileWindow, null));
      await tester.binding.setSurfaceSize(const Size(1060, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        final session = (await files.add(
          const SessionWindowLaunch(
            viewer: 7,
            address: '192.168.0.7',
            port: 53980,
            origin: null,
            settings: DesktopSettings(),
            saved: false,
            videoEnabled: false,
          ),
        ))!;
        await files.show(session);
        expect(center.tasksFor(7).single.terminal, isFalse);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TransferPage(
                files: files,
                transfers: center,
                devices: [
                  FileCenterDevice(
                    _centerDevice.device,
                    connected: true,
                    writable: false,
                  ),
                ],
                connectDevice: (_, {required openWindow, batch}) async => null,
              ),
            ),
          ),
        );
        final disconnect = find.byTooltip('断开 ${_target.label} 的文件连接');
        await tester.tap(disconnect);
        await tester.pumpAndSettle();
        expect(requests, [7]);
        expect(find.text('断开文件连接？'), findsNothing);
        expect(native.preview.stopped, isEmpty);

        handlesClose = false;
        await tester.tap(disconnect);
        await tester.pumpAndSettle();
        expect(requests, [7, 7]);
        expect(find.text('断开文件连接？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(session.inWindow, isFalse);
        expect(native.preview.stopped, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        files.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'virtual drives are navigable and write grants gate rename and delete',
    (tester) async {
      final backend = _FileBackend(fullSystem: true);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      center.setSessions(center, [_target]);
      center.setDownloadRoot(r'C:\Downloads');
      final capabilities = ValueNotifier(_read);
      await tester.binding.setSurfaceSize(const Size(1080, 680));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ValueListenableBuilder(
                valueListenable: capabilities,
                builder: (_, value, _) => DualPaneFileBrowser(
                  native: backend,
                  transfers: center,
                  target: _target,
                  capabilities: value,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('可用目录 · 只读'), findsOneWidget);
        expect(find.byTooltip(r'管理 C:\'), findsNothing);
        await tester.tap(find.text(r'C:\'));
        await tester.pumpAndSettle();
        final name = find.text('远端样本.txt');
        expect(name, findsOneWidget);
        expect(find.byTooltip('管理 远端样本.txt'), findsNothing);
        capabilities.value |= _write;
        await tester.pumpAndSettle();
        expect(find.byTooltip('管理 远端样本.txt'), findsNothing);
        capabilities.value |= 0x100;
        await tester.pumpAndSettle();
        await tester.tap(name);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('管理 远端样本.txt'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('重命名'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '重命名后.txt');
        await tester.pump();
        await tester.tap(find.text('保存名称'));
        await tester.pumpAndSettle();
        expect(
          backend.requests,
          contains(
            equals({
              'operation': 'rename_remote',
              'from': ['drive-C', '远端样本.txt'],
              'to': ['drive-C', '重命名后.txt'],
            }),
          ),
        );
        Future<void> showDelete() async {
          await tester.tap(find.text('重命名后.txt'));
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip('管理 重命名后.txt'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('删除'));
          await tester.pumpAndSettle();
          expect(find.text('删除远端文件？'), findsOneWidget);
          expect(find.textContaining('目标设备  ${_target.label}'), findsOneWidget);
          expect(find.text(r'目标路径  C:\重命名后.txt'), findsOneWidget);
          expect(find.textContaining('永久删除 1 个文件，无法恢复'), findsOneWidget);
          expect(
            tester
                .widget<NdButton>(find.widgetWithText(NdButton, '删除'))
                .variant,
            NdButtonVariant.danger,
          );
        }

        await showDelete();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(
          backend.requests.where(
            (request) => request['operation'] == 'delete_remote',
          ),
          isEmpty,
        );
        await showDelete();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(
          backend.requests,
          contains(
            equals({
              'operation': 'delete_remote',
              'path': ['drive-C', '重命名后.txt'],
            }),
          ),
        );
        expect(find.text('重命名后.txt'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        capabilities.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'batch picker includes files and folders and applies one policy to the chosen devices',
    (tester) async {
      final backend = _FileBackend()
        ..grant = CollaborationCapability.fileDrop.bit;
      final native = MenuDesktopFixture(collaboration: backend);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      final files = _files(native, center);
      const targets = [
        (viewer: 2, label: '接收端 A'),
        (viewer: 3, label: '接收端 B'),
      ];
      for (final target in targets) {
        await files.add(
          SessionWindowLaunch(
            viewer: target.viewer,
            address: '192.168.0.${target.viewer}',
            port: 53980,
            origin: null,
            settings: const DesktopSettings(),
            saved: false,
            displayName: target.label,
            videoEnabled: false,
          ),
          delivery: true,
        );
      }
      await tester.binding.setSurfaceSize(const Size(1060, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TransferPage(
                files: files,
                transfers: center,
                devices: [
                  for (final target in targets)
                    FileCenterDevice(
                      RecentDevice(
                        endpoint: '192.168.0.${target.viewer}:53980',
                        address: '192.168.0.${target.viewer}',
                        port: 53980,
                        label: target.label,
                        remembered: false,
                      ),
                      online: true,
                      writable: true,
                    ),
                ],
                connectDevice: (device, {required openWindow, batch}) async {
                  expect(openWindow, isFalse);
                  expect(batch?.paths.length, 2);
                  expect(batch?.conflict, 'skip');
                  expect(files.sessionFor(recentTarget(device)), isNull);
                  return files.sessions.singleWhere(
                    (s) => s.target == recentTarget(device),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('添加文件'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(NdButton, '文件夹'));
        await tester.pumpAndSettle();
        expect(find.text('sample.txt'), findsOneWidget);
        expect(find.text('Other'), findsOneWidget);
        expect(find.byType(DualPaneFileBrowser), findsNothing);
        final remove = find.byKey(
          const ValueKey(('file-center-path', r'C:\sample.txt')),
        );
        await tester.tap(remove);
        await tester.pumpAndSettle();
        expect(find.text('sample.txt'), findsNothing);
        await tester.tap(find.widgetWithText(NdButton, '文件'));
        await tester.pumpAndSettle();
        final recipients = [
          for (final device
              in tester.widget<TransferPage>(find.byType(TransferPage)).devices)
            find.byKey(ValueKey(('file-center-select', device.target))),
        ];
        await tester.tap(recipients.first);
        await tester.tap(recipients.last);
        await tester.pumpAndSettle();
        expect(find.text('2 项 → 2 台设备'), findsOneWidget);
        await tester.tap(recipients.first);
        await tester.pumpAndSettle();
        expect(find.text('2 项 → 1 台设备'), findsOneWidget);
        await tester.tap(recipients.first);
        final policy = find.widgetWithText(NdSelect<String>, '保留两份');
        await tester.ensureVisible(policy);
        await tester.tap(policy);
        await tester.pumpAndSettle();
        await tester.tap(find.text('跳过'));
        await tester.pumpAndSettle();
        final send = find.text('确认发送');
        await tester.ensureVisible(send);
        await tester.tap(send);
        await tester.pumpAndSettle();
        final jobs = center.tasks
            .where((task) => task.uploadPath != null)
            .toList();
        expect(jobs.length, 4);
        expect(jobs.every((task) => task.conflict == 'skip'), isTrue);
        expect(
          backend.requests.where(
            (request) => request['operation'] == 'upload_path',
          ),
          everyElement(containsPair('conflict', 'skip')),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        files.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'browser browses while busy, resolves conflicts, and routes OS drops to the open folder',
    (tester) async {
      final backend = _FileBackend();
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      center.setSessions(center, [_target]);
      center.setDownloadRoot(r'C:\Downloads');
      await tester.binding.setSurfaceSize(const Size(1100, 690));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DualPaneFileBrowser(
                native: backend,
                transfers: center,
                target: _target,
                capabilities: _read | _write,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getCenter(find.text('主控端')).dx,
          lessThan(tester.getCenter(find.text('测试设备')).dx),
        );

        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('file-path-false')),
            matching: find.byKey(const ValueKey('nd-path-menu')),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('自定义目录…'));
        await tester.pumpAndSettle();
        expect(
          backend.requests,
          contains(equals({'operation': 'local_root', 'path': r'C:\Other'})),
        );
        await tester.tap(find.text('收件箱'));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(find.text('收件箱'));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('file-path-true')),
            matching: find.text('收件箱'),
          ),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('file-search-toggle-false')),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('file-search-false')),
          '报告',
        );
        await tester.pumpAndSettle();
        expect(find.text('不同名.txt'), findsOneWidget);
        expect(tester.getCenter(find.text('不同名.txt')).dx, greaterThan(550));
        await tester.tap(find.byKey(const ValueKey('file-row-false-报告.txt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('上传 →').first);
        await tester.pumpAndSettle();
        expect(find.text('有 1 个同名项目'), findsOneWidget);
        await tester.tap(find.text('开始传输'));
        await tester.pumpAndSettle();
        expect(
          backend.requests,
          contains(
            equals({
              'operation': 'transfer',
              'transfer': {
                'direction': 'upload',
                'source': <String>[],
                'destination': ['收件箱'],
                'items': ['报告.txt'],
                'conflict': 'keep_both',
              },
            }),
          ),
        );

        await tester.tap(find.byTooltip('新建文件夹').last);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '待办');
        await tester.pump();
        await tester.tap(find.text('创建'));
        await tester.pumpAndSettle();
        expect(
          backend.requests,
          contains(
            equals({
              'operation': 'directory',
              'path': ['收件箱', '待办'],
              'conflict': 'skip',
            }),
          ),
        );

        final hit = tester.getCenter(find.byType(WindowFileDrop));
        await _nativeEvent(tester, 'fileDrag', [hit.dx, hit.dy]);
        await tester.pump();
        expect(find.text('松开上传到当前文件夹'), findsOneWidget);
        await _nativeEvent(tester, 'filesDropped', {
          'paths': [r'C:\Shared\new.txt'],
          'position': [hit.dx, hit.dy],
        });
        await tester.pumpAndSettle();
        expect(find.text('松开上传到当前文件夹'), findsNothing);
        expect(
          backend.requests,
          contains(
            equals({
              'operation': 'upload_path',
              'path': r'C:\Shared\new.txt',
              'destination': ['收件箱'],
            }),
          ),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        center.dispose();
      }
    },
  );

  testWidgets(
    'read-only browser disables writes and stacks the panes on a narrow view',
    (tester) async {
      final backend = _FileBackend();
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      center.setSessions(center, [_target]);
      center.setDownloadRoot(r'C:\Downloads');
      await tester.binding.setSurfaceSize(const Size(560, 770));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DualPaneFileBrowser(
                native: backend,
                transfers: center,
                target: _target,
                capabilities: _read,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getCenter(find.text('主控端')).dy,
          lessThan(tester.getCenter(find.text('测试设备')).dy),
        );
        expect(find.text('共享目录 · 只读'), findsOneWidget);
        Finder tool(String label) => find.byWidgetPredicate(
          (widget) => widget is NdIconButton && widget.tooltip == label,
        );
        expect(
          tester.widget<NdIconButton>(tool('新建文件夹（需要写入权限）')).onPressed,
          isNull,
        );
        expect(tool('上传 →'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('file-row-false-报告.txt')));
        await tester.pumpAndSettle();
        expect(
          tester.widget<NdIconButton>(tool('上传 →').first).onPressed,
          isNull,
        );
        await tester.binding.setSurfaceSize(const Size(800, 240));
        await tester.pumpAndSettle();
        final local = tester.getCenter(find.text('主控端'));
        final remote = tester.getCenter(find.text('测试设备'));
        expect(local.dx, lessThan(remote.dx));
        expect(local.dy, closeTo(remote.dy, NdSpace.xs));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        center.dispose();
      }
    },
  );

  testWidgets(
    'approved quick drop queues without opening a second viewer and rejects a stale hover',
    (tester) async {
      final backend = _FileBackend();
      backend.mediaSample = const {'tasks': []};
      final session = _QuickSession(backend);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      var opened = 0;
      Future<void> show() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RemoteFileTransferScope(
                request: (viewer, paths) async {
                  opened++;
                  return 8;
                },
                child: TransferScope(
                  center: center,
                  child: SessionFileArea(
                    session: session,
                    preview: MenuPreviewFixture(),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      Future<void> drag() async {
        await _nativeEvent(tester, 'fileDrag', [120.0, 120.0]);
        await tester.pump();
      }

      Future<void> drop(String name) async {
        await _nativeEvent(tester, 'filesDropped', {
          'paths': [name],
          'position': [120.0, 120.0],
        });
        await tester.pumpAndSettle();
      }

      try {
        await show();
        await drag();
        expect(find.textContaining('同名保留两份'), findsOneWidget);
        expect(find.textContaining('「测试设备」的收件目录'), findsOneWidget);
        session.generation++;
        await show();
        expect(find.textContaining('同名保留两份'), findsNothing);
        await drop('stale');
        expect(center.tasks, isEmpty);
        await drag();
        await _nativeEvent(tester, 'fileDrag', null);
        await tester.pump();
        await drop('canceled');
        expect(center.tasks, isEmpty);
        await drag();
        await drop(r'C:\Shared\ok.bin');
        await drop(r'C:\Shared\duplicate.bin');
        expect(
          backend.requests,
          contains(
            equals({'operation': 'upload_path', 'path': r'C:\Shared\ok.bin'}),
          ),
        );
        expect(center.tasks.single.target.viewer, session.viewer);
        expect(opened, 0);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        session.clipboard.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'remote viewport stays interactive and sends drops to an independent file viewer',
    (tester) async {
      final backend = _FileBackend();
      final session = _FileSession(backend);
      final center = TransferCenter.withTransport(
        backend.request,
        backend.inspect,
      );
      center.setDownloadRoot(r'C:\Downloads');
      await tester.binding.setSurfaceSize(const Size(1120, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      try {
        var remoteClicks = 0, opened = 0;
        const files = (viewer: 17, label: '测试设备');
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RemoteFileTransferScope(
                request: (viewer, paths) async {
                  expect(viewer, _target.viewer);
                  if (paths.isEmpty) {
                    opened++;
                  } else {
                    center.setSessions(center, [files]);
                    center.uploadPaths(paths, [files]);
                  }
                  return files.viewer;
                },
                child: TransferScope(
                  center: center,
                  child: SessionFileArea(
                    session: session,
                    preview: MenuPreviewFixture(),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => remoteClicks++,
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(5, 5));
        expect(remoteClicks, 1);
        await _nativeEvent(tester, 'fileDrag', [200.0, 200.0]);
        await tester.pump();
        expect(find.text('松开上传到当前设备'), findsOneWidget);
        await _nativeEvent(tester, 'filesDropped', {
          'paths': [r'C:\Shared\drop.bin'],
          'position': [200.0, 200.0],
        });
        await tester.pumpAndSettle();
        expect(
          backend.requests,
          contains(
            equals({'operation': 'upload_path', 'path': r'C:\Shared\drop.bin'}),
          ),
        );
        expect(find.byType(TransferMiniPill), findsOneWidget);
        expect(find.text('drop.bin'), findsOneWidget);
        await tester.tap(find.text('打开文件窗口'));
        await tester.pumpAndSettle();
        expect(opened, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(center.tasksFor(_target.viewer), isEmpty);
        expect(
          center.tasksFor(files.viewer).where((task) => !task.terminal),
          isNotEmpty,
        );
        expect(
          backend.requests.where((request) => request['operation'] == 'task'),
          isEmpty,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        center.dispose();
      }
    },
  );

  testWidgets(
    'direct drop releases polling after viewer termination or dismissal',
    (tester) async {
      final backend = _FileBackend();
      final preview = MenuPreviewFixture();
      var viewer = 17, polls = 0;
      var phase = 'transferring';
      final center = TransferCenter.withTransport(backend.request, (_) {
        polls++;
        return {
          'tasks': [
            {'id': 1, 'label': '上传.txt', 'phase': phase, 'size': 100},
          ],
        };
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RemoteFileTransferScope(
                request: (_, _) async => viewer,
                child: TransferScope(
                  center: center,
                  child: SessionFileArea(
                    session: _FileSession(backend),
                    preview: preview,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        );
        Future<void> drop() async {
          await _nativeEvent(tester, 'filesDropped', {
            'paths': [r'C:\Shared\upload.txt'],
            'position': [200.0, 200.0],
          });
          await tester.pumpAndSettle();
        }

        await drop();
        expect(center.tracks(17), isTrue);
        preview.state = const PreviewState(status: 11);
        await tester.pump(TransferCenter.pollInterval);
        expect(center.tracks(17), isTrue);
        preview.state = const PreviewState(status: 3);
        await tester.pump(TransferCenter.pollInterval);
        expect(center.tracks(17), isFalse);
        expect(find.byType(TransferMiniPill), findsNothing);
        final afterStop = polls;
        await tester.pump(TransferCenter.pollInterval * 3);
        expect(polls, afterStop);

        viewer = 18;
        phase = 'complete';
        preview.state = const PreviewState(status: 2);
        await drop();
        expect(center.tracks(18), isTrue);
        await tester.tap(find.byTooltip('关闭传输提示'));
        await tester.pump();
        expect(center.tracks(18), isFalse);
        final afterDismiss = polls;
        await tester.pump(TransferCenter.pollInterval * 3);
        expect(polls, afterDismiss);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        center.dispose();
      }
    },
  );
}

FileSessionManager _files(MenuDesktopFixture native, TransferCenter center) =>
    FileSessionManager(
      native,
      center,
      onEnded: (_) {},
      localIdentity: () => (name: null, code: null),
    );

const _centerDevice = FileCenterDevice(
  RecentDevice(
    endpoint: '192.168.0.7:53980',
    address: '192.168.0.7',
    port: 53980,
    label: '测试设备',
    remembered: false,
  ),
  online: true,
);
const _recentJson = {
  'endpoint': '192.168.0.7:53980',
  'address': '192.168.0.7',
  'port': 53980,
  'label': '测试设备',
};

class _FileBackend extends MenuCollaborationFixture {
  var _id = 20;
  final _jobs = <int, List<Map<String, Object?>>>{};
  final bool fullSystem;
  String? remoteName = '远端样本.txt';

  _FileBackend({this.fullSystem = false}) {
    mediaSample = const {
      'tasks': [
        {
          'id': 1,
          'label': '已排队.txt',
          'phase': 'paused',
          'bytes': 10,
          'size': 100,
        },
      ],
    };
  }

  @override
  Map<String, Object?> inspect(int viewer) => {
    ...mediaSample,
    'tasks': [...(mediaSample['tasks'] as List), ...?_jobs[viewer]],
  };

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    requests.add(request);
    final operation = request['operation'];
    if (fullSystem && operation == 'list' && request['remote'] == true) {
      return {
        'ok': {
          'scope': 'full_system',
          'management': true,
          'entries': (request['path'] as List).isEmpty
              ? [
                  {
                    'name': 'drive-C',
                    'label': r'C:\',
                    'kind': 'directory',
                    'size': 0,
                  },
                ]
              : [
                  if (remoteName case final name?)
                    {'name': name, 'kind': 'file', 'size': 12},
                ],
        },
      };
    }
    if (operation == 'rename_remote') {
      remoteName = (request['to'] as List).last as String;
    }
    if (operation == 'delete_remote') remoteName = null;
    if (operation == 'transfer' || operation == 'upload_path') {
      final transfer = request['transfer'] as Map?;
      final path = request['path'] as String?;
      final name =
          path?.split(RegExp(r'[/\\]')).last ??
          (transfer!['items'] as List).first;
      final id = ++_id;
      (_jobs[viewer] ??= []).add({
        'id': id,
        'label': name,
        'direction': transfer?['direction'] ?? 'upload',
        'phase': 'transferring',
        'size': 100,
        'bytes': 20,
      });
      return {
        'ok': {'task': id},
      };
    }
    return switch (operation) {
      'list' => {
        'ok': {
          'entries':
              request['remote'] == true && (request['path'] as List).isEmpty
              ? [
                  {'name': '收件箱', 'kind': 'directory', 'size': 0},
                ]
              : [
                  {'name': '报告.txt', 'kind': 'file', 'size': 12},
                  {'name': '不同名.txt', 'kind': 'file', 'size': 27},
                ],
        },
      },
      'directory' => {
        'ok': {'name': (request['path'] as List).last},
      },
      _ => {'ok': null},
    };
  }
}

class _FileOnlyDesktop extends MenuDesktopFixture {
  _FileOnlyDesktop(_FileBackend backend)
    : super(
        collaboration: backend,
        preview: MenuPreviewFixture()..state = const PreviewState(status: 2),
      );

  bool? requestedVideo;
  List<(String, int?)> manifest = [];
  int? requestedCapabilities;
  int connections = 0;
  final endpoints = <SessionTarget>[];
  final stored = <bool>[];
  int companionViewer = 0;
  bool full = false;
  @override
  bool get viewerPoolFull => full;
  List<Map<String, Object?>> recent = [];
  final companionRequests = <int>[];

  @override
  bool get supportsDirectory => false;

  @override
  Future<Object?> local(Map<String, Object?> request) async =>
      switch (request['operation']) {
        'desktop_preferences' => throw StateError('No receiver in file test'),
        'recent' => recent,
        _ => super.local(request),
      };

  @override
  int connectCompanionFiles(int viewer) {
    companionRequests.add(viewer);
    return companionViewer;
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
    connections++;
    endpoints.add(sessionTarget(origin, address, port));
    stored.add(password.stored);
    manifest = delivery;
    requestedVideo = videoEnabled;
    requestedCapabilities = password.capabilities;
    return full ? 0 : _target.viewer;
  }
}

class _LanValidator extends Fake implements TargetValidator {
  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkLan(String address, String port) =>
      address == '192.168.0.7' && (port == '53980' || port == '60000')
      ? null
      : TargetIssue.address;
}

class _QuickSession extends _FileSession {
  _QuickSession(super.collaboration);
  int generation = 1;
  @override
  final clipboard = SessionClipboard();
  @override
  DesktopInfo get info =>
      DesktopInfo(canInput: true, quickFiles: 1, generation: generation);
  @override
  bool get canControl => true;
  @override
  bool allows(CollaborationCapability capability) => false;
}

class _FileSession extends Fake implements SessionDisplayController {
  _FileSession(this.collaboration);
  @override
  DesktopInfo get info => const DesktopInfo();

  @override
  final NativeCollaboration collaboration;

  @override
  int get viewer => _target.viewer;

  @override
  bool get displayAvailable => true;

  @override
  bool allows(CollaborationCapability capability) =>
      capability == CollaborationCapability.fileRead ||
      capability == CollaborationCapability.fileWrite;

  @override
  SessionWindowLaunch get launch => const SessionWindowLaunch(
    viewer: 7,
    address: '127.0.0.1',
    port: 53980,
    origin: null,
    settings: DesktopSettings(),
    saved: false,
    displayName: '测试设备',
  );

  @override
  void release() {}
}
