import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/transport_engine.dart';
import 'package:twinsill_desktop/connection/window_connection.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/lan/session_deck_screen.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/session/cascading_menu.dart';
import 'package:twinsill_desktop/session/session_control_bar.dart';
import 'package:twinsill_desktop/session/session_controller.dart';
import 'package:twinsill_desktop/session/virtual_display.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/components/nd_popover.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/ui/window_title_bar.dart';

import '../test_support/session_menu_fixture.dart';

const _channel = MethodChannel('dev.nexdesk/session_window');
const _caption = MethodChannel('dev.nexdesk/window');
const _codec = StandardMethodCodec();
const _tabModifiers = [
  [LogicalKeyboardKey.controlLeft],
  [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft],
];
const _deckPlatforms = TargetPlatformVariant({
  TargetPlatform.windows,
  TargetPlatform.macOS,
});
final _bar = find.byKey(const ValueKey('session-deck-bar'));

LogicalKeyboardKey get _commandKey =>
    defaultTargetPlatform == TargetPlatform.macOS
    ? LogicalKeyboardKey.metaLeft
    : LogicalKeyboardKey.controlLeft;

SessionWindowLaunch _launch(
  int id, {
  WorkspacePreferences preferences = const WorkspacePreferences(),
  bool fromWall = true,
  bool saved = false,
  bool controlPaused = false,
  RemoteImeMode? imeModeOverride,
}) => SessionWindowLaunch(
  viewer: id,
  address: '${123456780 + id}',
  displayName: '设备 $id',
  port: 0,
  origin: 'https://example.test',
  settings: const DesktopSettings(),
  saved: saved,
  fromWall: fromWall,
  controlPaused: controlPaused,
  imeModeOverride: imeModeOverride,
  preferences: preferences,
);

Future<void> _command(WidgetTester tester, String method, [Object? args]) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _channel.name,
      _codec.encodeMethodCall(MethodCall(method, args)),
      (reply) => _codec.decodeEnvelope(reply!),
    );

Future<void> _open(
  WidgetTester tester,
  _DeckDesktop native,
  List<MethodCall> calls, {
  Size size = const Size(1060, 680),
  Brightness brightness = Brightness.light,
  SessionWindowLaunch? initial,
  FutureOr<bool> Function(MethodCall)? reply,
}) async {
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, (call) async {
    calls.add(call);
    if (call.method == 'open') {
      final request = call.arguments as Map;
      if (request['multiTab'] != false) {
        await _command(tester, 'addTab', request['launch']);
      }
    }
    return reply?.call(call) ?? true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: nexdeskTheme(brightness),
      home: SessionDeckScreen(native: native, initial: initial ?? _launch(7)),
    ),
  );
  await _poll(tester);
}

Future<void> _poll(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 110));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

int _visibleViewer(WidgetTester tester) =>
    tester.widget<RemoteSurface>(find.byType(RemoteSurface)).viewer;

Finder _tab(int id) => find.byKey(ValueKey('session-deck-tab-$id'));

Finder _tabLabel(int id) => find.descendant(
  of: _tab(id),
  matching: find.byWidgetPredicate(
    (widget) => widget is Text && widget.data == '设备 $id',
  ),
);

Future<void> _chord(
  WidgetTester tester,
  List<LogicalKeyboardKey> modifiers,
  LogicalKeyboardKey key,
) async {
  for (final modifier in modifiers) {
    await tester.sendKeyDownEvent(modifier);
  }
  await tester.sendKeyEvent(key);
  for (final modifier in modifiers.reversed) {
    await tester.sendKeyUpEvent(modifier);
  }
  await tester.pumpAndSettle();
}

Future<void> _expectForwardedChord(
  WidgetTester tester,
  _DeckDesktop native,
  int viewer,
  List<LogicalKeyboardKey> modifiers,
  LogicalKeyboardKey key,
) async {
  native.actions.clear();
  await _chord(tester, modifiers, key);
  expect(_visibleViewer(tester), viewer);
  expect(find.text('关闭远控标签？'), findsNothing);
  expect(native.preview.stopped, isEmpty);
  expect(
    native.actions
        .where((event) => event.action == DesktopAction.key)
        .map((event) => (event.viewer, event.down)),
    [
      ...List.filled(modifiers.length + 1, (viewer, true)),
      ...List.filled(modifiers.length + 1, (viewer, false)),
    ],
  );
}

Future<void> _rightClick(WidgetTester tester, int id) async {
  await tester.tap(
    _tabLabel(id),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pumpAndSettle();
}

class _SlowDeck extends _DeckDesktop {
  final gate = Completer<void>();
  bool pending = false;
  @override
  Future<Object?> local(Map<String, Object?> req) async {
    if (req['operation'] == 'recent') {
      pending = true;
      await gate.future;
    }
    return super.local(req);
  }
}

class _RevisionDesktop extends MenuDesktopFixture {
  int? revision = 1;
  int reads = 0;

  @override
  int? infoRevision(int viewer) => revision;

  @override
  DesktopInfo inspect(int viewer) {
    reads++;
    return super.inspect(viewer);
  }
}

void main() {
  testWidgets(
    'virtual display request respects the pixel budget on large and odd windows',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 4;
      for (final size in [
        const Size(8192, 8192),
        const Size(8193, 4321),
        const Size(1001, 701),
        const Size(12000, 640),
      ]) {
        tester.view.physicalSize = size;
        final spec = virtualDisplaySpec(tester.view);
        final width = spec['width'] as int;
        final height = spec['height'] as int;
        expect(width * height, lessThanOrEqualTo(8192 * 4320));
        expect(width.isEven && height.isEven, isTrue);
        expect(width, inInclusiveRange(640, 8192));
        expect(height, inInclusiveRange(640, 8192));
        expect(spec['scale_percent'], 300);
      }
    },
  );

  testWidgets(
    'virtual display follows the connection, not a change of controlling view',
    (tester) async {
      final native = MenuDesktopFixture()
        ..info = const DesktopInfo(
          canInput: true,
          virtualDisplaySupported: true,
        );
      final session = SessionController(native, byId: false)..attach(7);
      session.refresh(autoVirtualDisplay: false);
      session.refresh(autoVirtualDisplay: true);
      expect(native.collaboration.virtualRequests, isEmpty);
      session.attach(7, connectedAt: DateTime.now());
      session.refresh(autoVirtualDisplay: true);
      expect(native.collaboration.virtualRequests, isEmpty);
      session.attach(8);
      native.collaboration.grant = 0;
      session.refresh(autoVirtualDisplay: true);
      expect(native.collaboration.virtualRequests, isEmpty);
      native.collaboration.grant = CollaborationCapability.display.bit;
      session.refresh(autoVirtualDisplay: true);
      session.refresh(autoVirtualDisplay: true);
      expect(native.collaboration.virtualRequests, hasLength(1));
      session.clear();
    },
  );

  testWidgets('an unseen reconnect resets virtual startup exactly once', (
    tester,
  ) async {
    final native = MenuDesktopFixture();
    DesktopInfo picture(int attempt) => DesktopInfo(
      canInput: true,
      virtualDisplaySupported: true,
      generation: 1,
      connectionAttempt: attempt,
    );
    final previous = DateTime.fromMillisecondsSinceEpoch(4242);
    native.info = picture(2);
    final session = SessionController(native, byId: false)
      ..attach(
        7,
        connectedAt: previous,
        connectionAttempt: 1,
        virtualStartup: VirtualStartup.active,
      );
    // The connection changed after the snapshot but before the first poll.
    expect(session.refresh(autoVirtualDisplay: true).reconnecting, isTrue);
    expect(session.connectedAt, isNot(previous));
    await tester.pump();
    expect(native.collaboration.virtualRequests, hasLength(1));
    expect(session.refresh(autoVirtualDisplay: true).reconnecting, isFalse);
    // A suspended wall may miss status 11 and see two ready pictures.
    native.info = picture(3);
    final change = session.refresh(autoVirtualDisplay: true);
    expect(change.reconnecting, isTrue);
    expect(change.releaseInput, isTrue);
    await tester.pump();
    expect(session.refresh(autoVirtualDisplay: true).reconnecting, isFalse);
    expect(native.collaboration.virtualRequests, hasLength(2));
    session.attach(
      7,
      connectedAt: previous,
      connectionAttempt: 3,
      virtualStartup: VirtualStartup.active,
    );
    expect(session.refresh(autoVirtualDisplay: true).reconnecting, isFalse);
    expect(session.connectedAt, previous);
    expect(native.collaboration.virtualRequests, hasLength(2));
    session.clear();
  });

  testWidgets('hidden tile checks the newly connected display before startup', (
    tester,
  ) async {
    final native = _RevisionDesktop()
      ..info = const DesktopInfo(
        generation: 1,
        connectionAttempt: 1,
        virtualDisplayActive: 'virtual',
      );
    final session = SessionController(native, byId: false)..attach(7);
    session.refresh(autoVirtualDisplay: true);
    expect(session.virtualStartup, VirtualStartup.active);
    final picture = native.preview.state;
    native.preview.state = const PreviewState(status: 11);
    session.refresh(details: false, autoVirtualDisplay: true);
    native.preview.state = picture;
    native.info = const DesktopInfo(
      generation: 1,
      connectionAttempt: 2,
      canInput: true,
      virtualDisplaySupported: true,
    );
    native.revision = 2;
    session.refresh(details: false, autoVirtualDisplay: true);
    await tester.pump();
    session.refresh(details: false, autoVirtualDisplay: true);
    session.refresh(autoVirtualDisplay: true);
    expect(native.collaboration.virtualRequests, hasLength(1));
    expect(native.reads, 2);
    session.clear();
  });

  test(
    'viewer snapshots follow revisions and fall back for older libraries',
    () {
      final native = _RevisionDesktop();
      final session = SessionController(native, byId: false)..attach(1);
      session.refresh();
      session.refresh();
      expect(native.reads, 1);
      native.revision = 2;
      session.refresh();
      expect(native.reads, 2);
      session.attach(2);
      session.refresh();
      expect(native.reads, 3);
      native.revision = null;
      session.refresh();
      session.refresh();
      expect(native.reads, 5);
      session.clear();
    },
  );

  for (final password in [false, true]) {
    for (final scenario in ['unchanged', 'resume', 'newTab']) {
      testWidgets(
        'local ${password ? "password" : "search"} stays focused on $scenario',
        (tester) async {
          final native = _DeckDesktop();
          await _open(tester, native, []);
          await _tap(tester, find.byTooltip('快速连接新设备'));
          if (password) await _tap(tester, find.text('通过 ID / IP 添加 →'));
          final field = find
              .byWidgetPredicate(
                (w) => w is EditableText && w.obscureText == password,
              )
              .first;
          await _tap(tester, field);
          final local = tester.widget<EditableText>(field).focusNode;
          expect(local.hasPrimaryFocus, isTrue);
          if (scenario == 'resume') {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            await tester.pumpAndSettle();
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
            await tester.pumpAndSettle();
          } else if (scenario == 'newTab') {
            await _command(tester, 'addTab', _launch(8).encode());
            await _poll(tester);
          }
          final canvas = tester.widget<RemoteSurface>(
            find.byType(RemoteSurface),
          );
          native.actions.clear();
          await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
          await tester.pump();
          expect(local.hasPrimaryFocus, isTrue);
          expect(canvas.canInput, isFalse);
          expect(canvas.focus.hasFocus, isFalse);
          expect(
            native.actions.where((a) => a.action == DesktopAction.key),
            isEmpty,
          );
          await _tap(tester, find.text('取消'));
          expect(
            tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
            isTrue,
          );
          await tester.pumpWidget(const SizedBox.shrink());
        },
        variant: _deckPlatforms,
      );
    }
  }

  testWidgets('delayed history while closing', (tester) async {
    final native = _SlowDeck();
    await _open(tester, native, []);
    await _tap(tester, find.byTooltip('快速连接新设备'));
    expect(native.pending, isTrue);
    final closing = _command(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    expect(find.text('关闭远控窗口？'), findsOneWidget);
    native.gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('从近期设备新建标签'), findsNothing);
    expect(find.text('继续会话').hitTestable(), findsOneWidget);
    await _tap(tester, find.text('继续会话'));
    await _tap(tester, find.byTooltip('快速连接新设备'));
    expect(find.text('从近期设备新建标签'), findsOneWidget);
    await _tap(tester, find.text('取消'));
    await closing;
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('late addTab during close all', (tester) async {
    final native = _DeckDesktop();
    await _open(tester, native, []);
    final closing = _command(tester, 'requestCloseWindow');
    await tester.pumpAndSettle();
    expect(find.text('关闭远控窗口？'), findsOneWidget);
    await _command(tester, 'addTab', _launch(8).encode());
    await _poll(tester);
    await _tap(tester, find.text('关闭全部标签'));
    expect(native.preview.stopped, isEmpty);
    expect(find.text('将关闭此窗口中的 2 个标签。屏幕墙中的连接会保留。'), findsOneWidget);
    await _tap(tester, find.text('关闭全部标签'));
    await closing;
    expect(native.preview.stopped, [7, 8]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('open picker receives new tab that matches choice', (
    tester,
  ) async {
    final native = _DeckDesktop();
    final calls = <MethodCall>[];
    await _open(tester, native, calls);
    await _tap(tester, find.byTooltip('快速连接新设备'));
    expect(find.text('从近期设备新建标签'), findsOneWidget);
    bool canSubmit() =>
        tester
            .widget<NdButton>(find.widgetWithText(NdButton, '打开远控标签'))
            .onPressed !=
        null;
    await _tap(tester, find.text('新设备').first);
    expect(canSubmit(), isTrue);
    await _command(
      tester,
      'addTab',
      const SessionWindowLaunch(
        viewer: 10,
        address: '192.168.1.10',
        port: 53980,
        origin: null,
        settings: DesktopSettings(),
        saved: true,
      ).encode(),
    );
    await _poll(tester);
    expect(find.text('标签已开'), findsNWidgets(2));
    expect(canSubmit(), isFalse);
    final closing = _command(tester, 'requestCloseTab', 10);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('关闭标签'));
    await closing;
    await tester.pumpAndSettle();
    expect(find.text('标签已开'), findsOneWidget);
    expect(canSubmit(), isFalse);
    await _tap(tester, find.text('新设备').first);
    expect(canSubmit(), isTrue);
    await _tap(tester, find.text('取消'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'a delayed password preference read cannot undo a newer broadcast',
    () async {
      final native = _LivePrefsDeck();
      final policy = WindowPasswordPolicy(native, true);
      final read = Completer<bool>();
      native.pending = read.future;
      final refresh = policy.refresh();
      policy.update(false);
      read.complete(true);
      await refresh;
      expect(policy.value, isFalse);
      native.pending = null;
      await policy.refresh();
      expect(policy.value, isTrue);
      native.pending = Future.error(StateError('unavailable'));
      await policy.refresh();
      expect(policy.value, isFalse);
      policy.dispose();
    },
  );

  testWidgets(
    'an open stored password prompt switches to manual input and can opt in again',
    (tester) async {
      final native = _LivePrefsDeck();
      await _open(tester, native, [], initial: _launch(7, saved: true));
      await _reconnect(tester, native);
      expect(find.text('使用已保存的密码'), findsOneWidget);
      native.save = false;
      await _command(tester, 'savePasswords', false);
      await tester.pumpAndSettle();
      expect(find.text('使用已保存的密码'), findsNothing);
      expect(find.text('记住密码'), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('connection-password')),
        'Ab12Cd',
      );
      native.save = true;
      await _command(tester, 'savePasswords', true);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<NdCheckbox>(find.widgetWithText(NdCheckbox, '记住密码'))
            .value,
        isFalse,
      );
      await _tap(tester, find.text('记住密码'));
      await _tap(tester, find.text('确认连接'));
      expect(native.requested.single.stored, isFalse);
      expect(native.requested.single.remember, isTrue);
      expect(native.requested.single.code, 'Ab12Cd');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a missed password broadcast cannot reuse a saved secret on reconnect',
    (tester) async {
      final native = _LivePrefsDeck();
      await _open(tester, native, [], initial: _launch(7, saved: true));
      await _reconnect(tester, native);
      expect(find.text('使用已保存的密码'), findsOneWidget);
      native.save = false;
      await _tap(tester, find.text('确认连接'));
      expect(native.requested, isEmpty);
      expect(find.text('已关闭保存密码，请重新连接并手动输入密码。'), findsOneWidget);
      await _tap(tester, find.text('重新连接'));
      expect(find.text('使用已保存的密码'), findsNothing);
      await _confirmPassword(tester);
      expect(native.requested.single.stored, isFalse);
      expect(native.requested.single.remember, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'open deck reads the current password preference for add and reconnect',
    (tester) async {
      final native = _LivePrefsDeck();
      await _open(tester, native, []);
      native.save = false;
      await _tap(tester, find.byTooltip('快速连接新设备'));
      await _tap(tester, find.text('通过 ID / IP 添加 →'));
      final remember = tester.widget<NdCheckbox>(
        find.widgetWithText(NdCheckbox, '记住密码'),
      );
      expect(remember.value, isFalse);
      expect(remember.onChanged, isNull);
      await _tap(tester, find.text('取消'));
      await _reconnect(tester, native);
      expect(find.text('记住密码'), findsNothing);
      await _confirmPassword(tester);
      expect(native.requested.single.remember, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('reconnect rechecks the password preference after the dialog', (
    tester,
  ) async {
    final native = _LivePrefsDeck();
    await _open(tester, native, []);
    await _reconnect(tester, native);
    await _tap(tester, find.text('记住密码'));
    native.save = false;
    await _confirmPassword(tester);
    expect(native.requested.single.remember, isFalse);
    expect(native.requested.single.code, 'Ab12Cd');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a connection prompt dismisses the tab menu and releases the active viewer',
    (tester) async {
      final native = _DeckDesktop();
      await _open(tester, native, []);
      await _rightClick(tester, 7);
      expect(find.text('复制被控信息'), findsOneWidget);
      native.actions.clear();
      final pending = _command(tester, 'connectionPrompt', {
        'target': '工作站',
        'fingerprint': '01-02',
      });
      await tester.pumpAndSettle();
      expect(find.text('核对设备指纹'), findsOneWidget);
      expect(find.text('复制被控信息'), findsNothing);
      expect(
        native.actions.any(
          (a) => a.viewer == 7 && a.action == DesktopAction.release,
        ),
        isTrue,
      );
      await _tap(tester, find.text('取消'));
      await pending;
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      '${brightness.name} deck tabs attach to the strip and show keyboard focus',
      (tester) async {
        final focusManager = FocusManager.instance;
        final strategy = focusManager.highlightStrategy;
        focusManager.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() => focusManager.highlightStrategy = strategy);
        await _open(tester, _DeckDesktop(), [], brightness: brightness);
        for (final id in [8, 9]) {
          await _command(tester, 'addTab', _launch(id).encode());
        }
        await _poll(tester);

        final p = tester.element(_bar).nd;
        const stripKey = ValueKey('session-deck-tab-strip');
        expect(
          tester.widget<ColoredBox>(find.byKey(stripKey)).color,
          p.fileTabStrip,
        );
        expect(tester.getSize(_bar).height, 38);
        expect(tester.getRect(_tab(9)).bottom, tester.getRect(_bar).bottom);
        expect(
          tester.getRect(_tab(8)).bottom,
          tester.getRect(_bar).bottom - NdSpace.xs,
        );
        expect(
          find.byKey(const ValueKey('session-deck-separator-7')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('session-deck-separator-8')),
          findsNothing,
        );

        final frame = find.descendant(
          of: _tab(9),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is DecoratedBox &&
                widget.decoration is BoxDecoration &&
                (widget.decoration as BoxDecoration).color == p.borderStrong,
          ),
        );
        BoxDecoration decoration() =>
            tester.widget<DecoratedBox>(frame).decoration as BoxDecoration;
        expect(
          decoration().borderRadius,
          const BorderRadius.vertical(top: Radius.circular(NdRadius.md)),
        );
        final focus = tester
            .widget<Focus>(
              find.descendant(of: _tab(9), matching: find.byType(Focus)).first,
            )
            .focusNode!;
        focus.requestFocus();
        await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        expect(decoration().boxShadow, [p.keyboardFocusShadow(true)]);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('window open carries its mode and tab captions update in place', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    await _open(
      tester,
      _DeckDesktop(),
      calls,
      initial: _launch(
        7,
        preferences: const WorkspacePreferences({
          WorkspacePreferences.tabShowDeviceCodeKey: true,
        }),
      ),
    );
    final code = find.descendant(
      of: _tab(7),
      matching: find.text('123 456 787'),
    );
    expect(code, findsOneWidget);
    expect(find.byTooltip('设备 7 · 123 456 787'), findsOneWidget);
    expect(_tabLabel(7), findsNothing);
    await _command(tester, 'tabShowDeviceCode', false);
    await tester.pump();
    expect(code, findsNothing);
    expect(_tabLabel(7), findsOneWidget);

    expect(
      await SessionWindow.open(_launch(8), '设备 8', multiTab: false),
      isTrue,
    );
    expect((calls.last.arguments as Map)['multiTab'], isFalse);
    await _poll(tester);
    expect(_tab(8), findsNothing);
    expect(_visibleViewer(tester), 7);
    expect(await SessionWindow.open(_launch(9), '设备 9'), isTrue);
    expect((calls.last.arguments as Map)['multiTab'], isTrue);
    await _poll(tester);
    expect(_tabLabel(9), findsOneWidget);
    expect(_visibleViewer(tester), 9);
  });

  testWidgets(
    'add and select tabs pause only the old viewer and release input',
    (tester) async {
      final native = _DeckDesktop();
      final calls = <MethodCall>[];
      await _open(tester, native, calls);
      expect(calls.first.method, 'deckReady');
      expect(_visibleViewer(tester), 7);
      expect(find.byType(SessionControlBar), findsNothing);
      expect(find.byTooltip('独立窗口悬浮控制菜单'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      expect(
        native.actions.where((a) => a.action == DesktopAction.key).last.viewer,
        7,
      );
      native.actions.clear();
      expect(await SessionWindow.open(_launch(8), '设备 8'), isTrue);
      await _poll(tester);
      expect(
        native.actions.any(
          (a) => a.viewer == 7 && a.action == DesktopAction.release,
        ),
        isTrue,
      );
      expect(_visibleViewer(tester), 8);
      expect(native.preview.visibility, [(7, true), (7, false), (8, true)]);
      expect(native.preview.stopped, isEmpty);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      expect(
        native.actions.where((a) => a.action == DesktopAction.key),
        isEmpty,
      );

      expect(await SessionWindow.open(_launch(9), '设备 9'), isTrue);
      await _poll(tester);
      expect(find.byType(SessionDeckScreen), findsOneWidget);
      expect(_visibleViewer(tester), 9);
      await _tap(tester, _tabLabel(7));
      await _poll(tester);
      expect(_visibleViewer(tester), 7);
      expect(native.preview.visibility.sublist(3), [
        (8, false),
        (9, true),
        (9, false),
        (7, true),
      ]);
      expect(native.preview.attached, [7, 8, 9]);
      await _tap(tester, find.byTooltip('快速连接新设备'));
      await tester.pumpAndSettle();
      expect(find.text('从近期设备新建标签'), findsOneWidget);
      expect(find.text('标签已开'), findsOneWidget);
      expect(calls.where((call) => call.method == 'quickConnect'), isEmpty);
      await tester.tap(find.text('新设备'));
      await tester.pump();
      await tester.tap(find.text('打开远控标签'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'quickConnect');
      expect(calls.last.arguments, [
        7,
        {
          'recent': true,
          'address': '192.168.1.10',
          'port': 53980,
          'origin': null,
        },
      ]);
    },
  );

  testWidgets(
    'tab diagnostics and privacy panels open below their own anchors',
    (tester) async {
      await _open(tester, _DeckDesktop(), []);
      for (final (tooltip, key) in [
        ('网络诊断', 'session-diagnostics-card'),
        ('隐私与安全', 'session-security-popover'),
      ]) {
        final trigger = find.byTooltip(tooltip);
        final bounds = tester.getRect(trigger);
        await _tap(tester, trigger);
        final surface = find.ancestor(
          of: find.byKey(ValueKey(key)),
          matching: find.byType(NdPopoverSurface),
        );
        final panel = tester.getRect(surface);
        expect(panel.left, closeTo(bounds.left, .01));
        expect(panel.top, inInclusiveRange(bounds.bottom, bounds.bottom + 16));
        expect(panel.right, lessThanOrEqualTo(1060));
        await _tap(tester, trigger);
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'gaining control preserves an explicit pause and applies the default lock once',
    (tester) async {
      final native = _DeckDesktop()..canInput = false;
      await _open(
        tester,
        native,
        [],
        initial: _launch(
          7,
          controlPaused: true,
          preferences: const WorkspacePreferences({
            WorkspacePreferences.lockRemoteOnDisconnectKey: true,
          }),
        ),
      );
      final surface = find.byType(RemoteSurface);
      expect(tester.widget<RemoteSurface>(surface).canInput, isFalse);
      expect(native.collaboration.lockRequests, isEmpty);
      native.canInput = true;
      await _poll(tester);
      expect(tester.widget<RemoteSurface>(surface).canInput, isFalse);
      await _tap(tester, find.byTooltip('隐私与安全'));
      await _tap(tester, find.text('恢复操作'));
      expect(tester.widget<RemoteSurface>(surface).canInput, isTrue);
      expect(native.collaboration.lockRequests, [(7, true, true)]);
      await _tap(
        tester,
        find.byKey(const ValueKey('session-lock-on-disconnect')),
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(native.collaboration.lockRequests, [
        (7, true, true),
        (7, false, false),
      ]);
      expect(native.collaboration.lockOnDisconnect[7], isFalse);
      await _tap(tester, find.byTooltip('隐私与安全'));
      await _tap(tester, find.byTooltip('独立窗口悬浮控制菜单'));
      await _tap(tester, find.text('安全'));
      final lockItem = find.widgetWithText(NdMenuItem, '远控结束后自动锁定被控屏幕');
      expect(tester.widget<NdMenuItem>(lockItem).toggle, isFalse);
      await _tap(tester, lockItem);
      expect(native.collaboration.lockRequests.last, (7, true, false));
      await _tap(tester, find.byTooltip('独立窗口悬浮控制菜单'));
      await _tap(tester, find.byTooltip('隐私与安全'));
      expect(
        tester
            .widget<NdSwitch>(
              find.byKey(const ValueKey('session-lock-on-disconnect')),
            )
            .value,
        isTrue,
      );
    },
  );

  testWidgets(
    'expanded diagnostics scroll only when they exceed the viewport',
    (tester) async {
      await _open(tester, _DeckDesktop(), [], size: const Size(1280, 900));
      await _tap(tester, find.byTooltip('网络诊断'));
      await _tap(tester, find.text('展开'));

      final details = find.byKey(const ValueKey('session-diagnostics-details'));
      final scrollable = find.descendant(
        of: details,
        matching: find.byType(Scrollable),
      );
      final card = find.ancestor(
        of: details,
        matching: find.byType(NdPopoverSurface),
      );
      final version = find.descendant(of: details, matching: find.text('邻窗版本'));
      ScrollPosition position() =>
          tester.state<ScrollableState>(scrollable).position;

      expect(position().maxScrollExtent, 0);
      expect(tester.getSize(details).height, greaterThan(460));
      expect(
        tester.getRect(version).bottom,
        lessThanOrEqualTo(tester.getRect(details).bottom),
      );

      await tester.binding.setSurfaceSize(const Size(1060, 520));
      await tester.pumpAndSettle();
      final viewport = tester.getRect(details);
      expect(tester.getRect(card).bottom, lessThanOrEqualTo(520));
      expect(tester.getRect(version).bottom, greaterThan(viewport.bottom));
      final extent = position().maxScrollExtent;
      expect(extent, greaterThan(0));

      await tester.drag(details, Offset(0, -extent - 32));
      await tester.pumpAndSettle();
      expect(position().pixels, greaterThan(0));
      expect(tester.getRect(version).top, greaterThanOrEqualTo(viewport.top));
      expect(
        tester.getRect(version).bottom,
        lessThanOrEqualTo(viewport.bottom),
      );
      expect(tester.getRect(card).bottom, lessThanOrEqualTo(520));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pinned diagnostic follows the active tab and mute is per viewer',
    (tester) async {
      final native = _DeckDesktop();
      await _open(tester, native, []);
      expect(find.text('22ms'), findsOneWidget);
      await _tap(tester, find.text('22ms'));
      expect(find.text('22 ms'), findsOneWidget);
      await _tap(tester, find.text('展开'));
      for (final label in [
        '连接详情',
        '画面呈现',
        '编码模式',
        '采集方式',
        'HDR',
        '分辨率&缩放',
        '系统性能',
        'CPU',
        'GPU',
        '内存',
        '主被控系统',
        '邻窗版本',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.text('DXGI Desktop Duplication'), findsOneWidget);
      expect(find.text('8.0 GB (本地) /\n15.9 GB (远端)'), findsOneWidget);
      expect(
        tester.getCenter(find.text('收起')).dy,
        closeTo(tester.getCenter(find.text('网络延时')).dy, .01),
      );
      await _tap(tester, find.text('收起'));
      expect(find.text('连接详情'), findsNothing);
      await _tap(tester, find.byTooltip('固定网络诊断'));
      await _command(tester, 'addTab', _launch(8).encode());
      await _poll(tester);
      expect(find.byTooltip('取消固定'), findsOneWidget);
      expect(find.text('22 ms'), findsNothing);
      expect(find.text('64ms'), findsOneWidget);
      expect(find.text('64 ms'), findsOneWidget);
      expect(find.text('TURN 中继 · WebRTC'), findsOneWidget);

      await _tap(tester, find.byTooltip('隐私与安全'));
      expect(find.text('DTLS / SRTP 已加密'), findsOneWidget);
      await _tap(tester, find.byTooltip('静音远端声音'));
      expect(native.collaboration.volumes, {7: 45, 8: 0});
      await _tap(tester, find.byTooltip('恢复远端声音'));
      expect(native.collaboration.volumes, {7: 45, 8: 25});
      expect(find.byTooltip('取消固定'), findsOneWidget);
    },
  );

  for (final readOnly in [false, true]) {
    testWidgets(
      'cycles and closes tabs ${readOnly ? 'in read-only mode' : 'with forwarding disabled'}',
      (tester) async {
        final native = _DeckDesktop();
        SessionWindowLaunch launch(int id) => _launch(
          id,
          preferences: WorkspacePreferences({'forward_shortcuts': readOnly}),
          controlPaused: readOnly,
        );
        await _open(tester, native, [], initial: launch(7));
        for (final id in [8, 9]) {
          await _command(tester, 'addTab', launch(id).encode());
          await _poll(tester);
        }
        final surface = tester.widget<RemoteSurface>(
          find.byType(RemoteSurface),
        );
        expect(surface.focus.hasFocus, isTrue);
        expect(surface.canInput, !readOnly);
        expect(surface.forwardShortcuts, readOnly);

        await _chord(tester, _tabModifiers.first, LogicalKeyboardKey.tab);
        expect(_visibleViewer(tester), 7);
        await _chord(tester, _tabModifiers.last, LogicalKeyboardKey.tab);
        expect(_visibleViewer(tester), 9);
        await _chord(tester, [_commandKey], LogicalKeyboardKey.keyW);
        expect(find.text('关闭远控标签？'), findsOneWidget);
        expect(native.preview.stopped, isEmpty);
        await _chord(tester, _tabModifiers.first, LogicalKeyboardKey.tab);
        expect(_visibleViewer(tester), 9);
        await _tap(tester, find.text('继续会话'));

        await _tap(tester, find.byType(RemoteSurface));
        await _chord(tester, [_commandKey], LogicalKeyboardKey.digit2);
        expect(_visibleViewer(tester), 8);
        await _chord(tester, [_commandKey], LogicalKeyboardKey.keyW);
        await _tap(tester, find.text('关闭标签'));
        expect(native.preview.stopped, [8]);
        expect(_visibleViewer(tester), 9);
      },
      variant: _deckPlatforms,
    );
  }

  testWidgets('a single tab leaves both cycling chords to the remote surface', (
    tester,
  ) async {
    final native = _DeckDesktop();
    await _open(
      tester,
      native,
      [],
      initial: _launch(
        7,
        preferences: const WorkspacePreferences({'forward_shortcuts': false}),
      ),
    );
    for (final modifiers in _tabModifiers) {
      await _expectForwardedChord(
        tester,
        native,
        7,
        modifiers,
        LogicalKeyboardKey.tab,
      );
    }
  }, variant: _deckPlatforms);

  testWidgets(
    'forwards cycling and closing while the remote surface has focus',
    (tester) async {
      final native = _DeckDesktop();
      await _open(tester, native, []);
      await _command(tester, 'addTab', _launch(8).encode());
      await _poll(tester);
      for (final modifiers in _tabModifiers) {
        await _expectForwardedChord(
          tester,
          native,
          8,
          modifiers,
          LogicalKeyboardKey.tab,
        );
      }
      await _expectForwardedChord(tester, native, 8, [
        _commandKey,
      ], LogicalKeyboardKey.keyW);

      await _tap(tester, _tabLabel(8));
      await _chord(tester, _tabModifiers.first, LogicalKeyboardKey.tab);
      expect(_visibleViewer(tester), 7);
      await _tap(tester, _tabLabel(7));
      await _chord(tester, [_commandKey], LogicalKeyboardKey.keyW);
      expect(find.text('关闭远控标签？'), findsOneWidget);
      expect(native.preview.stopped, isEmpty);
      await _tap(tester, find.text('继续会话'));
    },
    variant: _deckPlatforms,
  );

  testWidgets(
    'number shortcuts respect remote keyboard forwarding and configured local shortcuts',
    (tester) async {
      final native = _DeckDesktop();
      final remapped = const WorkspacePreferences().withShortcut(
        SessionShortcut.fullscreen,
        SessionHotkey(LogicalKeyboardKey.digit2.keyId, 1),
      );
      await _open(
        tester,
        native,
        [],
        initial: _launch(7, preferences: remapped),
      );
      await _command(tester, 'addTab', _launch(8).encode());
      await _poll(tester);
      native.actions.clear();
      await _chord(tester, [
        LogicalKeyboardKey.controlLeft,
      ], LogicalKeyboardKey.digit1);
      expect(_visibleViewer(tester), 8);
      expect(
        native.actions
            .where((event) => event.action == DesktopAction.key)
            .map((event) => (event.viewer, event.down)),
        [(8, true), (8, true), (8, false), (8, false)],
      );

      await _tap(tester, _tabLabel(8));
      await _chord(tester, [
        LogicalKeyboardKey.controlLeft,
      ], LogicalKeyboardKey.digit1);
      expect(_visibleViewer(tester), 7);
      await _chord(tester, [
        LogicalKeyboardKey.controlLeft,
      ], LogicalKeyboardKey.digit2);
      expect(native.preview.fullscreen, [true]);
      expect(_visibleViewer(tester), 7);

      await _command(
        tester,
        'addTab',
        _launch(
          9,
          preferences: const WorkspacePreferences({'forward_shortcuts': false}),
        ).encode(),
      );
      await _poll(tester);
      await _chord(tester, [
        LogicalKeyboardKey.controlLeft,
      ], LogicalKeyboardKey.digit2);
      expect(_visibleViewer(tester), 8);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'pinning from a tab menu keeps both the active and pinned tabs alive',
    (tester) async {
      final native = _DeckDesktop();
      final calls = <MethodCall>[];
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _open(tester, native, calls);
      await _command(tester, 'addTab', _launch(8).encode());
      await _command(tester, 'addTab', _launch(9, fromWall: false).encode());
      await _poll(tester);

      await _rightClick(tester, 9);
      expect(find.text('在屏幕墙中显示'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await _rightClick(tester, 8);
      expect(find.text('在屏幕墙中显示'), findsOneWidget);
      await _tap(tester, find.text('复制被控信息'));
      expect(copied, contains('123 *** 788'));
      expect(_visibleViewer(tester), 9);

      await _rightClick(tester, 8);
      await _tap(tester, find.text('在屏幕墙中显示'));
      expect(calls.last.method, 'pinToWall');
      expect(calls.last.arguments, 8);
      expect(native.preview.detached, isEmpty);
      expect(native.preview.stopped, isEmpty);
      expect(_visibleViewer(tester), 9);

      await _rightClick(tester, 7);
      await _tap(tester, find.text('关闭其他标签'));
      expect(find.text('关闭其他标签？'), findsOneWidget);
      await _tap(tester, find.text('关闭其他标签'));
      expect(native.preview.stopped, [8, 9]);
      expect(_visibleViewer(tester), 7);
      await _rightClick(tester, 7);
      expect(
        tester
            .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '关闭其他标签'))
            .onPressed,
        isNull,
      );
      await _tap(tester, find.text('在屏幕墙中显示'));
      expect(calls.last.method, 'pinToWall');
      expect(calls.last.arguments, 7);
      expect(_visibleViewer(tester), 7);
      expect(native.preview.detached, [8, 9]);
      expect(native.preview.stopped, [8, 9]);
    },
  );

  testWidgets(
    'overflow scrolls by wheel, reveals selection, and reserves caption and drag space',
    (tester) async {
      final native = _DeckDesktop();
      await _open(tester, native, [], size: const Size(600, 500));
      for (var id = 8; id <= 18; id++) {
        await _command(tester, 'addTab', _launch(id).encode());
      }
      await _poll(tester);
      final strip = find.byKey(const ValueKey('session-deck-tabs-scroll'));
      final right = tester.getRect(strip).right;
      expect(tester.getRect(_tab(18)).right, lessThanOrEqualTo(right + .01));
      expect(find.byTooltip('快速连接新设备').hitTestable(), findsOneWidget);
      expect(find.byTooltip('关闭窗口').hitTestable(), findsOneWidget);
      expect(
        tester.getSize(find.byKey(const ValueKey('window-drag-region'))).width,
        greaterThanOrEqualTo(48),
      );
      final controller = tester
          .widget<SingleChildScrollView>(strip)
          .controller!;
      final end = controller.offset;
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: tester.getCenter(strip),
          scrollDelta: const Offset(0, -220),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 55));
      expect(controller.offset, inExclusiveRange(end - 220, end));
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(end - 220, 1));
      await _command(tester, 'selectTab', 7);
      await tester.pumpAndSettle();
      expect(_tabLabel(7).hitTestable(), findsOneWidget);
      expect(find.byTooltip('快速连接新设备').hitTestable(), findsOneWidget);
      expect(find.byTooltip('关闭窗口').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'fullscreen reveals tabs after a dwell and passes clicks through the edge',
    (tester) async {
      final native = _DeckDesktop();
      const topBar = WorkspacePreferences({
        WorkspacePreferences.sessionWindowChromeKey: 'top_bar',
      });
      await _open(
        tester,
        native,
        [],
        size: const Size(960, 540),
        initial: _launch(7, preferences: topBar),
      );
      await _command(
        tester,
        'addTab',
        _launch(8, preferences: topBar).encode(),
      );
      await _poll(tester);
      expect(find.byType(SessionControlBar), findsNothing);
      expect(find.byTooltip('独立窗口悬浮控制菜单'), findsOneWidget);
      expect(tester.getRect(find.byType(RemoteSurface)).top, 38);
      await _command(tester, 'fullscreenChanged', true);
      await tester.pumpAndSettle();
      expect(_bar, findsNothing);
      expect(find.byType(SessionControlBar), findsNothing);
      expect(find.byTooltip('独立窗口悬浮控制菜单'), findsOneWidget);
      expect(
        tester.getRect(find.byType(RemoteSurface)),
        const Rect.fromLTWH(0, 0, 960, 540),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(480, 100));
      await mouse.moveTo(const Offset(480, 2));
      native.actions.clear();
      await mouse.down(const Offset(480, 2));
      await mouse.up();
      expect(
        native.actions
            .where((event) => event.action == DesktopAction.button)
            .map((event) => event.down),
        [true, false],
      );

      await tester.pump(const Duration(milliseconds: 199));
      expect(_bar, findsNothing);
      await mouse.moveTo(const Offset(480, 50));
      await tester.pumpAndSettle();
      expect(_bar, findsNothing);
      await mouse.moveTo(const Offset(480, 2));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(_bar.hitTestable(), findsOneWidget);
      expect(tester.getRect(find.byType(RemoteSurface)).top, 0);
      expect(find.byTooltip('退出全屏').hitTestable(), findsOneWidget);
      final first = tester.getCenter(_tabLabel(7));
      await mouse.moveTo(first);
      await mouse.down(first);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(_visibleViewer(tester), 7);
      expect(find.byType(SessionControlBar), findsNothing);

      await mouse.moveTo(const Offset(480, 42));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(_bar, findsNothing);
      await mouse.moveTo(const Offset(480, 2));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      await mouse.moveTo(tester.getCenter(find.byTooltip('退出全屏')));
      await mouse.down(tester.getCenter(find.byTooltip('退出全屏')));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(native.preview.fullscreen, [false]);
      expect(_bar.hitTestable(), findsOneWidget);
      expect(find.byType(SessionControlBar), findsNothing);
      expect(find.byTooltip('独立窗口悬浮控制菜单'), findsOneWidget);
      expect(tester.getRect(find.byType(RemoteSurface)).top, 38);
      await mouse.removePointer();
    },
  );

  testWidgets('minimizing a tab only withdraws its own texture vote', (
    tester,
  ) async {
    const channel = MethodChannel('dev.nexdesk/m1_texture');
    final messenger = tester.binding.defaultBinaryMessenger;
    final visible = <int, bool>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'setSubscriptionVisible') return null;
      visible[call.arguments['textureId']] = call.arguments['visible'];
      return true;
    });
    final native = _DeckDesktop();
    final deck = native.preview.votes = TextureVisibility(channel);
    final wall = TextureVisibility(channel);
    wall.attach(7, 502);
    await _open(tester, native, []);
    deck.attach(7, 301);
    await _poll(tester);
    expect(visible, {502: true, 301: true});
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(visible, {502: true, 301: false});
    // A rendering fallback must keep the replacement hidden.
    deck.attach(7, 303);
    await tester.pump();
    expect(visible[303], isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    wall.setVisible(7, false);
    await tester.pump();
    expect(visible[303], isTrue);
    expect(visible[502], isFalse);
    deck.detach(7);
    deck.setVisible(7, false);
    await tester.pump();
    expect(visible[303], isTrue);
  });

  for (final outcome in ['accepted', 'rejected', 'pending']) {
    testWidgets('pin to wall keeps the tab usable and closable when $outcome', (
      tester,
    ) async {
      final native = _DeckDesktop();
      final calls = <MethodCall>[];
      final reply = Completer<bool>();
      await _open(
        tester,
        native,
        calls,
        reply: (call) {
          if (call.method != 'pinToWall') return true;
          if (outcome == 'pending') return reply.future;
          if (outcome == 'accepted') native.preview.retain(7);
          return outcome == 'accepted';
        },
      );
      await _poll(tester);
      await _tap(tester, find.byTooltip('独立窗口悬浮控制菜单'));
      await _tap(tester, find.text('在屏幕墙中显示'));
      expect(calls.singleWhere((c) => c.method == 'pinToWall').arguments, 7);
      expect(native.preview.detached, isEmpty);
      expect(native.preview.attached, [7]);
      expect(_visibleViewer(tester), 7);
      final close = _command(tester, 'requestCloseTab', 7);
      await tester.pumpAndSettle();
      await _tap(tester, find.text('关闭标签'));
      await close;
      expect(native.preview.detached, [7]);
      expect(native.preview.released, [7]);
      expect(native.preview.stopped, outcome == 'accepted' ? <int>[] : [7]);
      expect(calls.last.method, 'tabClosed');
      expect(_tab(7), findsNothing);
      reply.complete(false);
      await tester.pump();
    });
  }

  testWidgets('reconnect moves the same tab, pin and close to the new viewer', (
    tester,
  ) async {
    final native = _LivePrefsDeck()..nextViewer = 8;
    final calls = <MethodCall>[];
    await _open(tester, native, calls);
    await _reconnect(tester, native);
    await _confirmPassword(tester);
    await _poll(tester);
    expect(calls.singleWhere((c) => c.method == 'replaceViewer').arguments, [
      7,
      8,
    ]);
    expect(calls.where((c) => c.method == 'viewerEnded'), isEmpty);
    expect(_tab(7), findsNothing);
    expect(_tab(8), findsOneWidget);
    expect(_visibleViewer(tester), 8);
    expect(native.preview.attached, [7, 8]);
    expect(native.preview.released, [7]);
    await _command(tester, 'removeTab', 7);
    await _tap(tester, find.byTooltip('独立窗口悬浮控制菜单'));
    await _tap(tester, find.text('在屏幕墙中显示'));
    expect(calls.singleWhere((c) => c.method == 'pinToWall').arguments, 8);
    native.preview.retain(8);
    await _command(tester, 'removeTab', 8);
    await tester.pumpAndSettle();
    expect(SessionTabReturn.decode(calls.last.arguments)?.viewer, 8);
    expect(calls.last.method, 'tabClosed');
    expect(_tab(8), findsNothing);
    expect(native.preview.released, [7, 8]);
    expect(native.preview.detached, [7, 8]);
    expect(native.preview.refs[8], 1);
  });

  testWidgets('closing during viewer registration waits for the new route', (
    tester,
  ) async {
    final native = _LivePrefsDeck()..nextViewer = 8;
    final registered = Completer<bool>();
    final calls = <MethodCall>[];
    await _open(
      tester,
      native,
      calls,
      reply: (call) =>
          call.method == 'replaceViewer' ? registered.future : true,
    );
    await _reconnect(tester, native);
    await _confirmPassword(tester);
    final closing = _command(tester, 'removeTab', 7);
    await tester.pump();
    expect(calls.where((c) => c.method == 'tabClosed'), isEmpty);
    registered.complete(true);
    await tester.pumpAndSettle();
    await closing;
    final closed = calls.singleWhere((c) => c.method == 'tabClosed');
    expect(SessionTabReturn.decode(closed.arguments)?.viewer, 8);
    expect(native.preview.released, [7, 8]);
    expect(native.preview.refs[8], 0);
    expect(_tab(7), findsNothing);
    expect(_tab(8), findsNothing);
  });

  testWidgets(
    'a legacy runner keeps the old route and releases a rejected reconnect',
    (tester) async {
      final native = _LivePrefsDeck()..nextViewer = 8;
      final calls = <MethodCall>[];
      await _open(
        tester,
        native,
        calls,
        reply: (call) => call.method != 'replaceViewer',
      );
      await _reconnect(tester, native);
      await _confirmPassword(tester);
      expect(native.preview.released, [7, 8]);
      expect(native.preview.attached, [7]);
      expect(_tab(7), findsOneWidget);
      expect(find.textContaining('当前窗口无法更新会话'), findsOneWidget);
      await _command(tester, 'removeTab', 7);
      await tester.pumpAndSettle();
      expect(SessionTabReturn.decode(calls.last.arguments)?.viewer, 7);
      expect(native.preview.released, [7, 8]);
    },
  );

  testWidgets('ending remote control explicitly disconnects a shared viewer', (
    tester,
  ) async {
    final native = _DeckDesktop();
    final calls = <MethodCall>[];
    await _open(tester, native, calls);
    await _poll(tester);
    native.preview.retain(7);
    await _tap(tester, find.byTooltip('独立窗口悬浮控制菜单'));
    await _tap(tester, find.text('结束远控'));
    await _tap(tester, find.text('断开连接'));
    expect(native.preview.forced, [7]);
    expect(native.preview.released, isEmpty);
    expect(native.preview.refs[7], 0);
    expect(native.preview.detached, [7]);
    expect(calls.singleWhere((c) => c.method == 'viewerEnded').arguments, 7);
    expect(calls.last.method, 'tabClosed');
    expect(_tab(7), findsNothing);
  });

  testWidgets('closing a queued tab before its first frame releases its view', (
    tester,
  ) async {
    final native = _DeckDesktop();
    final calls = <MethodCall>[];
    await _open(tester, native, calls);
    native.preview.retain(8);
    await _command(tester, 'addTab', _launch(8).encode());
    await _command(tester, 'requestCloseTab', 8);
    await tester.pumpAndSettle();
    expect(native.preview.released, [8]);
    expect(native.preview.refs[8], 1);
    expect(native.preview.attached, [7]);
    expect(_visibleViewer(tester), 7);
  });

  testWidgets(
    'a forced removal only closes its own tab without another prompt',
    (tester) async {
      final native = _DeckDesktop();
      final calls = <MethodCall>[];
      await _open(tester, native, calls);
      await _command(tester, 'addTab', _launch(8).encode());
      await _poll(tester);
      native.preview.forceDisconnect(7);
      await _command(tester, 'removeTab', 7);
      await tester.pumpAndSettle();
      expect(_tab(7), findsNothing);
      expect(_visibleViewer(tester), 8);
      expect(native.preview.stopped, [7]);
      expect(native.preview.detached, [7]);
    },
  );

  testWidgets(
    'close tab leaves other viewers alive and close window confirms all',
    (tester) async {
      final native = _DeckDesktop();
      final calls = <MethodCall>[];
      await _open(tester, native, calls);
      await _command(tester, 'addTab', _launch(8).encode());
      await _poll(tester);
      final closeOne = _command(tester, 'requestCloseTab', 7);
      await tester.pumpAndSettle();
      expect(find.text('关闭 设备 7 的远控标签。若屏幕墙仍在监看，连接会保留。'), findsOneWidget);
      await _tap(tester, find.text('关闭标签'));
      await closeOne;
      expect(native.preview.stopped, [7]);
      expect(_visibleViewer(tester), 8);

      await _command(tester, 'addTab', _launch(9).encode());
      await _poll(tester);
      final cancel = _command(tester, 'requestCloseWindow');
      await tester.pumpAndSettle();
      final blocked = _command(tester, 'connectionPrompt', {
        'target': '工作站',
        'fingerprint': '01-02',
      });
      await tester.pumpAndSettle();
      expect(find.text('核对设备指纹'), findsNothing);
      await blocked;
      await _tap(tester, find.text('继续会话'));
      await cancel;
      expect(native.preview.stopped, [7]);
      expect(find.byKey(const ValueKey('session-deck-tab-8')), findsOneWidget);
      final closeWindow = _command(tester, 'requestCloseWindow');
      await tester.pumpAndSettle();
      expect(find.text('将关闭此窗口中的 2 个标签。屏幕墙中的连接会保留。'), findsOneWidget);
      await _tap(tester, find.text('关闭全部标签'));
      await closeWindow;
      expect(native.preview.stopped, [7, 8, 9]);
      expect(
        calls
            .where((call) => call.method == 'tabClosed')
            .map((call) => call.arguments),
        [7, 8, 9],
      );
      expect(find.byType(RemoteSurface), findsNothing);
    },
  );

  testWidgets(
    'the 38px deck title strip shares platform controls and hides in fullscreen',
    (tester) async {
      final captionCalls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_caption, (call) async {
        captionCalls.add(call.method);
        return false;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_caption, null));
      final native = _DeckDesktop();
      await _open(tester, native, [], size: const Size(650, 500));
      for (final id in [8, 9]) {
        await _command(tester, 'addTab', _launch(id).encode());
        await _poll(tester);
      }
      expect(tester.getSize(_bar).height, 38);
      expect(find.byTooltip('快速连接新设备').hitTestable(), findsOneWidget);
      if (defaultTargetPlatform == TargetPlatform.windows) {
        expect(find.byType(WindowCaptionButtons), findsOneWidget);
        await _tap(tester, find.byTooltip('最大化'));
        expect(captionCalls, contains('toggleMaximize'));
        expect(find.byTooltip('关闭窗口').hitTestable(), findsOneWidget);
      } else {
        expect(find.byType(WindowCaptionButtons), findsNothing);
        expect(
          tester
              .getSize(
                find.byKey(const ValueKey('session-deck-traffic-lights')),
              )
              .width,
          76,
        );
      }
      expect(
        tester.getRect(find.byKey(const ValueKey('session-deck-tab-9'))).right,
        lessThan(650),
      );
      await _command(tester, 'fullscreenChanged', true);
      await tester.pumpAndSettle();
      expect(_bar, findsNothing);
      expect(_visibleViewer(tester), 9);
      await _command(tester, 'fullscreenChanged', false);
      await tester.pumpAndSettle();
      expect(_bar, findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
    }),
  );
}

Future<void> _reconnect(WidgetTester tester, _LivePrefsDeck native) async {
  native.preview.state = const PreviewState(status: 3);
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pumpAndSettle();
  await _tap(tester, find.text('重新连接'));
}

Future<void> _confirmPassword(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const ValueKey('connection-password')),
    'Ab12Cd',
  );
  await tester.pumpAndSettle();
  await _tap(tester, find.text('确认连接'));
}

class _LivePrefsDeck extends _DeckDesktop {
  int nextViewer = 0;
  bool save = true;
  Future<bool>? pending;
  final requested = <ConnectionPassword>[];

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] == 'workspace_preferences') {
      return {'save_passwords': await pending ?? save};
    }
    return super.local(request);
  }

  @override
  int connectTarget(
    String address,
    int port,
    String? origin,
    ConnectionPassword password, {
    bool forceRelay = false,
    TransportEnginePreference? transportEngine,
    bool videoEnabled = true,
    List<(String, int?)> delivery = const [],
  }) {
    requested.add(password);
    if (nextViewer != 0) {
      preview.state = const PreviewState(status: 2, width: 1920, height: 1080);
    }
    return nextViewer;
  }
}

class _DeckDesktop extends MenuDesktopFixture {
  @override
  bool get supportsDirectory => true;

  @override
  Future<Object?> local(Map<String, Object?> request) async =>
      switch (request['operation']) {
        'recent' => const [
          {
            'address': '192.168.1.10',
            'port': 53980,
            'label': '新设备',
            'endpoint': '192.168.1.10:53980',
            'remembered': true,
          },
        ],
        'directory_recent' => const [
          {
            'device': '123456787',
            'origin': 'https://example.test',
            'label': '设备 7',
            'remembered': true,
          },
        ],
        _ => super.local(request),
      };
  _DeckDesktop()
    : super(
        control: true,
        preview: _DeckPreview(),
        collaboration: _DeckCollaboration(),
      );

  bool canInput = true;

  @override
  _DeckPreview get preview => super.preview as _DeckPreview;
  @override
  _DeckCollaboration get collaboration =>
      super.collaboration as _DeckCollaboration;

  @override
  DesktopInfo inspect(int viewer) => DesktopInfo(
    canInput: canInput,
    sessionSecuritySupported: true,
    lockOnDisconnect: collaboration.lockOnDisconnect[viewer],
    generation: 1,
    selected: 'first',
    displays: const [DisplayChoice('first', '显示器 1')],
    route: viewer == 7 ? 'direct' : 'relay',
    rttMs: viewer == 7 ? 22 : 64,
    transportEngine: viewer == 7 ? 'native-udp-v1' : 'webrtc',
    decodeFps: 30,
  );
}

class _DeckPreview extends MenuPreviewFixture {
  final visibility = <(int, bool)>[];
  TextureVisibility? votes;
  @override
  void setVideoVisible(int viewer, bool visible) {
    visibility.add((viewer, visible));
    votes?.setVisible(viewer, visible);
  }
}

class _DeckCollaboration extends MenuCollaborationFixture {
  _DeckCollaboration() : super(systemDetails: true);

  final volumes = {7: 45, 8: 25};

  @override
  ToolbarState toolbarState(int viewer) =>
      (grant: CollaborationCapability.audio.bit, volume: volumes[viewer] ?? 0);

  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    if (request case {'operation': 'volume', 'level': final int level}) {
      volumes[viewer] = level;
    }
    return const {};
  }
}
