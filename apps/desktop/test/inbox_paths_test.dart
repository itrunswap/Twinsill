import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/file_paths.dart';
import 'package:twinsill_desktop/transfer/local_directories.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.nexdesk/m1_texture');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory workspace;
  late String downloads;
  late String inbox;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('twinsill-inbox-');
    downloads = formatLocalFilePath(workspace.path, ['Moved Downloads']);
    inbox = formatLocalFilePath(downloads, ['Twinsill']);
    messenger.setMockMethodCallHandler(channel, (method) async {
      if (method.method == 'defaultDownloadDirectory') return downloads;
      if (method.method == 'fileLocations') {
        // Only "downloads" should exercise the fallback. Do not probe real
        // user folders while running this test.
        return {
          for (final key in fileShortcuts.keys.where(
            (key) => key != 'downloads',
          ))
            key: formatLocalFilePath(workspace.path, [key]),
        };
      }
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await workspace.delete(recursive: true);
  });

  test(
    'displaying the inbox does not create it or replace the downloads shortcut',
    () async {
      expect(await defaultDownloadDirectory(), inbox);
      expect(await Directory(downloads).exists(), isFalse);
      await Directory(downloads).create();
      final locations = await fileLocations();
      expect(
        locations.singleWhere((entry) => entry.label == '下载').path,
        downloads,
      );
      expect(await Directory(inbox).exists(), isFalse);
    },
  );

  test(
    'opening the default creates only its own folder and keeps existing files',
    () async {
      expect(await prepareInboxForOpening(inbox), isTrue);
      final received = File(formatLocalFilePath(inbox, ['received.txt']));
      await received.writeAsString('existing');
      expect(await prepareInboxForOpening(inbox), isTrue);
      expect(await received.readAsString(), 'existing');
    },
  );

  test('a changed or custom path is not implicitly created', () async {
    final old = await defaultDownloadDirectory();
    downloads = formatLocalFilePath(workspace.path, ['New Downloads']);
    expect(await prepareInboxForOpening(old!), isFalse);
    expect(await prepareInboxForOpening(downloads), isFalse);
    expect(await workspace.list().isEmpty, isTrue);
  });

  test('an occupied default is never overwritten or redirected', () async {
    await Directory(downloads).create();
    await File(inbox).writeAsString('keep');
    expect(await prepareInboxForOpening(inbox), isFalse);
    expect(await File(inbox).readAsString(), 'keep');
    expect(await Directory(downloads).list().length, 1);
  });

  testWidgets(
    'the browser clears a failed destination and retries only the configured path',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1080, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final native = _InboxFixture();
      final center = TransferCenter.withTransport(
        native.request,
        native.inspect,
      )..setDownloadRoot('');
      addTearDown(center.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DualPaneFileBrowser(
              native: native,
              transfers: center,
              target: (viewer: 1, label: '文件设备'),
              capabilities: CollaborationCapability.fileRead.bit,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      String localPath() => tester
          .widget<NdPathBar>(find.byKey(const ValueKey('file-path-false')))
          .path;
      expect(localPath(), inbox);
      expect(native.requests.single, {
        'operation': 'local_root',
        'path': inbox,
        'default_inbox': true,
      });
      final custom = formatLocalFilePath(workspace.path, ['Restricted']);
      native.denied = true;
      center.setDownloadRoot(custom);
      await tester.pumpAndSettle();
      expect(localPath(), isEmpty);
      expect(find.textContaining('接收文件夹不可用'), findsOneWidget);
      expect(native.requests.last, {'operation': 'local_root', 'path': custom});
      native.denied = false;
      await tester.tap(find.byTooltip('刷新').first);
      await tester.pumpAndSettle();
      expect(localPath(), custom);
      expect(find.textContaining('接收文件夹不可用'), findsNothing);
      expect(native.requests.map((value) => value['path']), [
        inbox,
        custom,
        custom,
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

class _InboxFixture extends MenuCollaborationFixture {
  bool denied = false;

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    if (request['operation'] == 'local_root') {
      requests.add(request);
      if (denied) throw const CollaborationIssue('denied');
      return const {'ok': null};
    }
    return const {
      'ok': {'entries': []},
    };
  }
}
