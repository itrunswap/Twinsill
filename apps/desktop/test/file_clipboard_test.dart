import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/local_clipboard_media.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

import '../test_support/session_menu_fixture.dart';

final _read = CollaborationCapability.fileRead.bit;
final _write = CollaborationCapability.fileWrite.bit;
final _outside = Platform.isWindows ? r'D:\桌面\外部.pdf' : '/desktop/外部.pdf';

void main() {
  _browserTest(
    'paged paste checks the whole selection, then scopes replacement',
    (test) async {
      await test.tap('file-row-false-a.txt');
      await test.tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await test.tap('file-row-false-z.txt');
      await test.tap('file-row-false-x.txt');
      await test.tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await test.tap('file-copy-false');
      await test.tap('file-paste-true');
      expect(find.text('有 2 个同名项目'), findsOneWidget);
      expect(test.native.pages, 3);
      expect(test.native.requests.last['operation'], 'target_conflicts');
      await test.press('保留两份');
      await test.press('替换同名文件，合并同名目录');
      expect(find.textContaining('原内容无法恢复'), findsOneWidget);
      expect(test.native.submitted, isEmpty);
      await test.press('确认替换并传输');
      final command = test.native.submitted.single['transfer'] as Map;
      expect(command['conflict'], 'replace');
      expect(command['items'], ['a.txt', 'z.txt', 'x.txt']);
      expect(command['replace_indices'], [0, 1]);
    },
    paged: true,
  );

  _browserTest('an oversized batch is rejected before submission', (
    test,
  ) async {
    final all = find.byWidgetPredicate(
      (w) => w is NdCheckbox && w.label == '全选本机项目',
    );
    await test.tester.tap(all);
    await test.tester.pumpAndSettle();
    await test.tap('file-copy-false');
    await test.tap('file-paste-true');
    expect(find.text('一次最多传输 128 项，请分批选择。'), findsOneWidget);
    expect(test.native.submitted, isEmpty);
  }, many: true);
  for (final remote in [false, true]) {
    _browserTest(
      'copies a snapshot of multiple ${remote ? "remote" : "local"} files to the opposite pane',
      (test) async {
        final modifier = remote
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft;
        final names = remote ? ['远端.txt', '图像.png'] : ['本机.txt', '文档.pdf'];
        if (remote) LocalClipboardMedia.debugSequence = () async => null;
        await test.tap('file-row-$remote-${names.first}');
        await test.tester.sendKeyDownEvent(modifier);
        await test.tap('file-row-$remote-${names.last}');
        await test.tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await test.tester.sendKeyUpEvent(modifier);
        await test.tap('file-row-$remote-同名.txt');
        await test.tap('file-table-${!remote}');
        await test.shortcut(LogicalKeyboardKey.keyV, modifier: modifier);
        expect(test.native.submitted.single, {
          'operation': 'transfer',
          'transfer': {
            'source': <String>[],
            'destination': <String>[],
            'direction': remote ? 'download' : 'upload',
            'items': names,
            'conflict': 'keep_both',
          },
        });
        expect(test.center.tasks.single.downloading, remote);
        expect(test.readCount, 0);
      },
    );
  }

  _browserTest('toolbar paste shares conflicts, cancellation and queue', (
    test,
  ) async {
    await test.tap('file-row-true-同名.txt');
    await test.tap('file-copy-true');
    await test.tap('file-paste-true');
    expect(test.readCount, 0);
    await test.tap('file-paste-false');
    expect(find.text('有 1 个同名项目'), findsOneWidget);
    await test.press('取消');
    expect(test.native.submitted, isEmpty);
    await test.tap('file-paste-false');
    await test.press('保留两份');
    await test.press('跳过');
    await test.press('开始传输');
    expect(
      test.native.submitted.single['transfer'],
      containsPair('conflict', 'skip'),
    );
    expect(test.center.tasks.single.name, '同名.txt');
  });

  _browserTest(
    'a new system copy supersedes selection and requires confirmation',
    (test) async {
      await test.tap('file-row-false-本机.txt');
      await test.tap('file-copy-false');
      test.sequence++;
      await test.openRemoteFolder();
      await test.tap('file-table-true');
      await test.shortcut(LogicalKeyboardKey.keyV);
      expect(find.text('从剪贴板上传 1 个项目'), findsOneWidget);
      expect(find.text('外部.pdf'), findsOneWidget);
      expect(find.text('目标目录  文件设备 · 收件箱'), findsOneWidget);
      expect(find.text('遇到同名项目'), findsNothing);
      expect(test.native.submitted, isEmpty);
      await test.press('取消');
      expect(test.center.tasks, isEmpty);
      await test.tap('file-paste-true');
      await test.press('开始传输');
      expect(test.native.submitted.single, {
        'operation': 'upload_path',
        'path': _outside,
        'destination': ['收件箱'],
      });
      expect(test.center.tasks.single.uploadPath, _outside);
    },
  );

  _browserTest('replacing a system copy while confirming cancels the upload', (
    test,
  ) async {
    await test.tap('file-paste-true');
    test.sequence++;
    await test.press('开始传输');
    expect(test.native.submitted, isEmpty);
    expect(test.center.tasks, isEmpty);
    expect(find.text('剪贴板已变化，请重新粘贴。'), findsOneWidget);
  });

  _browserTest('a source refresh or a tab switch invalidates copied files', (
    test,
  ) async {
    await test.tap('file-row-true-远端.txt');
    await test.tap('file-copy-true');
    await test.tester.tap(find.byTooltip('刷新').last);
    await test.tester.pumpAndSettle();
    await test.tap('file-paste-false');
    expect(find.text('源目录已更新，请重新复制。'), findsOneWidget);
    await test.tap('file-row-true-远端.txt');
    await test.tap('file-copy-true');
    await test.show(visible: false);
    await test.show();
    expect(test.button('file-copy-true').onPressed, isNull);
    await test.tap('file-paste-false');
    expect(test.readCount, 0);
    expect(test.native.submitted, isEmpty);
  });

  _browserTest(
    'pastes into the directory open at paste time in a narrow window',
    (test) async {
      await test.tester.binding.setSurfaceSize(const Size(720, 540));
      await test.tester.pumpAndSettle();
      await test.tap('file-row-false-本机.txt');
      await test.tap('file-copy-false');
      await test.openRemoteFolder();
      await test.tap('file-paste-true');
      expect(
        test.native.submitted.single['transfer'],
        containsPair('destination', ['收件箱']),
      );
      expect(test.readCount, 0);
      await test.tap('file-search-toggle-true');
      expect(test.tester.takeException(), isNull);
    },
  );

  _browserTest('a device switch cancels outstanding clipboard reads', (
    test,
  ) async {
    final pending = Completer<List<String>>();
    LocalClipboardMedia.debugReadFiles = () => pending.future;
    await test.tap('file-row-false-本机.txt');
    await test.tap('file-paste-true');
    await test.show(viewer: 2);
    pending.complete([_outside]);
    await test.tester.pumpAndSettle();
    expect(test.button('file-copy-false').onPressed, isNull);
    expect(find.text('开始传输'), findsNothing);
    expect(test.native.submitted, isEmpty);
  });

  _browserTest('ignores cut and leaves text field shortcuts alone', (
    test,
  ) async {
    await test.tap('file-row-false-本机.txt');
    await test.shortcut(LogicalKeyboardKey.keyX);
    await test.tap('file-paste-false');
    await test.tester.tap(find.byKey(const ValueKey('nd-path-input')).last);
    await test.tester.pumpAndSettle();
    await test.shortcut(LogicalKeyboardKey.keyV);
    await test.tap('file-search-toggle-true');
    await test.shortcut(LogicalKeyboardKey.keyC);
    await test.shortcut(LogicalKeyboardKey.keyV);
    expect(test.readCount, 0);
    expect(test.native.submitted, isEmpty);
    expect(
      test.native.requests.map((request) => request['operation']),
      everyElement(isIn(['list', 'local_root'])),
    );
  });

  _browserTest(
    'checks permissions before clipboard access and again on submit',
    (test) async {
      await test.show(capabilities: _read);
      await test.tap('file-table-true');
      await test.shortcut(LogicalKeyboardKey.keyV);
      expect(test.readCount, 0);
      expect(test.button('file-paste-true').onPressed, isNull);
      await test.show(capabilities: _write);
      await test.tap('file-row-true-远端.txt');
      expect(test.button('file-copy-true').onPressed, isNull);
      expect(test.button('file-paste-false').onPressed, isNull);
      await test.tap('file-paste-true');
      expect(test.readCount, 1);
      await test.show(capabilities: _read);
      await test.press('开始传输');
      expect(test.native.submitted, isEmpty);
    },
  );

  _browserTest('ignores delayed file reads after navigation or disposal', (
    test,
  ) async {
    var pending = Completer<List<String>>();
    LocalClipboardMedia.debugReadFiles = () => pending.future;
    await test.tap('file-paste-true');
    await test.openRemoteFolder();
    pending.complete([_outside]);
    await test.tester.pumpAndSettle();
    expect(find.text('开始传输'), findsNothing);
    pending = Completer<List<String>>();
    await test.tap('file-paste-true');
    await test.tester.pumpWidget(const SizedBox.shrink());
    pending.complete([_outside]);
    await test.tester.pumpAndSettle();
    expect(test.tester.takeException(), isNull);
    expect(test.native.submitted, isEmpty);
  });

  _browserTest('empty and failed reads never become file transfers', (
    test,
  ) async {
    LocalClipboardMedia.debugReadFiles = () async => [];
    await test.tap('file-paste-true');
    expect(find.text('剪贴板中没有可粘贴的文件或文件夹。'), findsOneWidget);
    LocalClipboardMedia.debugReadFiles = () async =>
        throw const CollaborationIssue('changed');
    await test.tap('file-paste-true');
    expect(
      find.text(const CollaborationIssue('changed').message),
      findsOneWidget,
    );
    LocalClipboardMedia.debugReadFiles = () async =>
        throw const FormatException();
    await test.tap('file-paste-true');
    expect(find.text('无法读取剪贴板中的文件，请重新复制后再试。'), findsOneWidget);
    expect(test.native.submitted, isEmpty);
  });
}

void _browserTest(
  String name,
  Future<void> Function(_BrowserTest) check, {
  bool paged = false,
  bool many = false,
}) {
  testWidgets(name, (tester) async {
    final test = _BrowserTest(tester);
    test.native
      ..paged = paged
      ..many = many;
    const channel = MethodChannel('dev.nexdesk/m1_texture');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    await tester.binding.setSurfaceSize(const Size(1080, 690));
    LocalClipboardMedia.debugSequence = () async => test.sequence;
    LocalClipboardMedia.debugReadFiles = () async {
      test.readCount++;
      return [_outside];
    };
    try {
      await test.show();
      await check(test);
    } finally {
      LocalClipboardMedia.debugReadFiles = null;
      LocalClipboardMedia.debugSequence = null;
      await tester.pumpWidget(const SizedBox.shrink());
      test.center.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await tester.binding.setSurfaceSize(null);
    }
  });
}

class _BrowserTest {
  _BrowserTest(this.tester);
  final WidgetTester tester;
  final native = _FileNative();
  static const target = (viewer: 1, label: '文件设备');
  late final center =
      TransferCenter.withTransport(native.request, native.inspect)
        ..setSessions(this, [target])
        ..setDownloadRoot(r'C:\Downloads');
  int sequence = 1;
  int readCount = 0;

  Future<void> show({
    int? capabilities,
    bool visible = true,
    int viewer = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        builder: (_, child) => NdToastOverlay(child: child!),
        home: Scaffold(
          body: DualPaneFileBrowser(
            native: native,
            transfers: center,
            target: (viewer: viewer, label: target.label),
            visible: visible,
            capabilities: capabilities ?? (_read | _write | 0x100),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  NdIconButton button(String key) =>
      tester.widget<NdIconButton>(find.byKey(ValueKey(key)));

  Future<void> tap(String key) async {
    await tester.tap(find.byKey(ValueKey(key)));
    await tester.pumpAndSettle();
  }

  Future<void> press(String text) async {
    await tester.tap(find.text(text).last);
    await tester.pumpAndSettle();
  }

  Future<void> shortcut(
    LogicalKeyboardKey key, {
    LogicalKeyboardKey modifier = LogicalKeyboardKey.controlLeft,
  }) async {
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(modifier);
    await tester.pumpAndSettle();
  }

  Future<void> openRemoteFolder() async {
    final path = find.byKey(const ValueKey('nd-path-input')).last;
    await tester.enterText(path, '收件箱');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
  }
}

class _FileNative extends MenuCollaborationFixture {
  final submitted = <Map<String, Object?>>[];
  bool paged = false, many = false;
  int pages = 0;

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    requests.add(request);
    if (request['operation'] == 'target_conflicts') {
      expect(request['remote'], isTrue);
      final items = request['items'] as List;
      return {
        'ok': [items.indexOf('a.txt'), items.indexOf('z.txt')],
      };
    }
    if (request['operation'] == 'list') {
      final remote = request['remote'] == true;
      if (remote) pages++;
      final names = paged
          ? (remote
                ? [
                    if (pages == 1) 'a.txt',
                    for (int i = 0; i < 50; i++) 'f$pages-$i',
                    if (pages == 4) 'z.txt',
                  ]
                : ['a.txt', 'x.txt', 'z.txt'])
          : many && !remote
          ? List.generate(129, (i) => 'b$i')
          : remote
          ? (request['path'] as List).isEmpty
                ? ['远端.txt', '图像.png', '同名.txt']
                : <String>[]
          : ['本机.txt', '文档.pdf', '同名.txt'];
      return {
        'ok': {
          if (paged && remote && pages < 4) 'next': names.last,
          'entries': [
            for (final name in names)
              {'name': name, 'size': 10, 'kind': 'file'},
          ],
        },
      };
    }
    if (request['operation'] == 'local_root') return const {'ok': null};
    submitted.add(request);
    return {
      'ok': {'task': submitted.length},
    };
  }
}
