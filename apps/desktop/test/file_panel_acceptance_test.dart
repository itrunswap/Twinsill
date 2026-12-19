import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';

import '../test_support/file_panel_fixture.dart';
import '../test_support/session_menu_fixture.dart';

void main() {
  const library = String.fromEnvironment('NEXDESK_CORE_LIBRARY');
  final agent = Platform.environment['NEXDESK_FILE_PANEL_TEST_AGENT'];
  final data = Platform.environment['NEXDESK_DATA_DIR'];
  final profiles = ValueVariant<bool>(const {true, false});

  testWidgets('file dialog fits the default window with both panes and tasks', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1060, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final native = MenuCollaborationFixture()
      ..mediaSample = const {
        'local_root': r'C:\Users\local\Downloads',
        'tasks': [
          {
            'id': 1,
            'direction': 'upload',
            'phase': 'paused',
            'label': '传输样本.txt',
          },
        ],
      };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => NdButton(
              onPressed: () => NdModal.show<void>(
                context,
                builder: (_) => FilePanel(
                  native: native,
                  viewer: 1,
                  capabilities:
                      CollaborationCapability.fileRead.bit |
                      CollaborationCapability.fileWrite.bit,
                ),
              ),
              child: const Text('打开文件面板'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开文件面板'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('主控端'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(DualPaneFileBrowser),
        matching: find.text('被控端'),
      ),
      findsOneWidget,
    );
    expect(find.text('传输样本.txt'), findsOneWidget);
    for (final label in ['继续', '取消任务']) {
      final button = find.byTooltip(label);
      expect(button.hitTestable(), findsOneWidget);
      expect(tester.getSize(button).height, 28);
    }
    final close = find.text('关闭文件面板');
    expect(close.hitTestable(), findsOneWidget);
    expect(tester.getRect(close).bottom, lessThan(680));
    expect(tester.takeException(), isNull);
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(FilePanel), findsNothing);
  });

  testWidgets('an open file panel follows the configured download directory', (
    tester,
  ) async {
    final native = _DirectoryListing();
    final center = TransferCenter.withTransport(native.request, native.inspect);
    addTearDown(center.dispose);
    const target = (viewer: 1, label: '测试电脑');
    center.setSessions(center, [target]);
    center.setDownloadRoot(r'C:\Current');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilePanel(
            native: native,
            viewer: target.viewer,
            capabilities: CollaborationCapability.fileRead.bit,
            transfers: center,
            initialDirectory: r'C:\Outdated',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    center.setDownloadRoot(r'C:\Changed');
    await tester.pumpAndSettle();
    expect(
      native.requests
          .where((fields) => fields['operation'] == 'local_root')
          .map((fields) => fields['path']),
      [r'C:\Current', r'C:\Changed'],
    );
    expect(
      tester
          .widget<NdPathBar>(find.byKey(const ValueKey('file-path-false')))
          .path,
      r'C:\Changed',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    center.setSessions(center, const []);
  });

  testWidgets(
    'dragging a file to the remote folder previews and transfers it',
    (tester) async {
      final videoEnabled = profiles.currentValue!;
      final contents = List.generate(
        16384,
        (line) => 'NexDesk 双栏拖放验收 $line\n',
      ).join();
      const filename = '传输样本.txt';
      final preview = NativePreview.tryLoad()!;
      final desktop = NativeDesktop.tryLoad(preview)!;
      final collaboration = desktop.collaboration!;
      final capabilities =
          CollaborationCapability.fileRead.bit |
          CollaborationCapability.fileWrite.bit;
      const textureChannel = MethodChannel('dev.nexdesk/m1_texture');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(textureChannel, (_) async => null);
      addTearDown(
        () => messenger.setMockMethodCallHandler(textureChannel, null),
      );
      final parent = Directory(data!).resolveSymbolicLinksSync();
      final root = Directory(parent).createTempSync('file-panel-');
      expect(root.parent.resolveSymbolicLinksSync(), parent);
      final local = Directory('${root.path}/local')..createSync();
      final remote = Directory('${root.path}/remote/收件箱')
        ..createSync(recursive: true);
      File('${local.path}/$filename').writeAsStringSync(contents);
      File('${remote.path}/$filename').writeAsStringSync('现有文件');

      int? viewer, desktopViewer;
      Process? host;
      Future<void>? hostEvents;
      try {
        await tester.runAsync(() async {
          final process = await Process.start(
            agent!,
            [
              'host',
              '--listen',
              '127.0.0.1:0',
              '--volatile',
              '--share-root',
              remote.parent.path,
              if (!videoEnabled) ...['--screen', '4294967295'],
            ],
            environment: {'NEXDESK_DATA_DIR': '${root.path}/host'},
          );
          host = process;
          unawaited(process.stderr.drain<void>());
          final stages = {
            for (final kind in ['ready', 'request', 'active'])
              kind: Completer<Map<String, Object?>?>(),
          };
          // Keep draining stdout after admission. Otherwise progress events
          // can fill the process pipe and block the transfer under test.
          hostEvents = process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .forEach((line) {
                if (!line.startsWith('{') || stages['active']!.isCompleted) {
                  return;
                }
                final current = (jsonDecode(line) as Map)
                    .cast<String, Object?>();
                final stage = stages[current['event']];
                if (stage != null && !stage.isCompleted) {
                  stage.complete(current);
                }
              })
              .whenComplete(() {
                for (final stage in stages.values) {
                  if (!stage.isCompleted) stage.complete(null);
                }
              });
          Future<Map<String, Object?>> event(String kind) async =>
              await stages[kind]!.future.timeout(
                const Duration(seconds: 8),
                onTimeout: () => throw StateError('Missing host event $kind'),
              ) ??
              (throw StateError('Host exited before $kind'));

          final ready = await event('ready');
          final id = desktop.connect(
            '127.0.0.1',
            ready['port'] as int,
            ready['code'] as String,
            control: false,
            remember: false,
            stored: false,
            capabilities: capabilities,
            videoEnabled: videoEnabled,
          );
          expect(id, greaterThan(0));
          viewer = id;
          await _waitFor(() => preview.inspect(id).status == 12);
          expect(desktop.inspect(id).identity, ready['identity']);
          expect(desktop.trust(id), isTrue);
          final request = await event('request');
          expect(request['video_enabled'], videoEnabled);
          process.stdin.writeln(
            jsonEncode({
              'command': 'decide',
              'request': request['request'],
              'decision': 'view',
              'capabilities': capabilities,
            }),
          );
          await process.stdin.flush();
          await event('active');
          await _waitFor(() => preview.inspect(id).status == 2);
          // Both the video and file-only paths must publish identity without
          // requesting a media report or waiting for another desktop state.
          await _waitFor(() => desktop.inspect(id).hostName != null);
          final info = desktop.inspect(id);
          expect(info.remoteOs?.toLowerCase(), Platform.operatingSystem);
          final endpoint = "127.0.0.1:${ready['port']}";
          final timer = Stopwatch()..start();
          RecentDevice? saved;
          do {
            final rows = await desktop.local({'operation': 'recent'}) as List;
            saved = rows
                .whereType<Map>()
                .map(RecentDevice.fromJson)
                .where((row) => row.endpoint == endpoint)
                .firstOrNull;
            if (saved?.hostName == info.hostName &&
                saved?.hostOs == Platform.operatingSystem) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          } while (timer.elapsed < const Duration(seconds: 5));
          expect(saved?.hostName, info.hostName);
          expect(saved?.hostOs, Platform.operatingSystem);
          expect(saved?.label, endpoint);
          if (!videoEnabled) {
            expect(preview.inspect(id).width, 0);
            expect(preview.inspect(id).height, 0);
          }
          if (Platform.environment['NEXDESK_REQUIRE_NATIVE_TEST'] == '1') {
            expect(desktop.inspect(id).transportEngine, 'native-udp-v1');
          }
          if (videoEnabled) {
            // This connection never saved its password. The sibling has to
            // reuse the authenticated viewer and must not need another approval.
            desktopViewer = id;
            final sibling = desktop.connectCompanionFiles(id);
            expect(sibling, greaterThan(0));
            viewer = sibling;
            await _waitFor(() => preview.inspect(sibling).status == 2);
            expect(preview.inspect(sibling).width, 0);
            expect(preview.inspect(id).status, 2);
            expect(desktop.connectCompanionFiles(sibling), 0);
            await preview.stop(id);
            desktopViewer = null;
          }
        });
        // The request only carries read/write bits. The live file session also
        // reports the authenticated permission to modify existing files.
        final grant = collaboration.toolbarState(viewer!).grant!;
        expect(canChangeFiles(grant), isTrue);
        await tester.binding.setSurfaceSize(const Size(1120, 800));
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: FilePanel(
                native: collaboration,
                viewer: viewer!,
                capabilities: grant,
                initialDirectory: local.path,
              ),
            ),
          ),
        );
        final inbox = find.text('收件箱');
        await _waitForWidget(tester, inbox);
        await tester.tap(inbox);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(inbox);
        await _waitForWidget(
          tester,
          find.descendant(
            of: find.byKey(const ValueKey('file-path-true')),
            matching: inbox,
          ),
        );
        // Both panes contain the same name and finish listing independently.
        // Wait for the actual conflict and drag only the local row.
        final source = find.byKey(const ValueKey('file-row-false-$filename'));
        await _waitForWidget(tester, source);
        await _waitForWidget(
          tester,
          find.byKey(const ValueKey('file-row-true-$filename')),
        );
        final destination = tester.getCenter(find.text('被控端'));
        final origin = tester.getCenter(source);
        await tester.dragFrom(origin, destination - origin);
        await tester.pumpAndSettle();
        expect(find.text('上传到被控端'), findsOneWidget);
        expect(find.text('目标目录  被控端 · 收件箱'), findsOneWidget);
        await tester.tap(find.widgetWithText(NdSelect<String>, '保留两份'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('替换同名文件，合并同名目录'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认替换并传输'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('传输任务'));
        await _waitForWidget(tester, find.text('已完成 · SHA-256 已校验'));
        expect(File('${remote.path}/$filename').readAsStringSync(), contents);
        await tester.runAsync(() async {
          final previous = WorkspacePreferences.fromJson(
            await desktop.local({'operation': 'workspace_preferences'}),
          );
          Future<void> saveAutoOpen(bool enabled) async {
            await desktop.local({
              'operation': 'save_workspace_preferences',
              'settings': previous
                  .withValue(
                    WorkspacePreferences.autoOpenDownloadDirKey,
                    enabled,
                  )
                  .toJson(),
            });
          }

          final opened = <String>[];
          final mainOpened = <String>[];
          final mainDownloads = desktop.completedDownloadDirectories().listen(
            mainOpened.add,
          );
          final downloaded = desktop.completedDownloadDirectories().listen(
            opened.add,
          );
          try {
            await saveAutoOpen(true);
            final created = await collaboration.request(viewer!, {
              'operation': 'directory',
              'path': ['收件箱', '新文件夹'],
              'conflict': 'keep_both',
            });
            expect(created['ok'], {'name': '新文件夹'});
            expect(Directory('${remote.path}/新文件夹').existsSync(), isTrue);
            final localFolder = await collaboration.request(viewer!, {
              'operation': 'directory',
              'remote': false,
              'path': ['本机新建'],
              'conflict': 'skip',
            });
            expect(localFolder['ok'], {'name': '本机新建'});
            expect(Directory('${local.path}/本机新建').existsSync(), isTrue);
            await collaboration.request(viewer!, {
              'operation': 'rename_local',
              'from': ['本机新建'],
              'to': ['本机已重命名'],
            });
            expect(Directory('${local.path}/本机已重命名').existsSync(), isTrue);
            await collaboration.request(viewer!, {
              'operation': 'delete_local',
              'path': ['本机已重命名'],
            });
            expect(Directory('${local.path}/本机已重命名').existsSync(), isFalse);
            final picked = File('${root.path}/bulk-selected.txt');
            await picked.writeAsString(contents);
            final replacement = File('${remote.path}/新文件夹/bulk-selected.txt')
              ..writeAsStringSync('旧版本');
            final response = await collaboration.request(viewer!, {
              'operation': 'upload_path',
              'path': picked.path,
              'destination': ['收件箱', '新文件夹'],
              'conflict': 'replace',
            });
            final task = (response['ok'] as Map)['task'];
            await _waitFor(() {
              final info = collaboration.inspect(viewer!);
              final tasks = (info['tasks'] as List).cast<Map>();
              return tasks.any(
                (item) => item['id'] == task && item['phase'] == 'complete',
              );
            });
            expect(replacement.readAsStringSync(), contents);
            expect(collaboration.inspect(viewer!)['local_root'], local.path);
            expect(opened, isEmpty);

            final destination = Directory('${local.path}/批量接收')..createSync();
            const emptyFile = '空文件.txt';
            File('${remote.path}/$emptyFile').createSync();
            Future<void> download(String conflict, {int skipped = 0}) async {
              final response = await collaboration.request(viewer!, {
                'operation': 'transfer',
                'transfer': {
                  'direction': 'download',
                  'source': ['收件箱'],
                  'destination': ['批量接收'],
                  'items': [filename, emptyFile],
                  'conflict': conflict,
                },
              });
              final downloadTask = (response['ok'] as Map)['task'];
              final phase = skipped == 2 ? 'skipped' : 'complete';
              await _waitFor(() {
                final tasks = collaboration.inspect(viewer!)['tasks'] as List;
                return tasks.cast<Map>().any(
                  (item) =>
                      item['id'] == downloadTask && item['phase'] == phase,
                );
              });
              final tasks = collaboration.inspect(viewer!)['tasks'] as List;
              final info = tasks.cast<Map>().singleWhere(
                (item) => item['id'] == downloadTask,
              );
              expect(info['skipped'], skipped);
              expect(info['verified_files'], 2 - skipped);
            }

            await download('keep_both');
            await _waitFor(() => opened.isNotEmpty);
            expect(mainOpened, isEmpty);
            expect(
              Directory(opened.single).resolveSymbolicLinksSync(),
              destination.resolveSymbolicLinksSync(),
            );
            expect(
              File('${destination.path}/$filename').readAsStringSync(),
              contents,
            );
            expect(File('${destination.path}/$emptyFile').lengthSync(), 0);

            await download('skip', skipped: 2);
            await Future<void>.delayed(const Duration(milliseconds: 200));
            expect(opened, hasLength(1));

            await downloaded.cancel();
            await download('replace');
            await _waitFor(() => mainOpened.isNotEmpty);
            expect(opened, hasLength(1));

            await saveAutoOpen(false);
            await download('replace');
            await Future<void>.delayed(const Duration(milliseconds: 200));
            expect(mainOpened, hasLength(1));

            File('${destination.path}/$emptyFile').deleteSync();
            await download('skip', skipped: 1);
            expect(File('${destination.path}/$emptyFile').lengthSync(), 0);

            bool sameDirectory(String path) =>
                path.replaceAll('\\', '/') ==
                destination.path.replaceAll('\\', '/');
            final persisted = desktop
                .transferHistoryChanges()
                .asyncMap((_) => desktop.listTransferHistory())
                .firstWhere(
                  (entries) => entries.any(
                    (entry) =>
                        entry['file_name'] == '缺失文件.txt' &&
                        sameDirectory(entry['local_path'] as String),
                  ),
                )
                .timeout(const Duration(seconds: 10));
            final missing = await collaboration.request(viewer!, {
              'operation': 'transfer',
              'transfer': {
                'direction': 'download',
                'source': ['收件箱'],
                'destination': ['批量接收'],
                'items': ['缺失文件.txt'],
                'conflict': 'replace',
              },
            });
            final missingTask = (missing['ok'] as Map)['task'];
            await _waitFor(() {
              final tasks = collaboration.inspect(viewer!)['tasks'] as List;
              return tasks.cast<Map>().any(
                (item) =>
                    item['id'] == missingTask && item['phase'] == 'failed',
              );
            });
            final history = await persisted;
            expect(
              await desktop.transferHistoryCount(),
              greaterThanOrEqualTo(history.length),
            );
            expect(
              history,
              containsAll([
                containsPair('file_name', 'bulk-selected.txt'),
                containsPair('status', 'skipped'),
                containsPair('status', 'partial'),
                allOf(
                  containsPair('file_name', filename),
                  containsPair('direction', 'download'),
                  containsPair('status', 'complete'),
                  containsPair('local_path', predicate<String>(sameDirectory)),
                  containsPair('remote_path', '收件箱'),
                ),
                allOf(
                  containsPair('file_name', '缺失文件.txt'),
                  containsPair('status', 'failed'),
                  containsPair('local_path', predicate<String>(sameDirectory)),
                ),
              ]),
            );
            final first = history.first['id'] as int;
            final next = await desktop.listTransferHistory(
              beforeId: first,
              limit: 1,
            );
            expect(next.single['id'], lessThan(first));

            await collaboration.request(viewer!, {
              'operation': 'rename_remote',
              'from': ['收件箱', '新文件夹'],
              'to': ['收件箱', '已重命名'],
            });
            final renamed = Directory('${remote.path}/已重命名');
            expect(renamed.existsSync(), isTrue);
            await collaboration.request(viewer!, {
              'operation': 'delete_remote',
              'path': ['收件箱', '已重命名'],
            });
            expect(renamed.existsSync(), isFalse);
          } finally {
            await downloaded.cancel();
            await mainDownloads.cancel();
            await desktop.local({
              'operation': 'save_workspace_preferences',
              'settings': previous.toJson(),
            });
          }
        });
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        await tester.runAsync(() async {
          if (viewer case final id?) await preview.stop(id);
          if (desktopViewer case final id? when id != viewer) {
            await preview.stop(id);
          }
          if (host case final process?) {
            try {
              await process.stdin.close().timeout(const Duration(seconds: 2));
              await process.exitCode.timeout(const Duration(seconds: 5));
            } on TimeoutException {
              process.kill();
              await process.exitCode;
            }
          }
          await hostEvents;
          // The controller can still hold the directory while the native task exits.
          for (var attempt = 0; ; attempt++) {
            try {
              root.deleteSync(recursive: true);
              break;
            } on PathAccessException {
              if (attempt == 20) rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });
      }
    },
    variant: profiles,
    skip: library.isEmpty || agent == null || data == null,
  );
}

Future<void> _waitFor(bool Function() ready) async {
  final timer = Stopwatch()..start();
  while (!ready() && timer.elapsed < const Duration(seconds: 8)) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  expect(ready(), isTrue);
}

Future<void> _waitForWidget(WidgetTester tester, Finder finder) async {
  final timer = Stopwatch()..start();
  while (finder.evaluate().isEmpty &&
      timer.elapsed < const Duration(seconds: 8)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(finder, findsOneWidget);
}

class _DirectoryListing extends MenuCollaborationFixture {
  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    if (request['operation'] != 'list') return super.request(viewer, request);
    requests.add(request);
    return const {
      'ok': {'entries': <Object?>[]},
    };
  }
}
