import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/lan/clipboard_transfer.dart';
import 'package:twinsill_desktop/lan/local_clipboard_media.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_tools.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/session/cascading_menu.dart';
import 'package:twinsill_desktop/session/session_clipboard.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/session/session_file_overlay.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

const _chunk = 45 * 1024;
const _tick = Duration(milliseconds: 500);

class _Board implements ClipboardMediaPort {
  int stamp = 1, reads = 0, writes = 0, fileReads = 0;
  Uint8List image = Uint8List.fromList([1, 2, 3]);
  ClipboardFormat kind = ClipboardFormat.png;
  Completer<void>? decoding;
  bool canceled = false;

  @override
  int sequence() => stamp;

  @override
  Future<ClipboardFormat> format(int stamp) async => kind;

  @override
  Future<Uint8List> readPng(int stamp) async {
    reads++;
    return image;
  }

  @override
  Future<List<String>> files(int stamp) async {
    fileReads++;
    return ['/local/private-name', '/local/photo.png'];
  }

  @override
  Future<void> writePng(
    int stamp,
    Uint8List bytes,
    void Function(VoidCallback) registerCancel,
  ) async {
    registerCancel(() => canceled = true);
    await decoding?.future;
    if (canceled || stamp != this.stamp) {
      throw const CollaborationIssue('changed');
    }
    writes++;
    image = bytes;
    kind = ClipboardFormat.png;
    this.stamp++;
  }
}

class _Peer extends Fake implements NativeCollaboration {
  final operations = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    expectSync(viewer, 7);
    operations.add(request);
    return {
      'ok': {'task': 1},
    };
  }

  int version = 11, commits = 0;
  var kind = ClipboardFormat.other;
  final calls = <String>[];
  Uint8List image = Uint8List(0);
  final pending = BytesBuilder();
  Completer<void>? block;
  Completer<void>? commitBlock;
  bool loseCommitAck = false;
  String text = '';
  Map<String, Object?>? replacement;
  void copy(ClipboardFormat format) {
    version++;
    kind = format;
  }

  Map<String, Object?> get revision => {
    'kind': 'clipboard_media_state',
    'version': version,
    'format': kind.name,
    'size': 0,
  };

  @override
  Future<Map<String, Object?>> remote(
    int viewer,
    String method, {
    Map<String, Object?> fields = const {},
    bool remember = false,
  }) async {
    // Refocusing after a tab change starts a read-only baseline for viewer 8.
    if (viewer != 7) expectSync(method, 'clipboard_media_probe');
    calls.add(method);
    if (fields.containsKey('version') && fields['version'] != version) {
      throw const CollaborationIssue('changed');
    }
    switch (method) {
      case 'clipboard_push':
        text = fields['text'] as String;
        copy(ClipboardFormat.text);
        return {
          'ok': {
            'kind': 'clipboard_state',
            'version': version,
            'size': utf8.encode(text).length,
          },
        };
      case 'clipboard_text_probe':
        return {
          'ok': {
            'kind': 'clipboard_state',
            'version': version,
            'size': utf8.encode(text).length,
          },
        };
      case 'clipboard_fetch':
        return {
          'ok': {'kind': 'clipboard_chunk', 'version': version, 'text': text},
        };
      case 'clipboard_probe':
        return {
          'ok': {'kind': 'clipboard_state', 'version': version, 'size': 0},
        };
      case 'clipboard_media_probe':
        return {'ok': revision};
      case 'clipboard_files':
        return {
          'ok':
              replacement ??
              {
                'kind': 'clipboard_files',
                'version': version,
                'source': ['docs'],
                'items': ['说明.txt', '图片'],
              },
        };
      case 'clipboard_png_push':
        final offset = fields['offset'] as int;
        if (offset == 0) pending.clear();
        expectSync(offset, pending.length);
        final bytes = base64Decode(fields['data'] as String);
        expectSync(bytes.length, lessThanOrEqualTo(_chunk));
        pending.add(bytes);
        await block?.future;
        if (fields['finish'] == true) {
          await commitBlock?.future;
          commits++;
          image = pending.takeBytes();
          copy(ClipboardFormat.png);
          if (loseCommitAck) throw const CollaborationIssue('timeout');
          return {
            'ok': {...revision, 'size': image.length},
          };
        }
        return {
          'ok': {'kind': 'ok'},
        };
      case 'clipboard_png_fetch':
        if (replacement != null) return {'ok': replacement};
        final offset = fields['offset'] as int;
        await block?.future;
        return {
          'ok': {
            'kind': 'clipboard_png_chunk',
            'version': version,
            'size': image.length,
            'data': base64Encode(
              image.sublist(offset, (offset + _chunk).clamp(0, image.length)),
            ),
          },
        };
      default:
        fail('Unexpected clipboard request $method');
    }
  }
}

class _Session extends Fake implements SessionDisplayController {
  @override
  final clipboard = SessionClipboard();
  @override
  final _Peer collaboration = _Peer();
  @override
  final preferences = const WorkspacePreferences();
  @override
  int viewer = 7;
  @override
  bool canControl = true;
  @override
  bool displayAvailable = true;
  @override
  final launch = const SessionWindowLaunch(
    viewer: 7,
    address: '123456789',
    port: 0,
    origin: 'https://example.test',
    settings: DesktopSettings(),
    saved: false,
    displayName: '演示电脑',
  );
  bool media = true, granted = true, files = false;
  int quick = 0;
  bool textVariant = true;
  int released = 0;
  @override
  void release() => released++;
  @override
  DesktopInfo get info => DesktopInfo(
    generation: 10,
    quickFiles: quick,
    clipboardSyncSupported: true,
    clipboardMediaSupported: media,
    clipboardTextVariantSupported: media && textVariant,
  );
  @override
  bool allows(CollaborationCapability capability) => switch (capability) {
    CollaborationCapability.fileWrite ||
    CollaborationCapability.fileRead => files,
    CollaborationCapability.clipboard => granted,
    _ => false,
  };
}

class _Harness {
  final board = _Board();
  final session = _Session();
  final focus = FocusNode();
  _Peer get peer => session.collaboration;
  SessionClipboard get clipboard => session.clipboard;
  final uploads = <List<String>>[];
  int textReads = 0;
  String text = '';
  TransferCenter? _center;
  void stopSnapshots() {
    _center?.dispose();
    _center = null;
  }

  Future<void> mount(WidgetTester tester) async {
    LocalClipboardMedia.debugPort = board;
    final center = TransferCenter.withTransport(peer.request, (_) => const {})
      ..setDownloadRoot('/local/downloads');
    _center = center;
    const channel = MethodChannel('dev.nexdesk/window');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => board.stamp);
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        textReads++;
        return {'text': text};
      }
      if (call.method == 'Clipboard.setData') {
        text = (call.arguments as Map)['text'] as String;
        board.stamp++;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      LocalClipboardMedia.debugPort = null;
      focus.dispose();
      clipboard.dispose();
      stopSnapshots();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: Scaffold(
          body: NdToastOverlay(
            child: TransferScope(
              center: center,
              child: RemoteFileTransferScope(
                request: (viewer, paths) async {
                  expectSync(viewer, 7);
                  uploads.add(paths);
                  return 22;
                },
                child: SessionClipboardBinding(
                  session: session,
                  focus: focus,
                  active: true,
                  child: Focus(
                    focusNode: focus,
                    autofocus: true,
                    child: const SizedBox(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }
}

void main() {
  const desktops = TargetPlatformVariant({
    TargetPlatform.windows,
    TargetPlatform.macOS,
  });
  for (final reason in [
    'confirmed',
    'denied',
    'revoked',
    'changed',
    'cancel',
    'unsafe',
  ]) {
    testWidgets(
      'return files only under the confirmed local folder ($reason)',
      (tester) async {
        final h = _Harness();
        h.session.files = reason != 'denied';
        h.peer.copy(ClipboardFormat.files);
        if (reason == 'unsafe') {
          h.peer.replacement = {
            'kind': 'clipboard_files',
            'version': h.peer.version,
            'source': ['..'],
            'items': ['/bad'],
          };
        }
        await h.mount(tester);
        final context = tester.element(find.byType(SessionClipboardBinding));
        final operation = h.clipboard.download(context, h.session, () => true);
        final result = expectLater(
          operation,
          reason == 'confirmed' || reason == 'cancel'
              ? completes
              : throwsA(isA<CollaborationIssue>()),
        );
        await tester.pumpAndSettle();
        if (reason == 'denied' || reason == 'unsafe') {
          expect(find.text('开始下载'), findsNothing);
        } else {
          expect(find.textContaining('/local/downloads'), findsOneWidget);
          expect(find.text('说明.txt'), findsOneWidget);
          expect(h.peer.operations, isEmpty);
          if (reason == 'revoked') h.session.files = false;
          if (reason == 'changed') h.peer.copy(ClipboardFormat.files);
          await tester.tap(find.text(reason == 'cancel' ? '取消' : '开始下载'));
          await tester.pumpAndSettle();
        }
        await result;
        if (reason == 'confirmed') {
          expect(h.peer.operations, [
            {'operation': 'local_root', 'path': '/local/downloads'},
            {
              'operation': 'transfer',
              'transfer': {
                'direction': 'download',
                'source': ['docs'],
                'destination': [],
                'items': ['说明.txt', '图片'],
                'conflict': 'keep_both',
              },
            },
          ]);
          await tester.tap(find.byTooltip('取消下载 说明.txt'));
          await tester.pump();
          expect(h.peer.operations.last['control'], 'cancel');
        } else {
          expect(h.peer.operations, isEmpty);
        }
        if (reason == 'confirmed') {
          // Stop the test center's periodic snapshots before the binding checks timers.
          h.stopSnapshots();
        }
      },
    );
  }
  test('media protocol requires both advertised capabilities', () {
    DesktopInfo info(Map<String, bool> security) => DesktopInfo.fromJson({
      'desktop': {'security': security},
    });
    expect(info({'clipboard_media': true}).clipboardMediaSupported, isFalse);
    expect(info({'clipboard_sync': true}).clipboardMediaSupported, isFalse);
    expect(
      info({'clipboard_text_variant': true}).clipboardTextVariantSupported,
      isFalse,
    );
    expect(
      info({'clipboard_sync': true, 'clipboard_media': true})
          .clipboardTextVariantSupported,
      isFalse,
    );
    expect(
      info({
        'clipboard_sync': true,
        'clipboard_media': true,
        'clipboard_text_variant': true,
      }).clipboardTextVariantSupported,
      isTrue,
    );
    expect(
      info({'clipboard_sync': true, 'clipboard_media': true})
          .clipboardMediaSupported,
      isTrue,
    );
  });

  test('binary batches are versioned, bounded and reject malformed, truncated and stale chunks', () async {
    final peer = _Peer();
    final pipe = ClipboardTransfer(peer, 7, () => true, media: true);
    final initial = await pipe.probe();
    final bytes = Uint8List.fromList(
      List.generate(_chunk * 2 + 1, (i) => i % 256),
    );
    final revision = await pipe.pushPng(
      initial,
      bytes,
      unchanged: () async => true,
    );
    expect(peer.commits, 1);
    expect(await pipe.fetchPng(revision), bytes);
    expect(
      peer.calls.where((item) => item == 'clipboard_png_fetch'),
      hasLength(3),
    );
    await expectLater(
      pipe.pushPng(initial, bytes, unchanged: () async => true),
      throwsA(isA<CollaborationIssue>()),
    );
    await expectLater(
      pipe.pushPng(
        revision,
        Uint8List(clipboardPngLimit + 1),
        unchanged: () async => true,
      ),
      throwsA(isA<CollaborationIssue>()),
    );
    for (final bad in [
      {'version': 1},
      {'size': clipboardPngLimit + 1},
      {'data': '###'},
      {'data': 'AA=='},
    ]) {
      peer.replacement = {
        'kind': 'clipboard_png_chunk',
        'version': revision.version,
        'size': bytes.length,
        'data': 'AA==',
        ...bad,
      };
      await expectLater(
        pipe.fetchPng(revision),
        throwsA(isA<CollaborationIssue>()),
      );
    }
    expect(peer.commits, 1);
  });

  for (final replaced in [false, true]) {
    testWidgets(
      'quick file copy immediately followed by focus loss, local replacement = $replaced',
      (tester) async {
        final h = _Harness();
        h.session.quick = 3;
        await h.mount(tester);
        await tester.pump(_tick);
        const paste = MethodChannel('dev.nexdesk/paste');
        final messenger = tester.binding.defaultBinaryMessenger;
        var offers = 0;
        messenger.setMockMethodCallHandler(paste, (call) async {
          if (call.method == 'installFileOffer') {
            expectSync((call.arguments as Map)['explicitCopy'], true);
            offers++;
            return ++h.board.stamp;
          }
          return true;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(paste, null));
        h.clipboard.afterCopy();
        h.focus.unfocus();
        await tester.pump();
        if (replaced) h.board.stamp++;
        h.peer.copy(ClipboardFormat.files);
        h.peer.replacement = {
          'kind': 'clipboard_files',
          'version': h.peer.version,
          'source': ['copy-${h.peer.version}'],
          'items': ['test.txt'],
        };
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(_tick);
        expect(offers, replaced ? 0 : 1);
        expect(h.peer.operations, isEmpty);
        expect(h.peer.commits, 0);
        expect(h.board.reads, 0);
        await tester.pumpWidget(const SizedBox());
      },
      variant: desktops,
    );
  }

  testWidgets(
    'second remote copy replaces the previous OLE offer without a clipboard clear',
    (tester) async {
      final h = _Harness();
      h.session.quick = 3;
      await h.mount(tester);
      await tester.pump(_tick);
      const paste = MethodChannel('dev.nexdesk/paste');
      final messenger = tester.binding.defaultBinaryMessenger;
      final names = <String>[];
      String? owner;
      int clears = 0;
      messenger.setMockMethodCallHandler(paste, (call) async {
        if (call.method == 'installFileOffer') {
          final args = call.arguments as Map;
          expectSync(args['stamp'], h.board.stamp);
          names.add((args['items'] as List).single as String);
          owner = args['id'] as String;
          return ++h.board.stamp;
        }
        if (call.method == 'revokeFileOffer' && call.arguments == owner) {
          owner = null;
          clears++;
          h.board.stamp++;
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(paste, null));
      for (final name in ['first.txt', 'second.txt']) {
        h.clipboard.afterCopy();
        h.peer.copy(ClipboardFormat.files);
        h.peer.replacement = {
          'kind': 'clipboard_files',
          'version': h.peer.version,
          'source': ['copy-${h.peer.version}'],
          'items': [name],
        };
        await tester.pump(_tick);
      }
      expect(names, ['first.txt', 'second.txt']);
      expect(clears, 0);
      expect(h.peer.operations, isEmpty);
      h.clipboard.setEnabled(false);
      await tester.pump();
      expect(clears, 1);
      expect(owner, isNull);
    },
    variant: TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'no media on baseline or poll, paste sends one image and remote copy pulls on demand without echo',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      h.board.stamp++;
      await tester.pump(_tick);
      expect(h.board.reads, 0);
      expect(h.peer.commits, 0);
      expect(await h.clipboard.beforePaste(), isTrue);
      expect(await h.clipboard.beforePaste(), isTrue);
      expect(h.peer.commits, 1);
      expect(h.peer.image, [1, 2, 3]);
      h.peer.copy(ClipboardFormat.png);
      await tester.pump(_tick);
      expect(h.board.writes, 0);
      h.clipboard.afterCopy();
      h.peer.image = Uint8List.fromList([4, 5]);
      h.peer.copy(ClipboardFormat.png);
      await tester.pump(_tick);
      await tester.pump(_tick);
      expect(h.board.image, [4, 5]);
      expect(h.board.writes, 1);
      expect(h.peer.commits, 1);
      expect(h.textReads, 0);
    },
    variant: desktops,
  );

  testWidgets(
    'clipboard menu follows negotiated media, file permissions and sync mode',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      final context = tester.element(find.byType(SessionClipboardBinding));
      var syncing = false;
      final tools = SessionToolActions(
        context,
        h.session,
        syncEnabled: () => syncing,
      );
      Map<String, bool> menu() => {
        for (final row
            in tools
                .clipboardMenu(h.session.granted)
                .items
                .whereType<NdMenuItem>())
          row.label: row.onPressed != null,
      };
      const send = '发送本机剪贴板图片';
      const receive = '取回远端剪贴板图片';
      const files = '取回远端剪贴板文件';
      expect(menu()[send], isTrue);
      expect(menu()[receive], isTrue);
      expect(menu(), isNot(contains(files)));
      h.session.files = true;
      expect(menu()[files], isTrue);
      syncing = true;
      for (final label in [send, receive, files]) {
        expect(menu()[label], isFalse);
      }
      syncing = false;
      h.session.granted = false;
      expect(menu()[send], isFalse);
      expect(menu()[receive], isFalse);
      expect(menu(), isNot(contains(files)));
      h.session.granted = true;
      h.session.media = false;
      for (final label in [send, receive, files]) {
        expect(menu(), isNot(contains(label)));
      }
    },
  );

  testWidgets('expired copy intent cannot pull an unrelated remote image', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    h.clipboard.afterCopy();
    await tester.pump(const Duration(seconds: 4));
    h.peer.copy(ClipboardFormat.png);
    await tester.pump(_tick);
    expect(h.peer.calls, isNot(contains('clipboard_png_fetch')));
    expect(h.board.writes, 0);
  }, variant: desktops);

  testWidgets(
    'manual image exchange works with auto disabled and keeps text actions type-safe',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      h.clipboard.setEnabled(false);
      await h.clipboard.manual(h.session, true, () => true, image: true);
      h.peer.image = Uint8List.fromList([18, 22]);
      h.peer.copy(ClipboardFormat.png);
      await h.clipboard.manual(h.session, false, () => true, image: true);
      expect(h.board.image, [18, 22]);
      await expectLater(
        h.clipboard.manual(h.session, true, () => true),
        throwsA(isA<CollaborationIssue>()),
      );
      expect(h.textReads, 1);
      expect(h.peer.calls, isNot(contains('clipboard_push')));
    },
    variant: desktops,
  );

  testWidgets(
    'manual text uses the plain text of mixed images but never an alternate file path',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      h.clipboard.setEnabled(false);
      h.text = '图像附带文本';
      await h.clipboard.manual(h.session, true, () => true);
      expect(h.peer.text, h.text);
      expect(h.board.reads, 0);
      h.peer.text = '远端文字';
      h.peer.copy(ClipboardFormat.png);
      h.session.textVariant = false;
      await expectLater(
        h.clipboard.manual(h.session, false, () => true),
        throwsA(isA<CollaborationIssue>()),
      );
      expect(h.peer.calls, isNot(contains('clipboard_text_probe')));
      h.session.textVariant = true;
      await h.clipboard.manual(h.session, false, () => true);
      expect(h.text, '远端文字');
      expect(
        h.peer.calls.where((c) => c == 'clipboard_text_probe'),
        hasLength(1),
      );
      h.peer.copy(ClipboardFormat.files);
      h.board.kind = ClipboardFormat.files;
      h.text = '/private/path';
      h.board.stamp++;
      for (final send in [true, false]) {
        await expectLater(
          h.clipboard.manual(h.session, send, () => true),
          throwsA(isA<CollaborationIssue>()),
        );
      }
      expect(
        h.peer.calls.where((c) => c == 'clipboard_text_probe'),
        hasLength(1),
      );
      expect(h.textReads, 1);
      expect(h.peer.text, '远端文字');
      expect(h.text, '/private/path');
    },
    variant: desktops,
  );

  testWidgets(
    'a text-only peer never receives image data, filenames or an unintended paste',
    (tester) async {
      final h = _Harness();
      h.session.media = false;
      await h.mount(tester);
      expect(await h.clipboard.beforePaste(), isFalse);
      expect(h.peer.calls.toSet(), {'clipboard_probe'});
      expect(h.textReads, 0);
      expect(h.board.reads, 0);
    },
    variant: desktops,
  );

  for (final size in [3, _chunk, _chunk + 1]) {
    for (final reason in ['focus', 'stamp', 'permission', 'cancel']) {
      testWidgets('pending upload of $size retired before commit on $reason', (
        tester,
      ) async {
        final h = _Harness();
        h.board.image = Uint8List(size);
        await h.mount(tester);
        h.peer.block = Completer<void>();
        var finished = false;
        final result = h.clipboard.beforePaste().whenComplete(
          () => finished = true,
        );
        await tester.pump();
        expect(h.peer.pending.length, size - 1);
        switch (reason) {
          case 'focus':
            h.focus.unfocus();
          case 'stamp':
            h.board.stamp++;
          case 'permission':
            h.session.granted = false;
          case 'cancel':
            await tester.pump();
            expect(find.textContaining('正在发送图片'), findsNothing);
            h.clipboard.setEnabled(false);
        }
        await tester.pump();
        if (reason == 'focus' || reason == 'cancel') {
          expect(finished, isTrue);
          await tester.pump();
          expect(find.textContaining('正在发送图片'), findsNothing);
        }
        h.peer.block!.complete();
        await tester.pump();
        expect(await result, isFalse);
        expect(h.peer.commits, 0);
      }, variant: desktops);
    }
  }

  testWidgets(
    'a retired manual commit is reported as unconfirmed, not canceled',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      h.peer.commitBlock = Completer<void>();
      final pending = h.clipboard.manual(
        h.session,
        true,
        () => true,
        image: true,
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('正在提交图片'), findsOneWidget);
      h.clipboard.cancelManual();
      await expectLater(
        pending,
        throwsA(
          isA<CollaborationIssue>().having(
            (e) => e.code,
            'code',
            'image_unconfirmed',
          ),
        ),
      );
      h.peer.commitBlock!.complete();
      await tester.pump();
      expect(h.peer.commits, 1);
    },
    variant: desktops,
  );

  for (final scenario in ['ok', 'timeout', 'blur']) {
    testWidgets(
      'clipboard commit has a clear cancellation boundary ($scenario)',
      (tester) async {
        final h = _Harness();
        await h.mount(tester);
        h.peer.commitBlock = Completer<void>();
        h.peer.loseCommitAck = scenario == 'timeout';
        final paste = h.clipboard.beforePaste();
        await tester.pump();
        await tester.pump();
        expect(find.text('正在提交图片'), findsNothing);
        expect(find.textContaining('取消'), findsNothing);
        expect(h.peer.commits, 0);
        if (scenario == 'blur') {
          h.focus.unfocus();
          await tester.pump();
          expect(await paste, isFalse);
        }
        h.peer.commitBlock!.complete();
        await tester.pump();
        await tester.pump();
        expect(await paste, scenario == 'ok');
        expect(h.peer.commits, 1);
        if (scenario == 'timeout') {
          expect(find.textContaining('图片提交结果待确认'), findsOneWidget);
          await tester.pump(const Duration(seconds: 5));
        }
      },
      variant: desktops,
    );
  }

  testWidgets('leaving the tab revokes a native decode before publishing', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    h.board.decoding = Completer<void>();
    h.peer.image = Uint8List.fromList([9, 8]);
    h.peer.copy(ClipboardFormat.png);
    h.clipboard.afterCopy();
    await tester.pump(_tick);
    h.focus.unfocus();
    await tester.pump();
    expect(h.board.canceled, isTrue);
    h.board.decoding!.complete();
    await tester.pump(_tick);
    expect(h.board.writes, 0);
  }, variant: desktops);

  for (final reason in ['denied', 'cancel', 'viewer', 'changed', 'allow']) {
    testWidgets(
      'Finder/Explorer file paste requires an authorized confirmed destination ($reason)',
      (tester) async {
        final h = _Harness();
        h.board.kind = ClipboardFormat.files;
        h.session.files = reason != 'denied';
        await h.mount(tester);
        h.board.stamp++;
        await tester.pump(_tick);
        expect(h.board.fileReads, 0);
        final result = h.clipboard.beforePaste();
        await tester.pumpAndSettle();
        if (reason != 'denied') {
          expect(find.textContaining('演示电脑'), findsOneWidget);
          expect(h.session.released, 1);
          if (reason == 'viewer') h.session.viewer++;
          if (reason == 'changed') h.board.stamp++;
          await tester.tap(find.text(reason == 'cancel' ? '取消' : '开始上传'));
          await tester.pumpAndSettle();
        }
        expect(await result, isFalse);
        expect(h.textReads, 0);
        expect(h.peer.calls.toSet(), {'clipboard_media_probe'});
        expect(
          h.uploads,
          reason == 'allow'
              ? [
                  ['/local/private-name', '/local/photo.png'],
                ]
              : isEmpty,
        );
      },
      variant: desktops,
    );
  }
}
