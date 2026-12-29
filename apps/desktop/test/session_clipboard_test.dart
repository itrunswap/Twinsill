import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/lan/clipboard_transfer.dart';
import 'package:twinsill_desktop/lan/local_clipboard_media.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/lan/session_screen.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/session/session_clipboard.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

import '../test_support/session_menu_fixture.dart';

class _Peer extends MenuCollaborationFixture {
  int version = 1, uploads = 0;
  String text = 'existing remote';
  String buffer = '';
  Completer<void>? reading;
  String? failOnce;

  void copy(String value) {
    text = value;
    version++;
  }

  Map<String, Object?> get state => {
    'kind': 'clipboard_state',
    'version': version,
    'size': utf8.encode(text).length,
  };

  @override
  Future<Map<String, Object?>> remote(
    int viewer,
    String kind, {
    Map<String, Object?> fields = const {},
    bool remember = false,
  }) async {
    if (!kind.startsWith('clipboard_')) {
      return super.remote(viewer, kind, fields: fields, remember: remember);
    }
    calls.add(kind);
    if (failOnce == kind) {
      failOnce = null;
      throw const CollaborationIssue('busy');
    }
    if (fields.containsKey('version') && fields['version'] != version) {
      throw const CollaborationIssue('changed');
    }
    switch (kind) {
      case 'clipboard_probe':
        return {'ok': state};
      case 'clipboard_fetch':
        await reading?.future;
        final offset = fields['offset'] as int;
        final tail = utf8.decode(utf8.encode(text).sublist(offset));
        return {
          'ok': {
            'kind': 'clipboard_chunk',
            'version': version,
            'text': textChunks(tail).first,
          },
        };
      case 'clipboard_push':
        if (fields['offset'] == 0) buffer = '';
        expect(fields['offset'], utf8.encode(buffer).length);
        expect(fields['transfer'], isPositive);
        final part = fields['text'] as String;
        expect(utf8.encode(part).length, lessThanOrEqualTo(4096));
        buffer += part;
        if (fields['finish'] == true) {
          copy(buffer);
          uploads++;
          return {'ok': state};
        }
        return {
          'ok': {'kind': 'ok'},
        };
      case 'clipboard_read':
        return {
          'ok': {'kind': 'clipboard', 'text': text},
        };
      case 'clipboard_write':
        copy(fields['text'] as String);
        return {
          'ok': {'kind': 'ok'},
        };
      default:
        throw StateError(kind);
    }
  }
}

class _Session extends Fake implements SessionDisplayController {
  @override
  WorkspacePreferences preferences = const WorkspacePreferences();
  @override
  final clipboard = SessionClipboard();
  @override
  final _Peer collaboration = _Peer();
  @override
  int viewer = 7;
  @override
  bool displayAvailable = true;
  @override
  bool canControl = true;
  bool granted = true;
  bool supported = true;
  @override
  DesktopInfo get info =>
      DesktopInfo(generation: 1, clipboardSyncSupported: supported);
  @override
  bool allows(CollaborationCapability capability) =>
      granted && capability == CollaborationCapability.clipboard;
}

class _TextBoard extends Fake implements ClipboardMediaPort {
  @override
  int? sequence() => null;

  @override
  Future<ClipboardFormat> format(int stamp) async => ClipboardFormat.text;
}

class _Harness {
  final focus = FocusNode();
  final session = _Session();
  _Peer get peer => session.collaboration;
  SessionClipboard get clipboard => session.clipboard;
  String local = 'private text';
  int reads = 0, writes = 0;
  void install(WidgetTester tester) {
    // Even when testing against a real DLL, use only the simulated clipboard.
    LocalClipboardMedia.debugPort = _TextBoard();
    addTearDown(() => LocalClipboardMedia.debugPort = null);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        reads++;
        return {'text': local};
      }
      if (call.method == 'Clipboard.setData') {
        local = (call.arguments as Map)['text'] as String;
        writes++;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      focus.dispose();
      clipboard.dispose();
    });
  }

  Future<void> show(WidgetTester tester, {bool active = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SessionClipboardBinding(
          session: session,
          focus: focus,
          active: active,
          child: Focus(
            focusNode: focus,
            autofocus: true,
            child: const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pump();
  }
}

const _tick = Duration(milliseconds: 500);

void main() {
  testWidgets(
    'Windows session pastes synced text with Command on Mac, and pauses in read-only mode',
    (tester) async {
      final h = _Harness()..install(tester);
      const channel = MethodChannel('dev.nexdesk/window');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'clipboardStamp' ? 1 : true,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      h.peer.grant |= CollaborationCapability.clipboard.bit;
      final native = MenuDesktopFixture(control: true, collaboration: h.peer);
      native.info = DesktopInfo(
        canInput: true,
        selected: 'first',
        generation: 1,
        displays: native.info.displays,
        sourceWidth: 1920,
        sourceHeight: 1080,
        remoteOs: 'macOS',
        clipboardSyncSupported: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: nexdeskTheme(Brightness.light),
          home: LanSessionScreen(
            native: native,
            launch: const SessionWindowLaunch(
              viewer: 7,
              address: '123456789',
              port: 0,
              origin: 'https://example.test',
              settings: DesktopSettings(),
              saved: false,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pumpAndSettle();
      final surface = tester.widget<RemoteSurface>(find.byType(RemoteSurface));
      final binding = tester.widget<SessionClipboardBinding>(
        find.byType(SessionClipboardBinding),
      );
      expect(surface.canInput, isTrue);
      expect(binding.session.info.clipboardSyncSupported, isTrue);
      expect(binding.session.allows(CollaborationCapability.clipboard), isTrue);
      expect(binding.active, isTrue);
      expect(
        surface.focus.hasPrimaryFocus,
        isTrue,
        reason: primaryFocus.toString(),
      );
      expect(h.peer.calls, contains('clipboard_probe'));
      expect(h.peer.uploads, 0);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.peer.text, h.local);
      expect(
        native.actions
            .where((a) => a.action == DesktopAction.key)
            .map((a) => (a.code, a.down)),
        [(0x700e3, true), (0x70019, true), (0x70019, false), (0x700e3, false)],
      );
      native.info = DesktopInfo(
        selected: 'first',
        generation: 1,
        displays: native.info.displays,
        sourceWidth: 1920,
        sourceHeight: 1080,
        remoteOs: 'macOS',
        clipboardSyncSupported: true,
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(
        tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
        isFalse,
      );
      h.peer.copy('private remote');
      await tester.pump(_tick);
      expect(h.writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  test('only explicit clipboard capability advertises versioned reads', () {
    expect(
      DesktopInfo.fromJson({
        'desktop': {
          'security': {'power_actions': true},
        },
      }).clipboardSyncSupported,
      isFalse,
    );
    expect(
      DesktopInfo.fromJson({
        'desktop': {
          'security': {'clipboard_sync': true},
        },
      }).clipboardSyncSupported,
      isTrue,
    );
  });

  test('UTF8 transfers round trip, reject stale versions, empty, invalid and oversized text', () async {
    final peer = _Peer();
    final wire = ClipboardTransfer(peer, 7, () => true);
    final value = 'a' * 4095 + '\u{1f600}中文' * 1100;
    final initial = await wire.probe();
    final revision = await wire.push(initial, value);
    expect(peer.text, value);
    expect(await wire.fetch(revision), value);
    expect(
      peer.calls.where((item) => item == 'clipboard_push').length,
      greaterThan(2),
    );
    await expectLater(
      wire.push(initial, 'old'),
      throwsA(isA<CollaborationIssue>()),
    );
    for (final bad in ['', 'a\u0000b', 'a' * (clipboardByteLimit + 1)]) {
      await expectLater(
        wire.push(revision, bad),
        throwsA(isA<CollaborationIssue>()),
      );
    }
    expect(peer.uploads, 1);
  });

  testWidgets(
    'first focus baselines, local and remote changes sync once, empty changes preserve the peer',
    (tester) async {
      final h = _Harness()..install(tester);
      await h.show(tester);
      expect(h.peer.calls, ['clipboard_probe']);
      expect(h.local, 'private text');
      h.local = 'one\r\ntwo';
      await tester.pump(_tick);
      expect(h.peer.text, 'one\ntwo');
      await tester.pump(_tick);
      expect(h.peer.uploads, 1);
      expect(h.writes, 0);
      h.peer.copy('来自远端\u{1f388}');
      await tester.pump(_tick);
      expect(h.local, '来自远端\u{1f388}');
      await tester.pump(_tick);
      expect(h.peer.uploads, 1);
      expect(h.writes, 1);
      h.local = '';
      await tester.pump(_tick);
      expect(h.peer.text, '来自远端\u{1f388}');
      h.local = 'preserve';
      await tester.pump(_tick);
      h.peer.copy('');
      await tester.pump(_tick);
      expect(h.local, 'preserve');
    },
  );

  testWidgets(
    'paste pushes pre-existing local text on demand and immediate copy-paste prefers the target',
    (tester) async {
      final h = _Harness()..install(tester);
      await h.show(tester);
      expect(await h.clipboard.beforePaste(), isTrue);
      expect(h.peer.text, h.local);
      h.clipboard.afterCopy();
      h.peer.copy('new selection');
      expect(await h.clipboard.beforePaste(), isTrue);
      expect(h.local, 'new selection');
      expect(h.peer.uploads, 1);
      await tester.pump(_tick);
      expect(h.writes, 1);
    },
  );

  testWidgets(
    'no polling for denied, read-only, legacy, inactive, unfocused or disabled sessions',
    (tester) async {
      final h = _Harness()..install(tester);
      h.session.granted = false;
      await h.show(tester);
      h.session.granted = true;
      h.session.canControl = false;
      await h.show(tester);
      h.session.canControl = true;
      h.session.supported = false;
      await h.show(tester);
      expect(h.peer.calls, isEmpty);
      await h.clipboard.manual(h.session, true, () => true);
      expect(h.peer.calls, ['clipboard_write']);
      h.session.supported = true;
      await h.show(tester, active: false);
      await tester.pump(_tick);
      expect(h.peer.calls, ['clipboard_write']);
      await h.show(tester);
      expect(h.peer.calls.last, 'clipboard_probe');
      h.clipboard.setEnabled(false);
      h.local = 'ignored';
      await tester.pump(_tick);
      expect(h.peer.calls.length, 2);
      h.clipboard.setEnabled(true);
      await tester.pump();
      h.focus.unfocus();
      await tester.pump();
      h.peer.copy('background');
      await tester.pump(_tick);
      expect(h.local, 'ignored');
      expect(h.peer.uploads, 0);
    },
  );

  testWidgets('a transient write or fetch is retried without a second copy', (
    tester,
  ) async {
    final h = _Harness()..install(tester);
    await h.show(tester);
    h.peer.failOnce = 'clipboard_push';
    h.local = 'upload me';
    await tester.pump(_tick);
    expect(h.peer.uploads, 0);
    await tester.pump(_tick);
    expect(h.peer.text, h.local);
    h.peer.failOnce = 'clipboard_fetch';
    h.peer.copy('download me');
    await tester.pump(_tick);
    expect(h.writes, 0);
    await tester.pump(_tick);
    expect(h.local, 'download me');
    expect(h.writes, 1);
  });

  testWidgets(
    'live global opt-out stops polling and does not override a session opt-out',
    (tester) async {
      final h = _Harness()..install(tester);
      await h.show(tester);
      h.session.preferences = h.session.preferences.withImeSettings(
        WorkspacePreferences.fromImeSettings({'clipboard': false}),
      );
      await h.show(tester);
      h.local = 'private';
      await tester.pump(_tick);
      expect(h.peer.calls, ['clipboard_probe']);
      h.clipboard.setEnabled(false);
      h.session.preferences = const WorkspacePreferences();
      await h.show(tester);
      await tester.pump(_tick);
      expect(h.peer.calls, ['clipboard_probe']);
    },
  );

  testWidgets(
    'inactive native windows do not read clipboard contents, returning only baselines',
    (tester) async {
      final h = _Harness()..install(tester);
      const window = MethodChannel('dev.nexdesk/window');
      var stamp = -1;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        window,
        (call) async => call.method == 'clipboardStamp' ? stamp : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(window, null));
      await h.show(tester);
      await tester.pump(_tick);
      expect(h.peer.calls, isEmpty);
      stamp = 10;
      await tester.pump(_tick);
      await tester.pump(_tick);
      expect(h.reads, 0);
      expect(h.peer.uploads, 0);
      h.local = 'new text';
      stamp++;
      await tester.pump(_tick);
      expect(h.peer.text, 'new text');
      expect(h.reads, 1);
      stamp = -1;
      await tester.pump(_tick);
      h.local = 'from another window';
      stamp = 20;
      await tester.pump(_tick);
      expect(h.peer.uploads, 1);
      expect(h.reads, 1);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'manual fetch canceled during a tab switch never writes to the local clipboard',
    (tester) async {
      final h = _Harness()..install(tester);
      await h.show(tester);
      h.peer.reading = Completer<void>();
      final pending = h.clipboard.manual(h.session, false, () => true);
      final result = expectLater(
        pending,
        throwsA(
          isA<CollaborationIssue>().having((e) => e.code, 'code', 'canceled'),
        ),
      );
      await tester.pump();
      expect(h.peer.calls.last, 'clipboard_fetch');
      h.clipboard.cancelManual();
      h.peer.reading!.complete();
      await tester.pump();
      await result;
      expect(h.writes, 0);
    },
  );

  for (final reason in [
    'viewer',
    'permission',
    'focus',
    'hidden',
    'local',
    'disposal',
  ]) {
    testWidgets(
      'in-flight fetch cannot overwrite local text after $reason change',
      (tester) async {
        final h = _Harness()..install(tester);
        await h.show(tester);
        h.peer.reading = Completer<void>();
        h.peer.copy('delayed');
        await tester.pump(_tick);
        expect(h.peer.calls.last, 'clipboard_fetch');
        switch (reason) {
          case 'viewer':
            h.session.viewer++;
          case 'permission':
            h.session.granted = false;
          case 'focus':
            await h.show(tester, active: false);
            await h.show(tester);
          case 'hidden':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            await tester.pump();
          case 'local':
            h.local = 'newer';
          case 'disposal':
            await tester.pumpWidget(const SizedBox());
        }
        h.peer.reading!.complete();
        await tester.pump();
        expect(h.writes, 0);
        if (reason == 'local') {
          await tester.pump(_tick);
          expect(h.peer.text, 'delayed');
          expect(h.local, 'newer');
        }
        if (reason == 'hidden') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
        }
      },
    );
  }
}
