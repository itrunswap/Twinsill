import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/file_paths.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

import '../test_support/session_menu_fixture.dart';

void main() {
  test('file icons map extensions case-insensitively', () {
    const icons = {
      'archive.TAR.GZ': NdFileKind.archive,
      'image.WebP': NdFileKind.image,
      'paper.pdf': NdFileKind.pdf,
      'book.xlsx': NdFileKind.document,
      'config.YAML': NdFileKind.code,
      'main.cpp': NdFileKind.code,
      'build.log': NdFileKind.document,
      'settings.INI': NdFileKind.document,
      'release.tag': NdFileKind.document,
      'readme.md': NdFileKind.document,
      'client.AppImage': NdFileKind.application,
      'no-extension': NdFileKind.file,
    };
    for (final MapEntry(:key, :value) in icons.entries) {
      expect(NdFileKind.forFile(key), value, reason: key);
    }
    expect(fileMountKind('drive-E'), NdFileKind.drive);
    expect(fileMountKind('pictures'), NdFileKind.pictures);
    expect(fileMountKind('videos'), NdFileKind.videos);
    expect(fileMountKind('music'), NdFileKind.music);
  });

  test(
    'remote path syntax uses the advertised mounts and rejects traversal',
    () {
      const windows = {'drive-E': r'E:\', 'pictures': '图片'};
      const unix = {'filesystem': '/', 'home': '主目录'};
      List<String>? parse(String path, Map<String, String> mounts) =>
          parseRemoteFilePath(path, fullSystem: true, mounts: mounts);
      expect(parse(r'E:\desk\builds', windows), ['drive-E', 'desk', 'builds']);
      expect(parse('e:/desk/builds', windows), ['drive-E', 'desk', 'builds']);
      expect(parse(r'图片\2026', windows), ['pictures', '2026']);
      expect(parse('/srv/share', unix), ['filesystem', 'srv', 'share']);
      expect(parse('~/work', unix), ['home', 'work']);
      expect(parse('F:/missing', windows), isNull);
      expect(parse('E:/desk/../secret', windows), isNull);
      expect(parse('/../secret', unix), isNull);
      expect(
        parseRemoteFilePath(
          'reports/2026',
          fullSystem: false,
          mounts: const {},
        ),
        ['reports', '2026'],
      );
      expect(
        parseRemoteFilePath('E:/outside', fullSystem: false, mounts: const {}),
        isNull,
      );
      expect(
        formatRemoteFilePath(
          ['drive-E', 'desk', 'builds'],
          fullSystem: true,
          mounts: windows,
        ),
        r'E:\desk\builds',
      );
      expect(formatLocalFilePath('/Users/dev', ['share']), '/Users/dev/share');
    },
  );

  testWidgets(
    'path editing selects the address and cancels on escape or blur',
    (tester) async {
      final submitted = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(Brightness.light),
          home: Scaffold(
            body: Column(
              children: [
                NdPathBar(
                  path: r'E:\desk',
                  rootLabel: '此电脑',
                  rootKind: NdFileKind.desktop,
                  onSubmitted: submitted.add,
                ),
                NdButton(onPressed: () {}, child: const Text('空白操作')),
              ],
            ),
          ),
        ),
      );
      final field = find.byKey(const ValueKey('nd-path-input'));
      TextEditingController controller() =>
          tester.widget<TextField>(field).controller!;
      await tester.tap(field);
      await tester.pump();
      expect(
        controller().selection,
        const TextSelection(baseOffset: 0, extentOffset: 7),
      );
      await tester.enterText(field, 'abandoned');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(controller().text, r'E:\desk');
      await tester.enterText(field, 'unsent');
      await tester.pump();
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      await tester.tap(find.text('空白操作'));
      await tester.pumpAndSettle();
      expect(controller().text, r'E:\desk');
      await tester.enterText(field, 'E:/desk/builds');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(submitted, ['E:/desk/builds']);
    },
  );

  testWidgets(
    'computer roots and menus share mounts, and typed paths use native listings',
    (tester) async {
      final native = _Locations();
      await _showBrowser(tester, native);
      Finder bar(bool remote) => find.byKey(ValueKey('file-path-$remote'));
      Finder part(bool remote, String key) =>
          find.descendant(of: bar(remote), matching: find.byKey(ValueKey(key)));
      NdPathBar path(bool remote) => tester.widget<NdPathBar>(bar(remote));
      Future<void> submit(bool remote, String text) async {
        await tester.enterText(part(remote, 'nd-path-input'), text);
        await tester.testTextInput.receiveAction(TextInputAction.go);
        await tester.pumpAndSettle();
      }

      await tester.tap(part(false, 'nd-path-root'));
      await tester.pumpAndSettle();
      expect(path(false).path, isEmpty);
      expect(path(false).rootLabel, '此电脑');
      final localLabels = [
        ...path(false).volumes,
        ...path(false).shortcuts,
      ].map((place) => place.label);
      expect(localLabels, [r'C:\', r'E:\', '桌面', '下载', '文档', '图片', '视频', '音乐']);
      for (final name in localLabels) {
        expect(find.text(name), findsWidgets);
      }
      await tester.tap(part(false, 'nd-path-menu'));
      await tester.pumpAndSettle();
      for (final label in [...localLabels, '自定义目录…']) {
        expect(find.widgetWithText(NdButton, label), findsOneWidget);
      }
      await tester.tap(find.widgetWithText(NdButton, '图片'));
      await tester.pumpAndSettle();
      expect(path(false).path, r'C:\Pictures');
      await tester.tap(part(false, 'nd-path-root'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey(r'file-row-false-E:\')));
      await tester.pumpAndSettle();
      expect(path(false).path, r'E:\');
      final folder = Platform.isWindows ? r'E:\local\work' : '/srv/local/work';
      await submit(false, folder);
      expect(path(false).path, folder);
      final denied = Platform.isWindows ? r'E:\denied' : '/srv/denied';
      await submit(false, denied);
      expect(path(false).path, folder);
      expect(native.localRoot, folder);

      expect(path(true).volumes.map((place) => place.label), [r'E:\']);
      expect(path(true).shortcuts.map((place) => place.label), ['图片', '视频']);
      await submit(true, 'E:/desk/builds');
      expect(path(true).path, r'E:\desk\builds');
      expect(
        native.requests,
        contains(
          allOf(
            containsPair('remote', true),
            containsPair('path', ['drive-E', 'desk', 'builds']),
          ),
        ),
      );
      await submit(true, r'E:\missing');
      expect(path(true).path, r'E:\desk\builds');
      expect(find.text('该文件或目录已不存在。'), findsOneWidget);
      await tester.tap(part(true, 'nd-path-root'));
      await tester.pumpAndSettle();
      expect(path(true).path, isEmpty);
      expect(
        find.byKey(const ValueKey('file-row-true-pictures')),
        findsOneWidget,
      );
      await tester.tap(part(true, 'nd-path-menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '视频'));
      await tester.pumpAndSettle();
      expect(path(true).path, '视频');
    },
  );

  testWidgets(
    'an authorized Mac opens Downloads, then goes up to the real parent and volume',
    (tester) async {
      final paths = <List<String>>[];
      final native = _PagedLocations((path, after) {
        paths.add(path);
        if (path.isEmpty) {
          return after == null
              ? _mountPage({'filesystem': '/'}, next: 'filesystem')
              : _mountPage(
                  {'downloads': '下载', 'home': '主目录'},
                  paths: {
                    'downloads': '/Users/dev/Downloads',
                    'home': '/Users/dev',
                  },
                );
        }
        return _systemFiles(['sample.txt']);
      });
      await _showBrowser(tester, native);
      expect(paths, [
        [],
        [],
        ['downloads'],
      ]);
      expect(_remoteBar(tester).path, '/Users/dev/Downloads');
      expect(_remoteBar(tester).volumes.single.label, '/');
      for (final target in ['/Users/dev', '/Users', '/', '']) {
        await tester.tap(find.byTooltip('上一级').last);
        await tester.pumpAndSettle();
        expect(_remoteBar(tester).path, target);
      }
      expect(paths[3], ['filesystem', 'Users', 'dev']);
      expect(find.text('请先打开磁盘或文件夹'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('file-row-false-drawing.png')),
      );
      await tester.pumpAndSettle();
      for (final name in ['file-create-true', 'file-paste-true']) {
        expect(
          tester.widget<NdIconButton>(find.byKey(ValueKey(name))).onPressed,
          isNull,
        );
      }
      expect(
        tester
            .widget<NdButton>(find.byKey(const ValueKey('file-send-false')))
            .onPressed,
        isNull,
      );
      await tester.tap(find.byTooltip('后退').last);
      await tester.pumpAndSettle();
      expect(_remoteBar(tester).path, '/');
    },
  );

  testWidgets(
    'Windows falls back to home, and inaccessible directories do not expose stale files',
    (tester) async {
      var removed = false;
      final native = _PagedLocations((path, _) {
        if (path.isEmpty) {
          return _mountPage(
            {'drive-D': r'D:\', 'downloads': '下载', 'home': '主目录'},
            paths: {'home': r'D:\Users\dev'},
          );
        }
        if (path.first == 'downloads') throw const CollaborationIssue('denied');
        if (path.first == 'home' && removed) {
          throw const CollaborationIssue('missing');
        }
        return _systemFiles(['old.txt']);
      });
      await _showBrowser(tester, native);
      expect(_remoteBar(tester).path, r'D:\Users\dev');
      await tester.tap(find.byKey(const ValueKey('file-row-true-old.txt')));
      await tester.pumpAndSettle();
      removed = true;
      await tester.tap(find.byTooltip('刷新').last);
      await tester.pumpAndSettle();
      expect(find.text('old.txt'), findsNothing);
      expect(find.text('该文件或目录已不存在。'), findsOneWidget);
      expect(
        tester
            .widget<NdIconButton>(
              find.byKey(const ValueKey('file-create-true')),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.byTooltip('上一级').last);
      await tester.pumpAndSettle();
      expect(_remoteBar(tester).path, r'D:\Users');
      expect(find.text('该文件或目录已不存在。'), findsNothing);
    },
  );

  testWidgets(
    'inaccessible shortcuts fall back to Computer, a drive remains available',
    (tester) async {
      final paths = <List<String>>[];
      final native = _PagedLocations((path, _) {
        paths.add(path);
        if (path.isEmpty) {
          return _mountPage({
            'drive-C': r'C:\',
            'downloads': '下载',
            'home': '主目录',
          });
        }
        if (path.first == 'drive-C') return _systemFiles(['available.txt']);
        throw const CollaborationIssue('denied');
      });
      await _showBrowser(tester, native);
      expect(paths, [
        [],
        ['downloads'],
        ['home'],
      ]);
      expect(_remoteBar(tester).path, isEmpty);
      await tester.tap(find.byKey(const ValueKey('file-row-true-drive-C')));
      await tester.pumpAndSettle();
      expect(_remoteBar(tester).path, r'C:\');
      expect(find.text('available.txt'), findsOneWidget);
    },
  );

  test(
    'missing and invalid shortcut hints cannot invent an unlisted drive',
    () {
      const mounts = {'drive-D': r'D:\', 'downloads': '下载'};
      for (final hint in [
        r'C:\Users\dev',
        r'D:\bad\..\secret',
        r'\\host\share',
        '',
      ]) {
        expect(
          parentRemoteFilePath(
            ['downloads'],
            fullSystem: true,
            mounts: mounts,
            mountPaths: {'downloads': hint},
          ),
          isEmpty,
        );
      }
      expect(
        parentRemoteFilePath(
          ['downloads'],
          fullSystem: false,
          mounts: mounts,
          mountPaths: {'downloads': r'D:\Users\dev'},
        ),
        isEmpty,
      );
    },
  );

  testWidgets(
    'reconnect validates a remembered directory only after a fresh grant and mount listing',
    (tester) async {
      const peer = (identity: 'verified-fingerprint', origin: 'directory');
      final paths = <List<String>>[];
      var shared = false;
      var missing = false;
      final native = _PagedLocations((path, _) {
        paths.add(path);
        if (shared) return _filePage(['limited.txt']);
        if (path.isEmpty) {
          return _mountPage({'filesystem': '/', 'downloads': '下载'});
        }
        if (path.first == 'filesystem' && missing) {
          throw const CollaborationIssue('missing');
        }
        return _systemFiles([
          path.first == 'filesystem' ? 'restored.txt' : 'download.txt',
        ]);
      });
      final center =
          TransferCenter.withTransport(native.request, native.inspect)
            ..setSessions(tester, [(viewer: 1, label: '文件设备')])
            ..setDownloadRoot(r'C:\Downloads');
      Future<void> show(int grant) => _showBrowser(
        tester,
        native,
        capabilities: grant,
        transfers: center,
        peer: peer,
      );
      final read = CollaborationCapability.fileRead.bit;
      try {
        center.rememberRemoteDirectory(1, peer, ['filesystem', 'project']);
        await show(CollaborationCapability.fileDrop.bit);
        expect(paths, isEmpty);
        await show(read);
        expect(paths, [
          [],
          ['filesystem', 'project'],
        ]);
        expect(find.text('restored.txt'), findsOneWidget);
        expect(_remoteBar(tester).path, '/project');
        await tester.tap(find.text('restored.txt'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('管理 restored.txt'), findsNothing);
        expect(
          tester
              .widget<NdButton>(find.byKey(const ValueKey('file-send-true')))
              .onPressed,
          isNotNull,
        );
        expect(
          tester
              .widget<NdIconButton>(
                find.byKey(const ValueKey('file-paste-true')),
              )
              .onPressed,
          isNull,
        );
        await show(0);
        expect(find.text('restored.txt'), findsNothing);
        paths.clear();
        missing = true;
        await show(read);
        expect(paths, [
          [],
          ['filesystem', 'project'],
          ['downloads'],
        ]);
        expect(find.text('download.txt'), findsOneWidget);
        await show(0);
        paths.clear();
        shared = true;
        await show(read);
        expect(paths, [[]]);
        expect(find.text('limited.txt'), findsOneWidget);
        expect(_remoteBar(tester).rootLabel, '共享目录');
        expect(_remoteBar(tester).volumes, isEmpty);
        expect(await center.lastRemoteDirectory(1, peer), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        center.dispose();
      }
    },
  );

  testWidgets('a revoked grant invalidates any delayed initial listing', (
    tester,
  ) async {
    final delayed = Completer<Map<String, Object?>>();
    final native = _PagedLocations((path, _) {
      if (path.isEmpty) return _mountPage({'downloads': '下载'});
      return delayed.future;
    });
    final center = TransferCenter.withTransport(native.request, native.inspect)
      ..setDownloadRoot(r'C:\Downloads');
    addTearDown(center.dispose);
    await _showBrowser(tester, native, transfers: center, settle: false);
    expect(native.remoteCursors, [null, null]);
    await _showBrowser(tester, native, transfers: center, capabilities: 0);
    delayed.complete(_systemFiles(['private.txt']));
    await tester.pumpAndSettle();
    expect(find.text('尚未获得文件访问权限'), findsOneWidget);
    expect(find.text('private.txt'), findsNothing);
  });

  testWidgets(
    'directory prefetches three pages and scrolls for more without a button',
    (tester) async {
      final lastPage = Completer<Map<String, Object?>>();
      final native = _PagedLocations(
        (_, after) => switch (after) {
          null => _filePage(_names('file', 1, 20), next: 'first'),
          'first' => _filePage(_names('file', 21, 20), next: 'second'),
          'second' => _filePage(_names('file', 41, 20), next: 'third'),
          'third' => lastPage.future,
          _ => throw StateError('Unexpected cursor: $after'),
        },
      );
      await _showBrowser(tester, native);
      expect(native.remoteCursors, [null, 'first', 'second']);
      expect(find.text('加载更多'), findsNothing);
      expect(find.text('正在加载更多…'), findsNothing);

      final list = find.byKey(const ValueKey('file-entries-true'));
      final scroll = tester.widget<ListView>(list).controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent - 100);
      await tester.pump();
      expect(native.remoteCursors, [null, 'first', 'second', 'third']);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      expect(native.remoteCursors, [null, 'first', 'second', 'third']);
      expect(find.text('正在加载更多…'), findsOneWidget);

      lastPage.complete(_filePage(_names('file', 61, 20)));
      await tester.pumpAndSettle();
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('file-080.txt'), findsOneWidget);
      expect(find.text('正在加载更多…'), findsNothing);
      expect(find.text('加载更多'), findsNothing);
      expect(native.remoteCursors, [null, 'first', 'second', 'third']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'wheel at the end of an empty filtered list loads the next page',
    (tester) async {
      final native = _PagedLocations(
        (_, after) => switch (after) {
          null => _filePage(['.hidden-one'], next: 'first'),
          'first' => _filePage(['.hidden-two'], next: 'second'),
          'second' => _filePage(['.hidden-three'], next: 'third'),
          'third' => _filePage(['visible.txt']),
          _ => throw StateError('Unexpected cursor: $after'),
        },
      );
      await _showBrowser(tester, native);
      final list = find.byKey(const ValueKey('file-entries-true'));
      expect(tester.widget<ListView>(list).controller!.position.extentAfter, 0);
      expect(native.remoteCursors, [null, 'first', 'second']);

      await tester.sendEventToBinding(
        PointerScrollEvent(
          kind: PointerDeviceKind.mouse,
          position: tester.getCenter(list),
          scrollDelta: const Offset(0, 64),
        ),
      );
      await tester.pumpAndSettle();
      expect(native.remoteCursors, [null, 'first', 'second', 'third']);
      expect(find.text('visible.txt'), findsOneWidget);
    },
  );

  testWidgets(
    'switching directories keeps the old listing and leaves the header in place',
    (tester) async {
      final oldPrefetch = Completer<Map<String, Object?>>();
      final slowPage = Completer<Map<String, Object?>>();
      final native = _PagedLocations((path, after) {
        return switch ((path.join('/'), after)) {
          ('', null) => _filePage(['root.txt']),
          ('当前目录', null) => _filePage(_names('current', 1, 40), next: 'old'),
          ('当前目录', 'old') => oldPrefetch.future,
          ('慢目录', null) => slowPage.future,
          ('最新目录', null) => _filePage(_names('latest', 1, 40)),
          _ => throw StateError('Unexpected page: $path / $after'),
        };
      });
      await _showBrowser(tester, native);
      final bar = find.byKey(const ValueKey('file-path-true'));
      final input = find.descendant(
        of: bar,
        matching: find.byKey(const ValueKey('nd-path-input')),
      );
      final progress = find.byKey(
        const ValueKey('file-directory-progress-true'),
      );
      final header = find.byKey(const ValueKey('file-sort-true-name'));
      final create = find.byKey(const ValueKey('file-create-true'));
      final send = find.byKey(const ValueKey('file-send-false'));
      String path() => tester.widget<NdPathBar>(bar).path;
      double headerTop() => tester.getTopLeft(header).dy;
      Future<void> submit(String text) async {
        await tester.enterText(input, text);
        await tester.testTextInput.receiveAction(TextInputAction.go);
        await tester.pump();
      }

      await submit('当前目录');
      expect(path(), '当前目录');
      expect(native.remoteCursors, [null, null, 'old']);
      expect(progress, findsNothing);
      final list = find.byKey(const ValueKey('file-entries-true'));
      final scroll = tester.widget<ListView>(list).controller!;
      scroll.jumpTo(96);
      await tester.pump();
      final top = headerTop();
      expect(find.text('current-008.txt'), findsOneWidget);
      expect(tester.widget<NdIconButton>(create).onPressed, isNotNull);
      _expectSendButton(tester, send, enabled: false, opacity: .42);
      await tester.tap(
        find.byKey(const ValueKey('file-row-false-drawing.png')),
      );
      await tester.pump();
      _expectSendButton(tester, send, enabled: true, opacity: 1);

      await submit('慢目录');
      expect(path(), '当前目录');
      expect(scroll.offset, 96);
      expect(find.text('current-008.txt'), findsOneWidget);
      expect(tester.widget<TextField>(input).enabled, isTrue);
      // The target is changing, so opening a write dialog would be ambiguous.
      expect(tester.widget<NdIconButton>(create).onPressed, isNull);
      _expectSendButton(tester, send, enabled: false, opacity: 1);
      await tester.tap(send);
      await tester.pump();
      expect(
        native.requests.where((request) => request['operation'] == 'transfer'),
        isEmpty,
      );
      await tester.pump(const Duration(milliseconds: 149));
      expect(progress, findsNothing);
      expect(headerTop(), top);
      await tester.pump(const Duration(milliseconds: 1));
      expect(tester.getSize(progress).height, 2);
      expect(headerTop(), top);
      _expectSendButton(tester, send, enabled: false, opacity: 1);

      oldPrefetch.complete(_filePage(['stale-prefetch.txt'], next: 'stale'));
      await tester.pump();
      expect(native.remoteCursors, [null, null, 'old', null]);
      await submit('最新目录');
      await tester.pumpAndSettle();
      expect(path(), '最新目录');
      expect(tester.widget<NdIconButton>(create).onPressed, isNotNull);
      expect(find.text('latest-001.txt'), findsOneWidget);
      expect(find.text('current-008.txt'), findsNothing);
      expect(scroll.offset, 0);
      expect(headerTop(), top);
      expect(progress, findsNothing);
      _expectSendButton(tester, send, enabled: true, opacity: 1);

      slowPage.complete(_filePage(['stale-directory.txt']));
      await tester.pumpAndSettle();
      expect(path(), '最新目录');
      expect(find.text('stale-directory.txt'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('local path remains editable while its native root changes', (
    tester,
  ) async {
    final delayed = Platform.isWindows ? r'E:\slow' : '/srv/slow';
    final next = Platform.isWindows ? r'E:\next' : '/srv/next';
    final native = _DelayedRoot(delayed);
    await _showBrowser(tester, native, brightness: Brightness.dark);
    final previous = native.localRoot;
    final bar = find.byKey(const ValueKey('file-path-false'));
    final input = find.descendant(
      of: bar,
      matching: find.byKey(const ValueKey('nd-path-input')),
    );
    final send = find.byKey(const ValueKey('file-send-true'));
    Future<void> submit(String text) async {
      await tester.enterText(input, text);
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
    }

    await tester.tap(find.byKey(const ValueKey('file-row-true-remote.txt')));
    await tester.pump();
    _expectSendButton(tester, send, enabled: true, opacity: 1);

    final start = native.requests.length;
    await submit(delayed);
    expect(tester.widget<NdPathBar>(bar).path, previous);
    expect(tester.widget<TextField>(input).enabled, isTrue);
    expect(find.text('drawing.png'), findsOneWidget);
    _expectSendButton(tester, send, enabled: false, opacity: 1);
    await tester.tap(send);
    await tester.pump();
    await submit(next);
    expect(native.requests.skip(start).map((request) => request['path']), [
      delayed,
    ]);
    expect(tester.widget<NdPathBar>(bar).path, previous);

    native.ready.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<NdPathBar>(bar).path, next);
    expect(native.localRoot, next);
    _expectSendButton(tester, send, enabled: true, opacity: 1);
    expect(native.requests.skip(start).map((request) => request['operation']), [
      'local_root',
      'local_root',
      'local_root',
      'list',
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'toolbars mirror around the seam and reveal search and row actions on demand',
    (tester) async {
      await _showBrowser(tester, _Locations(), brightness: Brightness.dark);
      Finder keyed(String id) => find.byKey(ValueKey(id));
      double x(String id) => tester.getCenter(keyed(id)).dx;
      final positions = [
        'file-create-false',
        'file-search-toggle-false',
        'file-send-false',
        'file-send-true',
        'file-search-toggle-true',
        'file-create-true',
      ].map(x).toList();
      expect(positions, orderedEquals([...positions]..sort()));
      expect(keyed('file-search-false'), findsNothing);
      expect(keyed('file-search-true'), findsNothing);
      await tester.tap(keyed('file-search-toggle-false'));
      await tester.pumpAndSettle();
      final search = keyed('file-search-false');
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
      await tester.enterText(search, 'report');
      await tester.pumpAndSettle();
      expect(find.text('drawing.png'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(find.text('drawing.png'), findsOneWidget);
      await tester.tap(keyed('file-search-toggle-false'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭搜索'));
      await tester.pumpAndSettle();
      expect(search, findsNothing);

      final row = keyed('file-row-false-drawing.png');
      final actions = find.byTooltip('管理 drawing.png');
      expect(actions, findsNothing);
      final icon = find.descendant(of: row, matching: find.byType(NdFileIcon));
      expect(tester.widget<NdFileIcon>(icon).kind, NdFileKind.image);
      expect(
        find.descendant(of: icon, matching: find.byType(CustomPaint)),
        findsOneWidget,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(row));
      await tester.pumpAndSettle();
      expect(actions, findsOneWidget);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(actions, findsNothing);
      await mouse.removePointer();
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(actions, findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

void _expectSendButton(
  WidgetTester tester,
  Finder button, {
  required bool enabled,
  required double opacity,
}) {
  expect(
    tester.widget<NdButton>(button).onPressed,
    enabled ? isNotNull : isNull,
  );
  final appearance = find.descendant(
    of: button,
    matching: find.byType(Opacity),
  );
  expect(tester.widget<Opacity>(appearance).opacity, opacity);
}

Iterable<String> _names(String prefix, int start, int count) =>
    Iterable.generate(
      count,
      (index) => '$prefix-${(start + index).toString().padLeft(3, '0')}.txt',
    );

Map<String, Object?> _filePage(Iterable<String> names, {String? next}) => {
  'entries': [
    for (final name in names) {'name': name, 'kind': 'file', 'size': 1},
  ],
  'management': true,
  'next': ?next,
};

NdPathBar _remoteBar(WidgetTester tester) =>
    tester.widget<NdPathBar>(find.byKey(const ValueKey('file-path-true')));

Map<String, Object?> _mountPage(
  Map<String, String> labels, {
  Map<String, String> paths = const {},
  String? next,
}) => {
  'scope': 'full_system',
  'next': ?next,
  'mount_paths': paths,
  'entries': [
    for (final entry in labels.entries)
      {'name': entry.key, 'kind': 'directory', 'size': 0, 'label': entry.value},
  ],
};

Map<String, Object?> _systemFiles(List<String> names) => {
  ..._filePage(names),
  'scope': 'full_system',
};

class _PagedLocations extends _Locations {
  _PagedLocations(this.remotePage);

  final FutureOr<Map<String, Object?>> Function(List<String>, String?)
  remotePage;
  final remoteCursors = <String?>[];

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    if (request['operation'] == 'list' && request['remote'] == true) {
      final after = request['after'] as String?;
      remoteCursors.add(after);
      final path = (request['path'] as List).cast<String>();
      return {'ok': await remotePage(path, after)};
    }
    return super.request(viewer, request);
  }
}

class _DelayedRoot extends _PagedLocations {
  _DelayedRoot(this.path) : super((_, _) => _filePage(['remote.txt']));

  final String path;
  final ready = Completer<void>();

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    if (request['operation'] == 'local_root' && request['path'] == path) {
      requests.add(request);
      await ready.future;
      localRoot = path;
      return const {'ok': null};
    }
    return super.request(viewer, request);
  }
}

Future<void> _showBrowser(
  WidgetTester tester,
  _Locations native, {
  Brightness brightness = Brightness.light,
  int? capabilities,
  TransferCenter? transfers,
  RemoteFilePeer? peer,
  bool settle = true,
}) async {
  const texture = MethodChannel('dev.nexdesk/m1_texture');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(texture, (call) async {
    if (call.method != 'fileLocations') return null;
    return {
      'volumes': [r'C:\', r'E:\'],
      'desktop': r'C:\Desktop',
      'downloads': r'C:\Downloads',
      'documents': r'C:\Documents',
      'pictures': r'C:\Pictures',
      'videos': r'C:\Videos',
      'music': r'C:\Music',
    };
  });
  addTearDown(() => messenger.setMockMethodCallHandler(texture, null));
  await tester.binding.setSurfaceSize(const Size(1080, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final center =
      transfers ??
      (TransferCenter.withTransport(native.request, native.inspect)
        ..setDownloadRoot(r'C:\Downloads'));
  if (transfers == null) addTearDown(center.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexDeskTheme(brightness),
      builder: (_, child) => NdToastOverlay(child: child!),
      home: Scaffold(
        body: DualPaneFileBrowser(
          native: native,
          transfers: center,
          target: (viewer: 1, label: '文件设备'),
          capabilities:
              capabilities ??
              (CollaborationCapability.fileRead.bit |
                  CollaborationCapability.fileWrite.bit),
          remotePeer: peer,
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

class _Locations extends MenuCollaborationFixture {
  String? localRoot;

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    requests.add(request);
    if (request['operation'] == 'local_root') {
      localRoot = request['path'] as String;
      return const {'ok': null};
    }
    final remote = request['remote'] == true;
    final path = (request['path'] as List).cast<String>();
    if (remote && path.contains('missing')) {
      throw const CollaborationIssue('missing');
    }
    if (!remote && localRoot!.endsWith('denied')) {
      throw const CollaborationIssue('denied');
    }
    return {
      'ok': {
        if (remote) 'scope': 'full_system',
        'management': true,
        if (remote && path.isEmpty && request['after'] == null) ...{
          'entries': [
            {
              'name': 'drive-E',
              'kind': 'directory',
              'size': 0,
              'label': r'E:\',
            },
          ],
          'next': 'drive-E',
        } else
          'entries': remote
              ? path.isEmpty
                    ? [
                        {
                          'name': 'pictures',
                          'kind': 'directory',
                          'size': 0,
                          'label': '图片',
                        },
                        {
                          'name': 'videos',
                          'kind': 'directory',
                          'size': 0,
                          'label': '视频',
                        },
                      ]
                    : []
              : [
                  {'name': 'drawing.png', 'kind': 'file', 'size': 17},
                  {'name': 'report.pdf', 'kind': 'file', 'size': 36},
                ],
      },
    };
  }
}
