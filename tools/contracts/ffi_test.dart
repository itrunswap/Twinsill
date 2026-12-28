// Run the same public desktop API against both adjacent library versions.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';

void main() {
  test(
    'desktop reads and persists settings through the selected core',
    () async {
      const path = String.fromEnvironment('NEXDESK_CORE_LIBRARY');
      expect(path, isNotEmpty);
      final data = Directory(Platform.environment['NEXDESK_DATA_DIR']!);
      const phase = String.fromEnvironment('NEXDESK_TEST_ROLLBACK');
      final database = File('${data.path}/desktop.sqlite3');
      if (phase == 'previous' || phase == 'reopen') {
        expect(database.existsSync(), isTrue);
      } else {
        expect(data.listSync(), isEmpty, reason: 'Use a fresh test profile');
      }
      final preview = NativePreview.tryLoad()!;
      expect(FileSystemEntity.identicalSync(preview.libraryPath, path), isTrue);
      final desktop = NativeDesktop.tryLoad(preview)!;
      expect(desktop.collaboration, isNotNull);
      Future<WorkspacePreferences> read() async =>
          WorkspacePreferences.fromJson(
            await desktop.local({'operation': 'workspace_preferences'}),
          );
      if (phase.isNotEmpty) {
        if (phase == 'write') {
          await desktop.local({
            'operation': 'save_workspace_preferences',
            'settings': {
              ...(await read()).toJson(),
              'sharpness': 125,
              'fps': 120,
              'auto_virtual_display': true,
            },
          });
        }
        final restored = await read();
        // This non-default value distinguishes the old reader from a reset.
        expect(restored.toJson()['sharpness'], 125);
        expect(restored.videoQuality().fps, phase == 'previous' ? 30 : 120);
        expect(
          restored.toJson()['auto_virtual_display'] == true,
          phase != 'previous',
        );
        return;
      }
      if (const bool.fromEnvironment('NEXDESK_TEST_ACCESS_REVIEW')) {
        Future<Object?> pending() =>
            desktop.local({'operation': 'access_review_pending'});
        expect(await pending(), isTrue);
        final before = await desktop.local({
          'operation': 'desktop_preferences',
        });
        await desktop.local({'operation': 'acknowledge_access_review'});
        expect(await pending(), isFalse);
        expect(
          await desktop.local({'operation': 'desktop_preferences'}),
          before,
        );
      }
      final settings = (await read()).toJson();
      final save = settings['save_passwords'] != true;
      await desktop.local({
        'operation': 'save_workspace_preferences',
        'settings': {...settings, 'save_passwords': save},
      });
      expect((await read()).toJson()['save_passwords'], save);
      expect(await desktop.local({'operation': 'recent'}), isEmpty);
      expect(database.existsSync(), isTrue);
    },
  );
}
