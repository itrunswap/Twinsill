import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_screen.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/session/session_popovers.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/wall/wall_controller.dart';
import 'package:twinsill_desktop/wall/wall_session.dart';

import '../test_support/session_menu_fixture.dart';

const _channel = MethodChannel('dev.nexdesk/session_window');

SessionWindowLaunch _launch(int id) => SessionWindowLaunch(
  viewer: id,
  address: '192.168.1.$id',
  port: 53980,
  origin: null,
  settings: const DesktopSettings(),
  preferences: const WorkspacePreferences({'remember_presets': false}),
  identity: 'test-device',
  saved: false,
);

// Exercise both method codecs and the real tab shutdown. The runner owns
// the ordering of the closed notification and its acknowledgement.
class _SharedTab {
  _SharedTab(this.tester, {bool fromWall = true}) {
    tile = wall.add(_launch(7), inWall: fromWall)!;
    wall.show(true);
    wall.setColumns(2);
    if (fromWall) {
      wall.tileVisibility(tile, Object(), true);
      wall.focus(tile);
    }
    SessionWindow.onClosed((state) {
      expect(wall.windowClosed(state), isTrue);
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      switch (call.method) {
        case 'open':
          launches.add(SessionWindowLaunch.decode(call.arguments['launch']));
        case 'tabClosed':
          closes.add(call.arguments);
          if (blocked != null) return blocked!.future;
          await notify(call.arguments);
      }
      return true;
    });
    addTearDown(() {
      SessionWindow.onClosed(null);
      deck.dispose();
      full.dispose();
    });
  }

  final WidgetTester tester;
  final native = MenuDesktopFixture(control: true);
  late final wall = WallController(native, onEnded: (_) {});
  late final WallSession tile;
  final full = ValueNotifier(false);
  final launches = <SessionWindowLaunch>[];
  final closes = <Object>[];
  Completer<bool>? blocked;
  bool removed = false;
  late final deck = SessionDeckTab(
    popovers: SessionPopoverController(focusRemote: () {}),
    fullscreen: full,
    setFullscreen: (value) async => full.value = value,
    onRemoved: () => removed = true,
  )..setActive(true);

  Future<void> notify(Object data) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall('closed', data)),
      (_) {},
    );
  }

  Future<void> open({bool? paused}) async {
    expect(
      await wall.popOut(tile, launch: tile.windowLaunch(paused: paused)),
      isTrue,
    );
    expect(launches.single.tabEpoch, isNotNull);
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: LanSessionScreen(
          native: native,
          launch: launches.single,
          deckTab: deck,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(deck.session!.ready, isTrue);
    expect(tile.canControl, isFalse);
  }

  void pin() {
    expect(native.preview.retain(tile.viewer), isTrue);
    wall.setWall(tile, external: false);
    wall.tileVisibility(tile, Object(), true);
  }

  Future<void> close() async {
    await deck.close(confirmed: true);
    expect(removed, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tile.inDeck, isFalse);
    expect(native.preview.refs[7], 1);
    expect(native.preview.stopped, isEmpty);
    expect(native.preview.retained, [7]);
    expect(native.collaboration.virtualRequests, isEmpty);
  }
}

void main() {
  group('quality return', _qualityTests);

  testWidgets('standalone close returns the same state as a deck tab', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    final launch = SessionWindowLaunch.decode(_launch(7).encode(tabEpoch: 9));
    SessionTabReturn? returned;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'close') {
        returned = SessionTabReturn.decode(call.arguments);
      }
      return true;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: LanSessionScreen(native: native, launch: launch),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    final screen =
        tester.state(find.byType(LanSessionScreen)) as SessionDisplayController;
    final wanted = SessionQualityPreset.original.at(120);
    await screen.changeQuality(wanted);
    final closing = messenger.handlePlatformMessage(
      _channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('requestClose'),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭标签'));
    await tester.pumpAndSettle();
    await closing;
    expect(returned!.tabEpoch, 9);
    expect(returned!.connectionAttempt, 1);
    expect(returned!.controlPaused, isFalse);
    expect(returned!.preferredQuality!.toPreference(), wanted.toPreference());
    expect(native.preview.released, [7]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('invalid quality cannot synthesize a preference or discard a pause', () {
    for (final quality in [
      {'fps': '30'},
      {'chroma_444': 1},
      {'fps': 5000, 'preset': 'auto'},
    ]) {
      final returned = SessionTabReturn.decode([
        7,
        {
          'tab_epoch': 1,
          'connection_attempt': 1,
          'control_paused': true,
          'quality': quality,
        },
      ])!;
      expect(returned.controlPaused, isTrue);
      expect(returned.preferredQuality, isNull);
    }
  });

  for (final order in ['wall first', 'pin first', 'pause first']) {
    testWidgets('input stays paused on return and reopen, $order', (
      tester,
    ) async {
      final shared = _SharedTab(tester, fromWall: order == 'wall first');
      final wall = shared.wall;
      final tile = shared.tile;
      await shared.open();
      if (order == 'pin first') shared.pin();
      expect(shared.deck.session!.canControl, isTrue);
      shared.deck.toggleControl();
      expect(shared.deck.paused, isTrue);
      if (order == 'pause first') shared.pin();
      final becameControllable = <bool>[];
      tile.addListener(() => becameControllable.add(tile.canControl));
      await shared.close();
      wall.focus(tile);
      expect(tile.controlPaused, isTrue);
      expect(becameControllable, isNot(contains(true)));
      expect(wall.sendRemoteKeys(7, [4]), isFalse);
      expect(
        wall.sendInput(
          7,
          DesktopAction.key,
          generation: 1,
          code: 4,
          down: true,
        ),
        isFalse,
      );
      final other = wall.add(_launch(8))!;
      wall.focus(other);
      wall.setSyncEnabled(true);
      wall.setSyncTarget(tile, true);
      expect(wall.syncTarget(tile), isFalse);
      expect(wall.sendRemoteKeys(8, [4]), isTrue);
      expect(
        shared.native.actions.where(
          (a) => a.viewer == 7 && a.action == DesktopAction.key,
        ),
        isEmpty,
      );
      expect(await wall.popOut(tile), isTrue);
      expect(shared.launches.last.controlPaused, isTrue);
      wall.dispose();
    });
  }

  for (final initial in [true, false]) {
    testWidgets('valid return permits control after paused=$initial', (
      tester,
    ) async {
      final shared = _SharedTab(tester);
      await shared.open(paused: initial);
      if (initial) shared.deck.toggleControl();
      expect(shared.deck.paused, isFalse);
      await shared.close();
      expect(shared.tile.controlPaused, isFalse);
      expect(shared.tile.canControl, isTrue);
      shared.wall.dispose();
    });
  }

  testWidgets('cancelling tab close leaves ownership with the paused tab', (
    tester,
  ) async {
    final shared = _SharedTab(tester);
    await shared.open();
    shared.deck.toggleControl();
    final cancelled = shared.deck.close(confirmed: false);
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续会话'));
    await tester.pumpAndSettle();
    await cancelled;
    expect(shared.closes, isEmpty);
    expect(shared.tile.inDeck, isTrue);
    expect(shared.deck.paused, isTrue);
    expect(shared.native.preview.released, isEmpty);
    await shared.close();
    expect(shared.tile.controlPaused, isTrue);
    shared.wall.dispose();
  });

  testWidgets('close timeout cannot resume input or lose the frozen return', (
    tester,
  ) async {
    final shared = _SharedTab(tester);
    await shared.open();
    shared.deck.toggleControl();
    shared.blocked = Completer<bool>();
    final closing = shared.deck.close(confirmed: true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    await closing;
    expect(shared.removed, isFalse);
    expect(shared.tile.inDeck, isTrue);
    expect(shared.tile.canControl, isFalse);
    shared.blocked!.complete(false);
    shared.blocked = null;
    await shared.close();
    expect(shared.closes.first, shared.closes.last);
    expect(shared.native.preview.released, [7]);
    expect(shared.tile.controlPaused, isTrue);
    shared.wall.dispose();
  });

  for (final scenario in ['read-only', 'reconnected', 'unknown', 'zero']) {
    testWidgets('return needs current input and connection, $scenario', (
      tester,
    ) async {
      final shared = _SharedTab(tester);
      await shared.open();
      final original = shared.native.info;
      shared.native.info = DesktopInfo(
        canInput: scenario != 'read-only',
        generation: original.generation,
        connectionAttempt: switch (scenario) {
          'reconnected' => 2,
          'unknown' => null,
          'zero' => 0,
          _ => 1,
        },
      );
      await shared.close();
      expect(shared.tile.controlPaused, isTrue);
      if (scenario == 'read-only') {
        shared.tile.toggleControl();
        expect(shared.tile.controlPaused, isTrue);
      }
      shared.native.info = original;
      shared.tile.poll();
      expect(shared.tile.canControl, isFalse);
      shared.tile.toggleControl();
      expect(shared.tile.canControl, isTrue);
      shared.wall.dispose();
    });
  }

  testWidgets('late close cannot release a newer tab on the same connection', (
    tester,
  ) async {
    final shared = _SharedTab(tester);
    await shared.open();
    await shared.close();
    expect(await shared.wall.popOut(shared.tile), isTrue);
    final old = SessionTabReturn.decode(shared.closes.single)!;
    expect(shared.launches.last.tabEpoch, isNot(old.tabEpoch));
    expect(shared.wall.windowClosed(old), isFalse);
    expect(shared.tile.inDeck, isTrue);
    expect(shared.tile.canControl, isFalse);
    expect(shared.wall.windowClosed(const SessionTabReturn(7)), isTrue);
    expect(shared.tile.controlPaused, isTrue);
    shared.wall.dispose();
  });
}

void _qualityTests() {
  final base = SessionQualityPreset.automatic.at(120);
  final changes = {
    'unchanged': base,
    'fps': base.withCaps(fps: 30),
    'manual bandwidth': base.withMaxMbps(3),
    'original': base.selectPreset(SessionQualityPreset.original),
    'low latency': base.withCaps(lowLatency: true),
    'custom HD': SessionQualityPreset.high
        .at(60, fixedFps: true, chroma444: false)
        .withMaxMbps(20),
  };
  for (final entry in changes.entries) {
    testWidgets('restore ${entry.key} after thumbnail and on reopen', (
      tester,
    ) async {
      final shared = _SharedTab(tester);
      final wall = shared.wall;
      final tile = shared.tile;
      final sent = shared.native.collaboration.qualities;
      try {
        await tile.changeQuality(base);
        await shared.open();
        final tab = shared.deck.session!;
        expect(tab.preferredQuality.fps, 120);
        expect(tab.preferences.rememberPresets, isFalse);
        final requested = entry.value;
        if (entry.key != 'unchanged') await tab.changeQuality(requested);
        final before = sent.length;
        await shared.close();
        expect(sent.skip(before).map((q) => q.fps), [10]);
        expect(tile.appliedQuality, isNull);
        wall.focus(tile);
        await tester.pump();
        expect(sent.skip(before).map((q) => q.fps), [10, requested.fps]);
        expect(sent.last.toPreference(), requested.toPreference());
        expect(tile.appliedQuality!.toPreference(), requested.toPreference());
        expect(await wall.popOut(tile), isTrue);
        expect(
          shared.launches.last.preset.quality!.toPreference(),
          requested.toPreference(),
        );
        expect(
          shared.native.localCalls.where(
            (r) => r['operation'] == 'save_session_preset',
          ),
          isEmpty,
        );
      } finally {
        wall.dispose();
      }
    });
  }

  for (final fps in [0, 144]) {
    testWidgets('return the requested $fps FPS, not the host limit', (
      tester,
    ) async {
      final shared = _SharedTab(tester, fromWall: false);
      final backend = shared.native.collaboration;
      try {
        await shared.open();
        final tab = shared.deck.session!;
        final wanted = base.withCaps(fps: fps);
        final reply = backend.pendingQuality = Completer<VideoQuality>();
        final change = tab.changeQuality(wanted);
        await tester.pump();
        reply.complete(wanted.withCaps(fps: 60));
        await change;
        expect(tab.appliedQuality!.fps, 60);
        shared.pin();
        await shared.close();
        expect(shared.tile.preferredQuality.fps, fps);
        final full = backend.pendingQuality = Completer<VideoQuality>();
        shared.wall.focus(shared.tile);
        await tester.pump();
        expect(backend.qualities.last.fps, fps);
        expect(shared.tile.appliedQuality, isNull);
        full.complete(wanted.withCaps(fps: 50));
        await tester.pump();
        expect(shared.tile.appliedQuality!.fps, 50);
        expect(shared.tile.windowLaunch().preset.quality!.fps, fps);
      } finally {
        shared.wall.dispose();
      }
    });
  }

  testWidgets(
    'a rejected or unfinished change cannot replace the last success',
    (tester) async {
      final shared = _SharedTab(tester);
      final backend = shared.native.collaboration;
      try {
        await shared.open();
        final tab = shared.deck.session!;
        await tab.changeQuality(base);
        backend.qualityErrors.add('denied');
        await expectLater(
          tab.changeQuality(base.withMaxMbps(5)),
          throwsA(isA<CollaborationIssue>()),
        );
        final reply = backend.pendingQuality = Completer<VideoQuality>();
        final pending = expectLater(
          tab.changeQuality(base.withCaps(fps: 144)),
          throwsA(isA<CollaborationIssue>()),
        );
        await tester.pump();
        await shared.close();
        reply.complete(base.withCaps(fps: 144));
        await pending;
        expect(
          shared.tile.preferredQuality.toPreference(),
          base.toPreference(),
        );
        expect(await shared.wall.popOut(shared.tile), isTrue);
        expect(shared.launches.last.preset.quality!.fps, 120);
      } finally {
        shared.wall.dispose();
      }
    },
  );

  testWidgets('late and queued wall changes cannot overtake a newer tab', (
    tester,
  ) async {
    final shared = _SharedTab(tester);
    final backend = shared.native.collaboration;
    final tile = shared.tile;
    try {
      await tile.changeQuality(base);
      final reply = backend.pendingQuality = Completer<VideoQuality>();
      Future<void> change(int fps) async {
        try {
          await tile.changeQuality(base.withCaps(fps: fps));
        } on CollaborationIssue catch (error) {
          expect(error.code, 'disconnected');
        }
      }

      final late = change(144);
      await tester.pump();
      final queued = change(160);
      await shared.open();
      await shared.deck.session!.changeQuality(base.withCaps(fps: 30));
      final count = backend.qualities.length;
      await shared.close();
      shared.wall.focus(tile);
      reply.complete(base.withCaps(fps: 144));
      await Future.wait([late, queued]);
      await tester.pump();
      expect(backend.qualities.skip(count).map((q) => q.fps), [30]);
      expect(tile.preferredQuality.fps, 30);
      expect(tile.appliedQuality?.fps, 30);
    } finally {
      shared.wall.dispose();
    }
  });

  testWidgets(
    'connection change before delivery discards the whole tab return',
    (tester) async {
      final shared = _SharedTab(tester);
      try {
        await shared.open();
        await shared.deck.session!.changeQuality(base);
        shared.native.info = const DesktopInfo(
          canInput: true,
          generation: 1,
          connectionAttempt: 2,
        );
        await shared.close();
        expect(shared.tile.controlPaused, isTrue);
        expect(shared.tile.preferredQuality.fps, isNot(120));
      } finally {
        shared.wall.dispose();
      }
    },
  );

  testWidgets(
    'an acknowledgement during an unpolled reconnect cannot become a new preference',
    (tester) async {
      final shared = _SharedTab(tester);
      final backend = shared.native.collaboration;
      try {
        await shared.open();
        final tab = shared.deck.session!;
        final old = tab.preferredQuality;
        final reply = backend.pendingQuality = Completer<VideoQuality>();
        final pending = tab.changeQuality(base);
        await tester.pump();
        shared.native.info = const DesktopInfo(
          canInput: true,
          generation: 1,
          connectionAttempt: 2,
        );
        reply.complete(base);
        await expectLater(pending, throwsA(isA<CollaborationIssue>()));
        await tester.pump(const Duration(milliseconds: 250));
        expect(tab.preferredQuality.toPreference(), old.toPreference());
        await shared.close();
        expect(shared.tile.preferredQuality.fps, old.fps);
      } finally {
        shared.wall.dispose();
      }
    },
  );
}
