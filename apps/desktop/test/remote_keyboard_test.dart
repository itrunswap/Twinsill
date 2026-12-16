import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_modifiers.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';

class _Canvas {
  _Canvas(this.tester) {
    addTearDown(focus.dispose);
  }

  final WidgetTester tester;
  final focus = FocusNode();
  final keys = <(int, bool)>[];
  final events = <(DesktopAction, int, bool)>[];
  final paste = Completer<bool>();
  int copies = 0, pastes = 0, releases = 0;
  int? rejectKeyNumber;

  Future<void> show({
    String remote = 'macOS',
    int viewer = 1,
    int generation = 1,
    bool canInput = true,
    WorkspacePreferences preferences = const WorkspacePreferences(),
    bool wall = false,
    bool Function(int, int)? switchMacInputSource,
    bool Function(KeyEvent)? shortcut,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: RemoteSurface(
          viewer: viewer,
          texture: 1,
          focus: focus,
          frameWidth: 640,
          frameHeight: 480,
          generation: generation,
          canInput: canInput,
          imeMode: shortcut == null
              ? RemoteImeMode.remote
              : RemoteImeMode.local,
          onCommitText: (_, _) async {},
          onShortcut: shortcut,
          remoteOs: remote,
          modifierMapping: preferences.modifierMapping,
          ignoredShortcuts: preferences.ignoredShortcuts,
          mapAtDestination: wall,
          switchMacInputSource: switchMacInputSource,
          afterCopy: () => copies++,
          beforePaste: () {
            pastes++;
            return paste.future;
          },
          send:
              (
                _,
                action, {
                generation = 0,
                x = 0,
                y = 0,
                code = 0,
                down = false,
              }) {
                if (action != DesktopAction.move) {
                  events.add((action, code, down));
                }
                if (action == DesktopAction.key) {
                  keys.add((code, down));
                  if (keys.length == rejectKeyNumber) return false;
                }
                if (action == DesktopAction.release) releases++;
                return true;
              },
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
  }
}

void main() {
  const win = TargetPlatformVariant({TargetPlatform.windows});
  const mac = TargetPlatformVariant({TargetPlatform.macOS});
  const ctrl = LogicalKeyboardKey.controlLeft;
  const cmd = LogicalKeyboardKey.metaLeft;
  const v = LogicalKeyboardKey.keyV;
  const c = LogicalKeyboardKey.keyC;
  const x = LogicalKeyboardKey.keyX;
  const shift = LogicalKeyboardKey.shiftLeft;
  const ctrlCode = 0x700e0;
  const cmdCode = 0x700e3;
  const vCode = 0x70019;
  const caps = LogicalKeyboardKey.capsLock;
  const rawCaps = [(0x70039, true), (0x70039, false)];
  const switchSource = [
    (ctrlCode, true),
    (0x7002c, true),
    (0x7002c, false),
    (ctrlCode, false),
  ];

  group('Windows controlling macOS', () {
    testWidgets('Caps tap switches once, bypassing Ctrl to Command mapping', (
      t,
    ) async {
      final canvas = _Canvas(t);
      await canvas.show();
      await t.sendKeyDownEvent(caps);
      await t.sendKeyRepeatEvent(caps);
      await t.pump(const Duration(milliseconds: 100));
      expect(canvas.keys, isEmpty);
      await t.sendKeyUpEvent(caps);
      expect(canvas.keys, switchSource);
      await t.sendKeyEvent(caps);
      expect(canvas.keys, [...switchSource, ...switchSource]);
      await t.pump(const Duration(seconds: 1));
      expect(canvas.keys, hasLength(8));
    }, variant: win);

    testWidgets('overlapping keys and drags cannot accidentally lock Caps', (
      t,
    ) async {
      final canvas = _Canvas(t);
      await canvas.show();
      for (final key in [shift, LogicalKeyboardKey.keyA]) {
        await t.sendKeyDownEvent(key);
        await t.sendKeyEvent(caps);
        await t.sendKeyUpEvent(key);
        await t.sendKeyDownEvent(caps);
        await t.sendKeyEvent(key);
        await t.pump(const Duration(seconds: 1));
        await t.sendKeyUpEvent(caps);
      }
      final mouse = await t.startGesture(
        t.getCenter(find.byType(RemoteSurface)),
        kind: PointerDeviceKind.mouse,
      );
      await t.sendKeyEvent(caps);
      await mouse.up();
      expect(canvas.keys, [
        for (final code in [0x700e1, 0x700e1, 0x70004, 0x70004]) ...[
          (code, true),
          (code, false),
        ],
      ]);
    }, variant: win);

    testWidgets('holding Caps sends a single lock pair and preserves Shift+A', (
      t,
    ) async {
      final canvas = _Canvas(t);
      await canvas.show();
      await t.sendKeyDownEvent(caps);
      await t.pump(const Duration(milliseconds: 499));
      expect(canvas.keys, isEmpty);
      await t.pump(const Duration(milliseconds: 1));
      await t.sendKeyRepeatEvent(caps);
      await t.sendKeyUpEvent(caps);
      await t.sendKeyDownEvent(shift);
      await t.sendKeyEvent(LogicalKeyboardKey.keyA);
      await t.sendKeyUpEvent(shift);
      expect(canvas.keys, [
        ...rawCaps,
        (0x700e1, true),
        (0x70004, true),
        (0x70004, false),
        (0x700e1, false),
      ]);
    }, variant: win);

    testWidgets(
      'synthesized Caps and interrupted taps never switch the source',
      (t) async {
        final canvas = _Canvas(t);
        await canvas.show();
        final focus = canvas.focus;
        for (final event in const [
          KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.capsLock,
            logicalKey: caps,
            timeStamp: Duration.zero,
            synthesized: true,
          ),
          KeyUpEvent(
            physicalKey: PhysicalKeyboardKey.capsLock,
            logicalKey: caps,
            timeStamp: Duration.zero,
            synthesized: true,
          ),
        ]) {
          focus.onKeyEvent!(focus, event);
        }
        await t.sendKeyDownEvent(caps);
        focus.unfocus();
        await t.pump();
        focus.requestFocus();
        await t.pump();
        await t.sendKeyUpEvent(caps);
        await t.sendKeyDownEvent(caps);
        await canvas.show(canInput: false);
        await canvas.show();
        await t.sendKeyUpEvent(caps);
        await t.sendKeyDownEvent(caps);
        await canvas.show(viewer: 2);
        await t.pump(const Duration(seconds: 1));
        await t.sendKeyUpEvent(caps);
        await t.sendKeyDownEvent(caps);
        await canvas.show(viewer: 2, generation: 2);
        await t.sendKeyUpEvent(caps);
        await t.sendKeyDownEvent(caps);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.sendKeyUpEvent(caps);
        await t.sendKeyDownEvent(caps);
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 1));
        await t.sendKeyUpEvent(caps);
        expect(canvas.keys, isEmpty);
      },
      variant: win,
    );

    testWidgets(
      'a failed switch releases Control and a queued switch follows paste',
      (t) async {
        final canvas = _Canvas(t)..rejectKeyNumber = 2;
        await canvas.show();
        await t.sendKeyEvent(caps);
        expect(canvas.keys, switchSource.take(2));
        expect(canvas.releases, 1);
        canvas.keys.clear();
        canvas.rejectKeyNumber = null;
        await t.sendKeyDownEvent(ctrl);
        await t.sendKeyEvent(v);
        await t.sendKeyUpEvent(ctrl);
        await t.sendKeyEvent(caps);
        expect(canvas.keys, [(cmdCode, true)]);
        canvas.paste.complete(true);
        await t.pump();
        expect(canvas.keys, [
          (cmdCode, true),
          (vCode, true),
          (vCode, false),
          (cmdCode, false),
          ...switchSource,
        ]);
      },
      variant: win,
    );

    testWidgets(
      'wall switches only one Mac, sync and Windows keep raw lock keys',
      (t) async {
        final canvas = _Canvas(t);
        final requests = <(int, int)>[];
        await canvas.show(
          wall: true,
          generation: 8,
          switchMacInputSource: (viewer, generation) {
            requests.add((viewer, generation));
            return true;
          },
        );
        await t.sendKeyEvent(caps);
        expect(requests, [(1, 8)]);
        expect(canvas.keys, isEmpty);
        await t.sendKeyDownEvent(caps);
        await canvas.show(wall: true, generation: 8);
        await t.sendKeyUpEvent(caps);
        expect(requests, hasLength(1));
        await t.sendKeyEvent(caps);
        await canvas.show(remote: 'Windows');
        await t.sendKeyEvent(caps);
        expect(canvas.keys, [...rawCaps, ...rawCaps]);
      },
      variant: win,
    );

    testWidgets(
      'local IME keeps Caps local and cancels a pending remote hold',
      (t) async {
        final canvas = _Canvas(t);
        await canvas.show();
        await t.sendKeyDownEvent(caps);
        await canvas.show(shortcut: (_) => false);
        await t.pump(const Duration(seconds: 1));
        await t.sendKeyUpEvent(caps);
        await t.sendKeyEvent(caps);
        expect(canvas.keys, isEmpty);
        await canvas.show();
        await t.sendKeyEvent(caps);
        expect(canvas.keys, switchSource);
      },
      variant: win,
    );
  });

  testWidgets(
    'printable Shift shortcut takes priority outside composition',
    (t) async {
      final canvas = _Canvas(t);
      var calls = 0;
      await canvas.show(
        shortcut: (event) {
          if (event is! KeyDownEvent ||
              event.logicalKey != LogicalKeyboardKey.keyF ||
              !HardwareKeyboard.instance.isShiftPressed) {
            return false;
          }
          calls++;
          return true;
        },
      );
      await t.sendKeyDownEvent(shift);
      await t.sendKeyEvent(LogicalKeyboardKey.keyF, character: 'F');
      await t.sendKeyUpEvent(shift);
      await t.sendKeyEvent(LogicalKeyboardKey.keyF, character: 'f');
      expect(calls, 1);
      expect(
        canvas.keys.where((e) => e.$1 == PhysicalKeyboardKey.keyF.usbHidUsage),
        isEmpty,
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );

  for (final success in [true, false]) {
    testWidgets(
      'mouse click and wheel follow pending paste (success=$success)',
      (t) async {
        final canvas = _Canvas(t);
        await canvas.show(remote: 'Windows');
        canvas.events.clear();
        await t.sendKeyDownEvent(ctrl);
        await t.sendKeyEvent(v);
        await t.sendKeyUpEvent(ctrl);
        await t.pump();
        const point = Offset(250, 200);
        await t.tapAt(point, kind: PointerDeviceKind.mouse);
        await t.sendEventToBinding(
          const PointerScrollEvent(position: point, scrollDelta: Offset(0, 2)),
        );
        expect(canvas.events, [(DesktopAction.key, ctrlCode, true)]);
        canvas.paste.complete(success);
        await t.pump();
        expect(canvas.events, [
          (DesktopAction.key, ctrlCode, true),
          if (success) ...[
            (DesktopAction.key, vCode, true),
            (DesktopAction.key, vCode, false),
          ],
          (DesktopAction.key, ctrlCode, false),
          (DesktopAction.button, 1, true),
          (DesktopAction.button, 1, false),
          (DesktopAction.wheel, 0, false),
        ]);
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: win,
    );
  }

  test('keyboard broadcast isolates preferences and merges legacy IME-only updates', () {
    final ignored = SessionHotkey(v.keyId, 1);
    final settings =
        const WorkspacePreferences({
              'proxy': {'host': 'local'},
              'map_modifiers': false,
              'windows_command_key': 'alt',
              'mac_alt_key': 'command',
              'forward_shortcuts': false,
              'remote_ime_mode': 'local',
              'theme_mode': 'dark',
            })
            .withIgnoredShortcuts([ignored, ignored])
            .withShortcut(SessionShortcut.wall, SessionHotkey(c.keyId, 7));
    expect(settings.imeSettings, isNot(contains('proxy')));
    expect(settings.imeSettings, isNot(contains('theme_mode')));
    final incoming = WorkspacePreferences.fromImeSettings(settings.imeSettings);
    final applied = const WorkspacePreferences().withImeSettings(incoming);
    expect(applied.sameKeyboardSettings(settings), isTrue);
    expect(applied.ignoredShortcuts, [ignored]);
    expect(applied.mapModifiers, isFalse);
    final legacy = applied.withImeSettings(
      WorkspacePreferences.fromImeSettings({
        'remote_ime_mode': 'remote',
        'unicode_input': false,
      }),
    );
    expect(legacy.remoteImeMode, RemoteImeMode.remote);
    expect(legacy.unicodeInput, isFalse);
    expect(legacy.ignoredShortcuts, [ignored]);
    expect(legacy.mapModifiers, isFalse);
    final reset = legacy.withImeSettings(const WorkspacePreferences());
    expect(reset.mapModifiers, isTrue);
    expect(reset.ignoredShortcuts, isEmpty);
    expect(reset.sameKeyboardSettings(const WorkspacePreferences()), isTrue);
  });

  testWidgets(
    'Mac maps both modifier sides and optional forward delete only on PC hosts',
    (tester) async {
      const preferences = WorkspacePreferences();
      final custom = preferences.withValue(
        WorkspacePreferences.windowsBackspaceKey,
        'delete',
      );
      final off = preferences.withValue(
        WorkspacePreferences.mapWindowsModifiersKey,
        false,
      );
      for (final os in ['Windows', 'Linux']) {
        for (final (local, target) in [
          (0x700e3, 0x700e0),
          (0x700e7, 0x700e4),
          (0x700e0, 0x700e3),
          (0x700e4, 0x700e7),
          (0x700e2, 0x700e2),
          (0x700e6, 0x700e6),
          (0x7002a, 0x7002a),
          (0x7004c, 0x7004c),
        ]) {
          expect(
            remoteKeyUsage(local, os, preferences.modifierMapping),
            target,
          );
          expect(remoteKeyUsage(local, os, off.modifierMapping), local);
          expect(
            remoteKeyUsage(local, 'macOS', preferences.modifierMapping),
            local,
          );
          expect(
            remoteKeyUsage(local, null, preferences.modifierMapping),
            local,
          );
        }
        expect(remoteKeyUsage(0x7002a, os, custom.modifierMapping), 0x7004c);
        expect(
          remoteKeyUsage(0x7002a, 'macOS', custom.modifierMapping),
          0x7002a,
        );
      }
      final canvas = _Canvas(tester);
      await canvas.show(remote: 'Windows');
      await tester.sendKeyDownEvent(cmd);
      await tester.sendKeyEvent(c);
      await tester.sendKeyEvent(x);
      await tester.sendKeyEvent(v);
      await tester.sendKeyUpEvent(cmd);
      await tester.pump();
      expect(canvas.copies, 2);
      expect(canvas.pastes, 1);
      expect(canvas.keys.last, (0x7001b, false));
      canvas.paste.complete(true);
      await tester.pump();
      expect(canvas.keys.first, (ctrlCode, true));
      expect(canvas.keys.last, (ctrlCode, false));
      expect(canvas.keys, contains((vCode, true)));
    },
    variant: mac,
  );

  testWidgets(
    'ignored chords leak no modifiers or clipboard calls and preserve the next chord',
    (tester) async {
      final canvas = _Canvas(tester);
      await canvas.show(
        preferences: const WorkspacePreferences().withIgnoredShortcuts([
          SessionHotkey(v.keyId, 1),
          SessionHotkey(c.keyId, 5),
        ]),
      );
      await tester.sendKeyDownEvent(ctrl);
      await tester.sendKeyEvent(v);
      await tester.sendKeyDownEvent(shift);
      await tester.sendKeyEvent(c);
      await tester.sendKeyUpEvent(shift);
      expect(canvas.keys, isEmpty);
      expect(canvas.pastes, 0);
      expect(canvas.copies, 0);
      await tester.sendKeyEvent(c);
      await tester.sendKeyUpEvent(ctrl);
      expect(canvas.keys, [
        (cmdCode, true),
        (0x70006, true),
        (0x70006, false),
        (cmdCode, false),
      ]);
      expect(canvas.copies, 1);
      await tester.sendKeyDownEvent(ctrl);
      await tester.sendKeyEvent(v);
      await tester.sendKeyUpEvent(ctrl);
      expect(canvas.keys.length, 4);
    },
    variant: win,
  );

  for (final (remote, wall, modifier) in [
    ('macOS', false, cmdCode),
    ('macOS', true, ctrlCode),
    ('Windows', false, ctrlCode),
  ]) {
    testWidgets(
      'paste waits for clipboard before V and release on $remote (wall=$wall)',
      (tester) async {
        final canvas = _Canvas(tester);
        await canvas.show(remote: remote, wall: wall);
        await tester.sendKeyDownEvent(ctrl);
        await tester.sendKeyEvent(v);
        await tester.sendKeyUpEvent(ctrl);
        await canvas.show(remote: remote, wall: wall);
        expect(canvas.keys, [(modifier, true)]);
        expect(canvas.pastes, 1);
        canvas.paste.complete(true);
        await tester.pump();
        expect(canvas.keys, [
          (modifier, true),
          (vCode, true),
          (vCode, false),
          (modifier, false),
        ]);
      },
      variant: win,
    );
  }

  testWidgets(
    'clipboard hook checks exact mapped modifiers and skips only the failed V pair',
    (tester) async {
      final canvas = _Canvas(tester);
      await canvas.show(
        preferences: const WorkspacePreferences({'map_modifiers': false}),
      );
      await tester.sendKeyDownEvent(ctrl);
      await tester.sendKeyEvent(v);
      await tester.sendKeyEvent(c);
      await tester.sendKeyUpEvent(ctrl);
      expect(canvas.pastes, 0);
      expect(canvas.copies, 0);
      await canvas.show();
      await tester.sendKeyDownEvent(ctrl);
      await tester.sendKeyDownEvent(shift);
      await tester.sendKeyEvent(v);
      await tester.sendKeyUpEvent(shift);
      expect(canvas.pastes, 0);
      canvas.keys.clear();
      await tester.sendKeyEvent(v);
      await tester.sendKeyEvent(c);
      await tester.sendKeyUpEvent(ctrl);
      canvas.paste.complete(false);
      await tester.pump();
      expect(canvas.pastes, 1);
      expect(canvas.copies, 1);
      expect(canvas.keys, [
        (0x70006, true),
        (0x70006, false),
        (cmdCode, false),
      ]);
    },
    variant: win,
  );

  testWidgets(
    'focus loss discards a pending paste and invalidates late replies after refocus',
    (tester) async {
      final canvas = _Canvas(tester);
      await canvas.show();
      await tester.sendKeyDownEvent(ctrl);
      await tester.sendKeyEvent(v);
      await tester.sendKeyUpEvent(ctrl);
      await tester.pump();
      expect(canvas.pastes, 1);
      canvas.focus.unfocus();
      await tester.pump();
      await canvas.show();
      await tester.sendKeyEvent(c);
      canvas.paste.complete(true);
      await tester.pump();
      expect(canvas.releases, greaterThan(0));
      expect(canvas.keys, [(cmdCode, true), (0x70006, true), (0x70006, false)]);
    },
    variant: win,
  );

  testWidgets(
    'changing viewer invalidates the pending paste without stalling fresh input',
    (tester) async {
      final canvas = _Canvas(tester);
      await canvas.show();
      await tester.sendKeyDownEvent(ctrl);
      await tester.sendKeyEvent(v);
      await tester.sendKeyUpEvent(ctrl);
      await tester.pump();
      expect(canvas.pastes, 1);
      await canvas.show(viewer: 2);
      await tester.sendKeyEvent(x);
      expect(canvas.releases, greaterThan(0));
      expect(canvas.keys, [(cmdCode, true), (0x7001b, true), (0x7001b, false)]);
      canvas.paste.complete(true);
      await tester.pump();
      expect(canvas.keys.length, 3);
    },
    variant: win,
  );
}
