import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';

// Runs only against the explicitly provided native test build and isolated store.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const library = String.fromEnvironment('NEXDESK_CORE_LIBRARY');
  final agent = Platform.environment['NEXDESK_FILE_PANEL_TEST_AGENT'];
  final data = Platform.environment['NEXDESK_DATA_DIR'];
  test(
    'Dart to native delivery without a share uses the approved folder',
    () async {
      final parent = Directory(data!).resolveSymbolicLinksSync();
      final root = Directory(parent).createTempSync('file-delivery-');
      expect(root.parent.resolveSymbolicLinksSync(), parent);
      final source = File('${root.path}/键盘测试.html')..writeAsStringSync('文件内容');
      final inbox = Directory('${root.path}/本次收件')..createSync();
      final original = File('${inbox.path}/键盘测试.html')
        ..writeAsStringSync('original');
      final preview = NativePreview.tryLoad()!;
      final desktop = NativeDesktop.tryLoad(preview)!;
      final collaboration = desktop.collaboration!;
      const channel = MethodChannel('dev.nexdesk/m1_texture');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final host = await Process.start(
        agent!,
        [
          'host',
          '--listen',
          '127.0.0.1:0',
          '--volatile',
          '--screen',
          '4294967295',
        ],
        environment: {'NEXDESK_DATA_DIR': '${root.path}/host'},
      );
      unawaited(host.stderr.drain<void>());
      final ready = Completer<Map>();
      final request = Completer<Map>();
      final events = host.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .forEach((line) {
            if (!line.startsWith('{')) return;
            final event = jsonDecode(line) as Map;
            if (event['event'] == 'ready' && !ready.isCompleted) {
              ready.complete(event);
            }
            if (event['event'] == 'request' && !request.isCompleted) {
              request.complete(event);
            }
          });
      int? viewer;
      try {
        const timeout = Duration(seconds: 10);
        final identity = await ready.future.timeout(timeout);
        final grant = CollaborationCapability.fileDrop.bit;
        final id = desktop.connectTarget(
          '127.0.0.1',
          identity['port'] as int,
          null,
          ConnectionPassword(
            code: identity['code'] as String,
            control: false,
            remember: false,
            stored: false,
            capabilities: grant,
          ),
          videoEnabled: false,
          delivery: [('键盘测试.html', source.lengthSync())],
        );
        expect(id, greaterThan(0));
        viewer = id;
        await _until(
          () => request.isCompleted || preview.inspect(id).status == 12,
        );
        if (!request.isCompleted) {
          expect(desktop.inspect(id).identity, identity['identity']);
          expect(desktop.trust(id), isTrue);
        }
        final prompt = await request.future.timeout(timeout);
        expect(prompt['video_enabled'], false);
        expect(prompt['delivery'], [
          ['键盘测试.html', source.lengthSync()],
        ]);
        expect(prompt['capabilities'], grant);
        expect(inbox.listSync(), hasLength(1));
        host.stdin.encoding = utf8;
        host.stdin.writeln(
          jsonEncode({
            'command': 'decide',
            'request': prompt['request'],
            'decision': 'view',
            'capabilities': grant,
            'save_to': inbox.path,
          }),
        );
        await host.stdin.flush();
        await _until(
          () =>
              preview.inspect(id).status == 2 &&
              collaboration.toolbarState(id).grant == grant,
        );
        expect(desktop.connectCompanionFiles(id), 0);
        await collaboration.request(id, {
          'operation': 'upload_path',
          'path': source.path,
        });
        List<File> uploaded() => inbox
            .listSync()
            .whereType<File>()
            .where(
              (file) =>
                  file.path.endsWith('.html') &&
                  file.uri.pathSegments.last != original.uri.pathSegments.last,
            )
            .toList();
        await _until(() => uploaded().isNotEmpty);
        expect(uploaded().single.readAsBytesSync(), source.readAsBytesSync());
        expect(original.readAsStringSync(), 'original');
      } finally {
        if (viewer != null) await preview.stop(viewer);
        await host.stdin.close();
        try {
          await host.exitCode.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          host.kill();
          await host.exitCode;
        }
        await events;
        // The sender may still have a pinned handle while its worker unwinds.
        expect(root.parent.resolveSymbolicLinksSync(), parent);
        for (var attempt = 0; ; attempt++) {
          try {
            root.deleteSync(recursive: true);
            break;
          } on PathAccessException {
            if (attempt == 20) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
      }
    },
    skip: library.isEmpty || agent == null || data == null,
  );
}

Future<void> _until(bool Function() condition) async {
  final timer = Stopwatch()..start();
  while (!condition() && timer.elapsed < const Duration(seconds: 12)) {
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
  expect(condition(), isTrue);
}
