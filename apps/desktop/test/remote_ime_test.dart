import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_ime.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/components/nd_glass_chip.dart';

const _window = MethodChannel('dev.nexdesk/window');

void main() {
  final ime = RemoteImeController.instance;
  late List<bool> changes;

  setUp(() {
    changes = [];
    ime.resetForTesting(handler: (value) async => changes.add(value));
  });
  tearDown(() => ime.resetForTesting());

  testWidgets('fresh multi-character input with a repeated start', (
    tester,
  ) async {
    final sent = await _startLocalInput(tester);
    final input = tester.testTextInput;
    input.enterText('你');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 280));
    expect(input.editingState?['text'], '');
    final focus = tester
        .widget<RemoteSurface>(find.byType(RemoteSurface))
        .focus;
    focus.onKeyEvent!(
      focus,
      const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyN,
        logicalKey: LogicalKeyboardKey.process,
        timeStamp: Duration.zero,
      ),
    );
    input.enterText('你好');
    await tester.pump();
    expect(sent, ['你', '你好']);
    await tester.pump(const Duration(milliseconds: 280));
    input.enterText('');
    input.enterText('你好呀');
    await tester.pump();
    expect(sent, ['你', '你好', '你好呀']);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('committed text and physical editing keys share one FIFO', (
    tester,
  ) async {
    final gate = Completer<void>();
    final focus = _focus();
    final seen = <Object>[];
    await tester.pumpWidget(
      MaterialApp(
        home: _surface(
          focus,
          mode: RemoteImeMode.local,
          onKey: (code, down) => seen.add((code, down)),
          commit: (text) async {
            seen.add(text);
            if (text == '甲') await gate.future;
          },
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    tester.testTextInput.enterText('甲');
    await tester.pump();
    tester.testTextInput.enterText('甲乙');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    tester.testTextInput.enterText('甲乙丙');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    expect(seen, ['甲']);
    gate.complete();
    await tester.pump();
    expect(seen, [
      '甲',
      '乙',
      (PhysicalKeyboardKey.enter.usbHidUsage, true),
      (PhysicalKeyboardKey.enter.usbHidUsage, false),
      (PhysicalKeyboardKey.backspace.usbHidUsage, true),
      (PhysicalKeyboardKey.backspace.usbHidUsage, false),
      '丙',
      (PhysicalKeyboardKey.arrowLeft.usbHidUsage, true),
      (PhysicalKeyboardKey.arrowLeft.usbHidUsage, false),
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'local composition stays on the canvas and commits in FIFO order',
    (tester) async {
      final focus = _focus();
      final input = tester.testTextInput;
      final keys = <(int, bool)>[];
      final sent = <String>[];
      final first = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          home: _surface(
            focus,
            mode: RemoteImeMode.local,
            keys: keys,
            commit: (text) async {
              sent.add(text);
              if (sent.length == 1) await first.future;
            },
          ),
        ),
      );
      expect(input.hasAnyClients, isFalse);
      focus.requestFocus();
      await tester.pump();
      expect(input.hasAnyClients, isTrue);
      expect(input.isVisible, isTrue);
      expect(changes, isEmpty);
      input.log.clear();
      input.updateEditingValue(
        const TextEditingValue(composing: TextRange.collapsed(0)),
      );
      await tester.pump();
      expect(
        input.log.where((e) => e.method == 'TextInput.setEditingState'),
        isEmpty,
      );
      input.updateEditingValue(
        const TextEditingValue(
          text: 'zhong',
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();
      expect(find.widgetWithText(NdGlassChip, '本机输入法 · zhong'), findsOneWidget);
      for (final key in [
        LogicalKeyboardKey.keyG,
        LogicalKeyboardKey.backspace,
        LogicalKeyboardKey.pageDown,
        LogicalKeyboardKey.digit1,
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.escape,
      ]) {
        expect(await tester.sendKeyEvent(key), isFalse);
      }
      expect(keys, isEmpty);
      expect(sent, isEmpty);
      const commits = ['中', '文', '，', 'a', '1', '1', ' '];
      var buffer = '';
      for (final text in commits) {
        buffer += text;
        input.enterText(buffer);
        await tester.pump();
      }
      expect(find.byType(NdGlassChip), findsNothing);
      expect(sent, ['中']);
      first.complete();
      await tester.idle();
      expect(sent, commits);
      expect(changes, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(input.hasAnyClients, isFalse);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Windows process keys and printable input bypass all Flutter shortcuts',
    (tester) async {
      final focus = _focus();
      final keys = <(int, bool)>[];
      final shortcuts = <LogicalKeyboardKey>[];
      final sent = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Focus(
            onKeyEvent: (_, event) {
              shortcuts.add(event.logicalKey);
              return KeyEventResult.handled;
            },
            child: _surface(
              focus,
              mode: RemoteImeMode.local,
              keys: keys,
              commit: (text) async => sent.add(text),
            ),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      for (final (logical, physical) in [
        (LogicalKeyboardKey.process, PhysicalKeyboardKey.keyN),
        (LogicalKeyboardKey.process, PhysicalKeyboardKey.comma),
        (LogicalKeyboardKey.convert, PhysicalKeyboardKey.convert),
        (LogicalKeyboardKey.zenkakuHankaku, PhysicalKeyboardKey.backquote),
        (LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA),
        (LogicalKeyboardKey.space, PhysicalKeyboardKey.space),
      ]) {
        final down = KeyDownEvent(
          physicalKey: physical,
          logicalKey: logical,
          timeStamp: Duration.zero,
        );
        final up = KeyUpEvent(
          physicalKey: physical,
          logicalKey: logical,
          timeStamp: Duration.zero,
        );
        expect(down.character, isNull);
        for (final event in [down, up]) {
          expect(
            focus.onKeyEvent!(focus, event),
            KeyEventResult.skipRemainingHandlers,
          );
        }
      }
      expect(await tester.sendKeyEvent(LogicalKeyboardKey.space), isFalse);
      expect(await tester.sendKeyEvent(LogicalKeyboardKey.keyA), isFalse);
      tester.testTextInput.enterText('，');
      await tester.pump();
      expect(shortcuts, isEmpty);
      expect(keys, isEmpty);
      expect(sent, ['，']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'committed prefix is sent while composition continues without clearing',
    (tester) async {
      final sent = await _startLocalInput(tester);
      final input = tester.testTextInput;
      input.updateEditingValue(
        const TextEditingValue(
          text: '你好shijie',
          composing: TextRange(start: 2, end: 8),
        ),
      );
      await tester.pump();
      expect(sent, ['你好']);
      expect(find.text('本机输入法 · shijie'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 400));
      expect(_clears(input), isEmpty);
      input.enterText('你好世界');
      await tester.pump();
      expect(sent, ['你好', '世界']);
      expect(find.byType(NdGlassChip), findsNothing);
      await tester.pump(const Duration(milliseconds: 250));
      expect(_clears(input), hasLength(1));
      expect(input.editingState?['text'], '');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final afterClear in [false, true]) {
    testWidgets(
      'incremental edits are sent exactly once (after clear: $afterClear)',
      (tester) async {
        final sent = await _startLocalInput(tester);
        final input = tester.testTextInput;
        input.enterText('a');
        await tester.pump();
        await tester.pump(Duration(milliseconds: afterClear ? 250 : 200));
        expect(_clears(input), hasLength(afterClear ? 1 : 0));
        if (afterClear) {
          input.enterText('a');
          await tester.pump();
          expect(sent, ['a']);
        }
        input.enterText('ab');
        await tester.pump();
        input.enterText('ab');
        await tester.pump(const Duration(milliseconds: 60));
        expect(_clears(input), hasLength(afterClear ? 1 : 0));
        expect(sent, ['a', 'b']);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'a deliberate repeat just after clearing is distinct from a late echo',
    (tester) async {
      final sent = await _startLocalInput(tester);
      final input = tester.testTextInput;
      input.enterText('a');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      input.enterText('a');
      await tester.pump();
      expect(sent, ['a']);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
      input.enterText('a');
      await tester.pump();
      expect(sent, ['a', 'a']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'rebasing an edited buffer does not replay its previous contents',
    (tester) async {
      final sent = await _startLocalInput(tester);
      final input = tester.testTextInput;
      for (final snapshot in ['abc', 'ab', 'xy', 'xyz', 'xyz']) {
        input.enterText(snapshot);
        await tester.pump();
      }
      expect(sent, ['abc', 'z']);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
      input.enterText('xyz');
      await tester.pump();
      expect(sent, ['abc', 'z', 'xyz']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'losing focus cancels the old idle clear and forgets its prefix',
    (tester) async {
      final sent = await _startLocalInput(tester);
      final input = tester.testTextInput;
      final focus = tester
          .widget<RemoteSurface>(find.byType(RemoteSurface))
          .focus;
      input.enterText('新');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      focus.unfocus();
      await tester.pump();
      focus.requestFocus();
      await tester.pump();
      input.log.clear();
      input.enterText('新');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(sent, ['新', '新']);
      expect(_clears(input), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a stale prefix shifts UTF-16 composition offsets and expires on a fresh buffer',
    (tester) async {
      final sent = await _startLocalInput(tester);
      final input = tester.testTextInput;
      input.enterText('𠀀');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      input.updateEditingValue(
        const TextEditingValue(
          text: '𠀀你hao',
          composing: TextRange(start: 3, end: 6),
        ),
      );
      await tester.pump();
      expect(sent, ['𠀀', '你']);
      expect(find.text('本机输入法 · hao'), findsOneWidget);
      input.enterText('𠀀你好');
      await tester.pump();
      input.enterText('！');
      await tester.pump();
      expect(sent, ['𠀀', '你', '好', '！']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('long composition stays on one line and cancels pending clears', (
    tester,
  ) async {
    final sent = await _startLocalInput(tester);
    final input = tester.testTextInput;
    input.enterText('字');
    await tester.pump();
    final pinyin = 'pinyin' * 100;
    input.updateEditingValue(
      TextEditingValue(
        text: '字$pinyin',
        composing: TextRange(start: 1, end: pinyin.length + 1),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final label = tester.widget<Text>(find.text('本机输入法 · $pinyin'));
    expect(label.maxLines, 1);
    expect(label.overflow, TextOverflow.ellipsis);
    expect(sent, ['字']);
    expect(_clears(input), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('local mode sends shortcuts and editing keys exactly once', (
    tester,
  ) async {
    final focus = _focus();
    final input = tester.testTextInput;
    final keys = <(int, bool)>[];
    final sent = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: _surface(
          focus,
          mode: RemoteImeMode.local,
          keys: keys,
          commit: (text) async => sent.add(text),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.keyA), isFalse);
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.digit1), isFalse);
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.space), isFalse);
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.comma), isFalse);
    expect(keys, isEmpty);
    input.enterText('a1');
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(keys, [
      (0x700e0, true),
      (0x70006, true),
      (0x70006, false),
      (0x700e0, false),
    ]);
    keys.clear();
    for (final (key, physical) in [
      (LogicalKeyboardKey.backspace, PhysicalKeyboardKey.backspace),
      (LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter),
      (LogicalKeyboardKey.tab, PhysicalKeyboardKey.tab),
      (LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft),
      (LogicalKeyboardKey.f1, PhysicalKeyboardKey.f1),
    ]) {
      expect(await tester.sendKeyEvent(key), isTrue);
      expect(keys, [
        (physical.usbHidUsage, true),
        (physical.usbHidUsage, false),
      ]);
      keys.clear();
    }
    await input.receiveAction(TextInputAction.done);
    input.enterText('\n');
    await tester.pump();
    expect(sent, ['a1']);
    expect(keys, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'composing releases held modifiers and cancellation sends no text',
    (tester) async {
      final focus = _focus();
      final keys = <(int, bool)>[];
      final sent = <String>[];
      var releases = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: _surface(
            focus,
            mode: RemoteImeMode.local,
            keys: keys,
            commit: (text) async => sent.add(text),
            onRelease: () => releases++,
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      expect(keys, [(0x700e1, true)]);
      final before = releases;
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'pin',
          composing: TextRange(start: 0, end: 3),
        ),
      );
      await tester.pump();
      expect(releases, before + 1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      tester.testTextInput.enterText('');
      await tester.pump();
      expect(find.byType(NdGlassChip), findsNothing);
      expect(sent, isEmpty);
      expect(keys, [(0x700e1, true)]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'queued text, keys and composition cannot cross to another viewer',
    (tester) async {
      final focus = _focus();
      final first = Completer<void>();
      final sent = <(int, String)>[];
      final keys = <(int, bool)>[];
      Future<void> show(int viewer) => tester.pumpWidget(
        MaterialApp(
          home: _surface(
            focus,
            viewer: viewer,
            keys: keys,
            mode: RemoteImeMode.local,
            commit: (text) async {
              sent.add((viewer, text));
              if (sent.length == 1) await first.future;
            },
          ),
        ),
      );
      await show(1);
      focus.requestFocus();
      await tester.pump();
      final input = tester.testTextInput;
      input.enterText('甲');
      await tester.pump();
      input.enterText('甲乙');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(keys, isEmpty);
      input.updateEditingValue(
        const TextEditingValue(
          text: '甲乙bing',
          composing: TextRange(start: 2, end: 6),
        ),
      );
      await tester.pump();
      await show(2);
      expect(find.byType(NdGlassChip), findsNothing);
      expect(input.editingState?['text'], '');
      input.enterText('丁');
      await tester.pump();
      expect(sent, [(1, '甲'), (2, '丁')]);
      first.complete();
      await tester.pump();
      expect(sent, [(1, '甲'), (2, '丁')]);
      expect(keys, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'focus loss releases keys immediately and retires the pending queue',
    (tester) async {
      final focus = _focus();
      final gate = Completer<void>();
      final keys = <(int, bool)>[];
      final sent = <String>[];
      var releases = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: _surface(
            focus,
            mode: RemoteImeMode.local,
            keys: keys,
            onRelease: () => releases++,
            commit: (text) async {
              sent.add(text);
              if (text == '甲') await gate.future;
            },
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      tester.testTextInput.enterText('甲');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      final prior = releases;
      focus.unfocus();
      await tester.pump();
      expect(releases, greaterThan(prior));
      focus.requestFocus();
      await tester.pump();
      tester.testTextInput.enterText('乙');
      await tester.pump();
      expect(sent, ['甲', '乙']);
      gate.complete();
      await tester.pump();
      expect(keys, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('local caret follows the drawn canvas, click and resize', (
    tester,
  ) async {
    final focus = _focus();
    final input = tester.testTextInput;
    Map last(String method) =>
        input.log.lastWhere((c) => c.method == method).arguments as Map;
    await tester.pumpWidget(
      MaterialApp(
        home: Padding(
          padding: const EdgeInsets.all(40),
          child: _surface(
            focus,
            mode: RemoteImeMode.local,
            commit: (_) async {},
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pumpAndSettle();
    final canvas = find.byType(Texture);
    final size = tester.getSize(canvas);
    final origin = tester.getTopLeft(canvas);
    expect(last('TextInput.setCaretRect'), {
      'x': size.width / 2,
      'y': size.height * .75,
      'width': 2.0,
      'height': 20.0,
    });
    final transform =
        last('TextInput.setEditableSizeAndTransform')['transform'] as List;
    expect(transform[12], origin.dx);
    expect(transform[13], origin.dy);
    await tester.tapAt(origin + const Offset(81, 96));
    await tester.pump();
    expect(last('TextInput.setCaretRect'), {
      'x': 81.0,
      'y': 96.0,
      'width': 2.0,
      'height': 20.0,
    });
    expect(last('TextInput.setMarkedTextRect'), last('TextInput.setCaretRect'));
    await tester.binding.setSurfaceSize(const Size(500, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpAndSettle();
    expect(
      last('TextInput.setEditableSizeAndTransform')['width'],
      tester.getSize(canvas).width,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('switching modes, menus and inactivity close the local client', (
    tester,
  ) async {
    final focus = _focus();
    final input = tester.testTextInput;
    final sent = <String>[];
    Future<void> show({
      bool local = true,
      bool canInput = true,
      bool sender = true,
    }) => tester.pumpWidget(
      MaterialApp(
        home: _surface(
          focus,
          canInput: canInput,
          mode: local ? RemoteImeMode.local : RemoteImeMode.remote,
          commit: sender ? (text) async => sent.add(text) : null,
        ),
      ),
    );
    await show();
    focus.requestFocus();
    await tester.pump();
    expect(input.hasAnyClients, isTrue);
    input.updateEditingValue(
      const TextEditingValue(
        text: 'ni',
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pump();
    await show(local: false);
    expect(input.hasAnyClients, isFalse);
    expect(changes, [true]);
    await show();
    expect(input.hasAnyClients, isTrue);
    expect(changes, [true, false]);
    expect(input.editingState?['text'], '');
    expect(find.byType(NdGlassChip), findsNothing);
    await show(canInput: false);
    expect(input.hasAnyClients, isFalse);
    await show();
    expect(input.hasAnyClients, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(input.hasAnyClients, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(input.hasAnyClients, isTrue);
    focus.unfocus();
    await tester.pump();
    expect(input.hasAnyClients, isFalse);
    focus.requestFocus();
    await tester.pump();
    await show(sender: false);
    expect(input.hasAnyClients, isFalse);
    expect(changes, [true, false, true]);
    expect(sent, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  test(
    'owners are idempotent and only the last release restores IME',
    () async {
      final a = Object(), b = Object();
      ime.setSuppressed(a, true);
      ime.setSuppressed(a, true);
      ime.setSuppressed(b, true);
      ime.setSuppressed(a, false);
      ime.setSuppressed(a, false);
      await Future<void>.value();
      expect(ime.suppressed, isTrue);
      expect(changes, [true]);

      ime.setSuppressed(b, false);
      await Future<void>.value();
      expect(ime.suppressed, isFalse);
      expect(changes, [true, false]);

      ime.setSuppressed(a, true);
      ime.setSuppressed(b, true);
      ime.releaseAll();
      ime.releaseAll();
      expect(ime.suppressed, isFalse);
      expect(changes, [true, false, true, false]);
    },
  );

  testWidgets('moving focus between canvases does not toggle the IME', (
    tester,
  ) async {
    final first = _focus(), second = _focus();
    await tester.pumpWidget(
      MaterialApp(
        home: Row(
          children: [
            Expanded(child: _surface(first)),
            Expanded(child: _surface(second, viewer: 2)),
          ],
        ),
      ),
    );
    for (final focus in [first, second, first]) {
      focus.requestFocus();
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      expect(changes, [true]);
    }
    first.unfocus();
    await tester.pump();
    expect(changes, [true, false]);
  });

  testWidgets('wall selection can change one frame after preview focus', (
    tester,
  ) async {
    final first = _focus(), second = _focus();
    var selected = 1;
    var canControlFirst = true;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, update) {
            return Row(
              children: [
                for (final (viewer, focus) in [(1, first), (2, second)])
                  Expanded(
                    child: _surface(
                      focus,
                      viewer: viewer,
                      canInput:
                          viewer == selected &&
                          (viewer == 2 || canControlFirst),
                      select: () => update(() => selected = viewer),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
    first.requestFocus();
    await tester.pump();
    expect(changes, [true]);
    await tester.tap(find.byType(Texture).last);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(second.hasFocus, isTrue);
    expect(selected, 2);
    expect(changes, [true]);
    canControlFirst = false;
    await tester.tap(find.byType(Texture).first);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(first.hasFocus, isTrue);
    expect(selected, 1);
    expect(changes, [true, false]);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(changes, [true, false]);
  });

  testWidgets('input permission, local mode and focus replacement resync IME', (
    tester,
  ) async {
    final first = _focus(), second = _focus();
    Future<void> show(
      FocusNode focus, {
      bool canInput = true,
      bool suppress = true,
    }) => tester.pumpWidget(
      MaterialApp(
        home: _surface(focus, canInput: canInput, suppress: suppress),
      ),
    );

    await show(first);
    expect(changes, isEmpty);
    first.requestFocus();
    await tester.pump();
    expect(changes, [true]);
    await show(first, canInput: false);
    expect(first.hasFocus, isTrue);
    expect(changes, [true, false]);
    await show(first);
    await show(first, suppress: false);
    expect(changes, [true, false, true, false]);
    await show(first);
    await show(second);
    expect(changes, [true, false, true, false, true, false]);
    second.requestFocus();
    await tester.pump();
    expect(ime.suppressed, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(ime.suppressed, isFalse);
    expect(changes, [true, false, true, false, true, false, true, false]);
  });

  testWidgets('background surfaces wait for resume and release on inactivity', (
    tester,
  ) async {
    final focus = _focus();
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    addTearDown(() => lifecycle(AppLifecycleState.resumed));
    lifecycle(AppLifecycleState.inactive);
    await tester.pumpWidget(MaterialApp(home: _surface(focus)));
    focus.requestFocus();
    await tester.pump();
    expect(changes, isEmpty);
    lifecycle(AppLifecycleState.resumed);
    await tester.pump();
    expect(changes, [true]);

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]) {
      lifecycle(state);
      await tester.idle();
      expect(ime.suppressed, isFalse, reason: state.name);
      lifecycle(AppLifecycleState.resumed);
      await tester.pump();
      expect(ime.suppressed, isTrue, reason: state.name);
    }
    expect(changes, [
      true,
      for (var i = 0; i < 4; i++) ...[false, true],
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'a local field owns its text while the remote client is unfocused',
    (tester) async {
      final focus = _focus();
      final sent = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const TextField(),
                Expanded(
                  child: _surface(
                    focus,
                    mode: RemoteImeMode.local,
                    commit: (text) async => sent.add(text),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final canvas = find.byType(Texture);
      await tester.tap(canvas);
      await tester.pumpAndSettle();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'ni',
          composing: TextRange(start: 0, end: 2),
        ),
      );
      await tester.pump();
      expect(find.byType(NdGlassChip), findsOneWidget);
      final field = find.byType(TextField);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.enterText(field, '只在本机搜索');
      await tester.pumpAndSettle();
      expect(find.byType(NdGlassChip), findsNothing);
      expect(sent, isEmpty);
      await tester.tap(canvas);
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      expect(tester.testTextInput.editingState?['text'], '');
      tester.testTextInput.enterText('只发给远端');
      await tester.pump();
      expect(sent, ['只发给远端']);
      expect(find.text('只在本机搜索'), findsOneWidget);
      expect(changes, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('Windows restores IME for local fields and a text dialog', (
    tester,
  ) async {
    ime.resetForTesting();
    final messenger = tester.binding.defaultBinaryMessenger;
    final methods = <String>[];
    messenger.setMockMethodCallHandler(_window, (call) async {
      methods.add(call.method);
      changes.add(call.arguments as bool);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
    final focus = _focus();
    final keys = <(int, bool)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              const TextField(),
              Expanded(child: _surface(focus, keys: keys)),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byType(Texture));
    await tester.pump();
    expect(changes, [true]);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    final usage = PhysicalKeyboardKey.keyA.usbHidUsage;
    expect(keys, [(usage, true), (usage, false)]);

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(changes, [true, false]);
    await tester.enterText(find.byType(TextField), '本机搜索');
    await tester.pumpAndSettle();
    expect(find.text('本机搜索'), findsOneWidget);

    await tester.tap(find.byType(Texture));
    await tester.pumpAndSettle();
    expect(focus.hasFocus, isTrue);
    expect(changes, [true, false, true]);
    final closed = showDialog<void>(
      context: tester.element(find.byType(RemoteSurface)),
      builder: (_) => const AlertDialog(content: TextField(autofocus: true)),
    );
    await tester.pumpAndSettle();
    expect(changes, [true, false, true, false]);
    final dialog = find.byType(AlertDialog);
    final field = find.descendant(of: dialog, matching: find.byType(TextField));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'zhong',
        composing: TextRange(start: 0, end: 5),
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<EditableText>(
            find.descendant(of: dialog, matching: find.byType(EditableText)),
          )
          .controller
          .value
          .composing,
      const TextRange(start: 0, end: 5),
    );
    await tester.enterText(field, '本机输入中文');
    expect(find.text('本机输入中文'), findsOneWidget);
    expect(keys, hasLength(2));
    Navigator.pop(tester.element(dialog));
    await tester.pumpAndSettle();
    await closed;
    expect(focus.hasFocus, isTrue);
    expect(changes.last, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(changes, [true, false, true, false, true, false]);
    expect(methods, everyElement('setRemoteImeSuppressed'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('old Windows runners and channel errors do not break input', (
    tester,
  ) async {
    ime.resetForTesting();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_window, (call) async {
      changes.add(call.arguments as bool);
      if (call.arguments == true) throw MissingPluginException();
      throw PlatformException(code: 'closing');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
    final owner = Object();
    ime.setSuppressed(owner, true);
    await tester.idle();
    ime.setSuppressed(owner, false);
    await tester.idle();
    expect(changes, [true, false]);
    expect(ime.suppressed, isFalse);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'other platforms never call the Windows IME channel',
    (tester) async {
      ime.resetForTesting();
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_window, (call) async {
        changes.add(call.arguments as bool);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_window, null));
      ime.setSuppressed(Object(), true);
      ime.releaseAll();
      await tester.idle();
      expect(changes, isEmpty);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
  );
}

Future<List<String>> _startLocalInput(WidgetTester tester) async {
  final focus = _focus();
  final sent = <String>[];
  await tester.pumpWidget(
    MaterialApp(
      home: _surface(
        focus,
        mode: RemoteImeMode.local,
        commit: (text) async => sent.add(text),
      ),
    ),
  );
  focus.requestFocus();
  await tester.pump();
  tester.testTextInput.log.clear();
  return sent;
}

Iterable<MethodCall> _clears(TestTextInput input) =>
    input.log.where((event) => event.method == 'TextInput.setEditingState');

FocusNode _focus() {
  final focus = FocusNode();
  addTearDown(focus.dispose);
  return focus;
}

RemoteSurface _surface(
  FocusNode focus, {
  int viewer = 1,
  RemoteImeMode mode = RemoteImeMode.remote,
  Future<void> Function(String)? commit,
  bool canInput = true,
  bool suppress = true,
  VoidCallback? select,
  VoidCallback? onRelease,
  List<(int, bool)>? keys,
  void Function(int, bool)? onKey,
}) => RemoteSurface(
  viewer: viewer,
  texture: viewer,
  focus: focus,
  frameWidth: 800,
  frameHeight: 600,
  generation: 1,
  canInput: canInput,
  imeMode: mode,
  onCommitText: commit == null ? null : (text, _) => commit(text),
  suppressLocalIme: suppress,
  onSelectPreview: select,
  onOpenPreview: select == null ? null : () {},
  send:
      (viewer, action, {generation = 0, x = 0, y = 0, code = 0, down = false}) {
        if (action == DesktopAction.key) {
          keys?.add((code, down));
          onKey?.call(code, down);
        }
        if (action == DesktopAction.release) onRelease?.call();
        return true;
      },
);
