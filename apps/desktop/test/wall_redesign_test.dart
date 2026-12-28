import 'dart:async';
import 'dart:io' show InternetAddress;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/connection/transport_engine.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/physical_display_mode.dart';
import 'package:twinsill_desktop/lan/media_diagnostics.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';
import 'package:twinsill_desktop/lan/session_screen.dart';
import 'package:twinsill_desktop/lan/session_status.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/main.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';
import 'package:twinsill_desktop/session/cascading_menu.dart';
import 'package:twinsill_desktop/session/session_control_bar.dart';
import 'package:twinsill_desktop/session/session_display_controller.dart';
import 'package:twinsill_desktop/session/session_display_menu.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/window_title_bar.dart';
import 'package:twinsill_desktop/ui/workspace_sidebar.dart';

import '../test_support/session_menu_fixture.dart';

import 'package:twinsill_desktop/wall/column_picker_popover.dart';
import 'package:twinsill_desktop/wall/focus_session_view.dart';
import 'package:twinsill_desktop/wall/screen_tile.dart';
import 'package:twinsill_desktop/wall/wall_controller.dart';
import 'package:twinsill_desktop/wall/wall_page.dart';
import 'package:twinsill_desktop/wall/wall_session.dart';

void main() {
  for (final (size, scale, brightness, rows) in const [
    (Size(720, 440), 1.0, Brightness.light, 1),
    (Size(280, 440), 1.5, Brightness.dark, 2),
  ]) {
    testWidgets('wall column options stay single-line at ${size.width}px', (
      tester,
    ) async {
      final wall = WallController(MenuDesktopFixture(), onEnded: (_) {});
      addTearDown(wall.dispose);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(brightness),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topRight,
              child: ColumnPickerPopover(wall: wall, compact: true),
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('自动列数'));
      await tester.pumpAndSettle();
      Finder option(int count) => find.byKey(ValueKey('wall-column-$count'));
      final automatic = option(0);
      final autoBounds = tester.getRect(automatic);
      expect(tester.widget<NdButton>(automatic).active, isTrue);
      expect(
        autoBounds.width,
        greaterThan(2 * tester.getSize(option(2)).width),
      );
      final rowTops = <double>{};
      for (final count in [0, 2, 3, 4, 5, 6, 7, 8]) {
        final button = option(count);
        final bounds = tester.getRect(button);
        final label = find.descendant(of: button, matching: find.byType(Text));
        expect(tester.widget<Text>(label).maxLines, 1);
        expect(
          tester.renderObject<RenderParagraph>(label).didExceedMaxLines,
          isFalse,
        );
        expect(bounds.height, closeTo(autoBounds.height, .01));
        expect(bounds.left, greaterThanOrEqualTo(NdSpace.sm));
        expect(bounds.right, lessThanOrEqualTo(size.width - NdSpace.sm));
        if (count != 0) {
          expect(bounds.top, greaterThan(autoBounds.bottom));
          rowTops.add(bounds.top);
        }
      }
      expect(rowTops.length, rows);
      await tester.tap(option(8));
      await tester.pumpAndSettle();
      expect(wall.columns, 8);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('wall actions stay reachable at narrow widths with larger text', (
    tester,
  ) async {
    final wall = WallController(MenuDesktopFixture(), onEnded: (_) {})
      ..show(true);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    try {
      wall.add(_launch(1, label: '测试工作站'));
      for (final width in [380.0, 412.0]) {
        await tester.binding.setSurfaceSize(Size(width, 620));
        await tester.pumpWidget(
          MaterialApp(
            theme: nexdeskTheme(Brightness.light),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(1.5)),
              child: child!,
            ),
            home: Scaffold(
              body: WallPage(wall: wall, onConnect: (_) {}),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final actions = find.byTooltip('屏幕墙操作');
        expect(actions.hitTestable(), findsOneWidget);
        await tester.tap(actions);
        await tester.pumpAndSettle();
        expect(find.text('添加设备').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      wall.dispose();
    }
  });

  for (final opensWindow in [true, false]) {
    testWidgets(
      'assistance ${opensWindow ? 'opens a deck tab in place' : 'falls back to wall focus'}',
      (tester) async {
        final native = _ConnectionDesktop();
        final calls = _recordWindowCalls(tester, opensWindow: opensWindow);
        await _mountShell(
          tester,
          const Size(1160, 740),
          desktop: native,
          validator: _ConnectValidator(),
        );
        await tester.tap(find.text('局域网直连'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('assist-ip')),
          '192.168.1.7',
        );
        await tester.enterText(
          find.byKey(const ValueKey('assist-password')),
          'Ab12Cd',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('assist-connect')));
        await tester.pump();
        expect(find.text('正在寻找设备…'), findsOneWidget);
        await tester.pumpAndSettle();

        expect(native.attempts, [('192.168.1.7', true)]);
        final opened = calls.singleWhere((call) => call.method == 'open');
        expect(opened.arguments['multiTab'], isTrue);
        final launch = SessionWindowLaunch.decode(
          opened.arguments['launch'] as String,
        );
        expect(launch.fromWall, isFalse);
        expect(launch.controlPaused, isFalse);
        final sidebar = tester.widget<WorkspaceSidebar>(
          find.byType(WorkspaceSidebar),
        );
        if (opensWindow) {
          expect(sidebar.destination, WorkspaceDestination.assist);
          expect(sidebar.sessions, 0);
          expect(
            find.byKey(const ValueKey('assist-local-card')),
            findsOneWidget,
          );
          expect(find.byType(FocusSessionView), findsNothing);
          await tester.tap(find.byKey(const ValueKey('workspace-nav-wall')));
          await tester.pumpAndSettle();
          expect(find.text('已开 0'), findsOneWidget);
          expect(find.byType(ScreenTile), findsNothing);
          expect(find.text('从近期连接添加'), findsOneWidget);
        } else {
          expect(sidebar.destination, WorkspaceDestination.wall);
          expect(sidebar.sessions, 1);
          expect(
            tester
                .widget<FocusSessionView>(find.byType(FocusSessionView))
                .session
                .viewer,
            launch.viewer,
          );
        }
        expect(native.preview.stopped, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'a view-only deck tab can also be monitored on the embedded wall',
    (tester) async {
      final native = _ConnectionDesktop(saved: [_savedDevice(7, '观察工作站')])
        ..info = const DesktopInfo(canInput: false);
      final calls = _recordWindowCalls(tester);
      await _mountShell(
        tester,
        const Size(1160, 740),
        desktop: native,
        validator: _ConnectValidator(),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdTappable, '观察工作站'));
      await tester.pumpAndSettle();
      expect(find.text('仅观看'), findsNothing);
      await tester.tap(find.widgetWithText(NdButton, '更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅观看'));
      await tester.pumpAndSettle();

      expect(native.attempts, [('192.168.1.7', false)]);
      final opened = calls.singleWhere((call) => call.method == 'open');
      final launch = SessionWindowLaunch.decode(
        opened.arguments['launch'] as String,
      );
      // A view-only grant has no input permission to pause locally.
      expect(launch.controlPaused, isFalse);
      expect(launch.fromWall, isFalse);
      expect(find.text('会话中'), findsNWidgets(2));
      expect(find.text('仅观看'), findsNothing);
      expect(find.widgetWithText(NdButton, '加入屏幕墙'), findsOneWidget);
      await tester.tap(find.widgetWithText(NdButton, '返回会话'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<WorkspaceSidebar>(find.byType(WorkspaceSidebar))
            .destination,
        WorkspaceDestination.devices,
      );
      expect(native.attempts, hasLength(1));
      expect(
        calls
            .where((call) => call.method == 'focus')
            .map((call) => call.arguments),
        [launch.viewer],
      );

      await _notifyWindow(tester, 'pinToWall', launch.viewer);
      await tester.pumpAndSettle();
      final wall = tester.widget<WallPage>(find.byType(WallPage)).wall;
      expect(wall.wallCount, 1);
      expect(wall.tiles.single.inDeck, isTrue);
      expect(wall.tiles.single.canControl, isFalse);
      expect(native.preview.refs[launch.viewer], 2);
      expect(native.attempts, hasLength(1));
      expect(wall.focused, isNull);
      expect(native.preview.stopped, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a file connection shows its own progress message', (
    tester,
  ) async {
    final native = _ConnectionDesktop(
      saved: [_savedDevice(7, '文件工作站')],
      wait: const {'192.168.1.7'},
    );
    await _mountShell(
      tester,
      const Size(1160, 740),
      desktop: native,
      validator: _ConnectValidator(),
    );
    await tester.tap(find.byKey(const ValueKey('workspace-nav-devices')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(NdTappable, '文件工作站'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(NdButton, '文件传输'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('正在寻找设备…'), findsOneWidget);
    await tester.tap(find.widgetWithText(NdButton, '取消'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a shared tile focuses its tab and stays live after the tab closes',
    (tester) async {
      final native = _WallShellDesktop();
      final calls = _recordWindowCalls(tester);
      final wall = await _openWallShell(
        tester,
        const Size(1160, 720),
        desktop: native,
      );
      final inside = wall.add(_launch(1, label: '墙内设备'))!;
      final outside = wall.add(_launch(2, label: '独立设备'))!;
      await tester.pump(const Duration(milliseconds: 250));
      expect(await wall.popOut(outside), isTrue);
      await tester.pumpAndSettle();

      final sidebar = find.byType(WorkspaceSidebar);
      expect(tester.widget<WorkspaceSidebar>(sidebar).sessions, 2);
      expect(find.text('已开 2'), findsOneWidget);
      expect(find.text('独立窗控制中'), findsOneWidget);
      expect(wall.tiles, [inside, outside]);
      expect(outside.canControl, isFalse);
      expect(outside.volume, 0);
      expect(native.preview.refs[2], 2);
      await tester.tap(find.byType(ScreenTile).last);
      await tester.pump(kDoubleTapTimeout);
      await tester.pumpAndSettle();
      expect(calls.last.method, 'focus');
      expect(calls.last.arguments, 2);

      expect(native.preview.release(2), isFalse);
      await _notifyWindow(tester, 'closed', 2);
      await tester.pumpAndSettle();
      expect(wall.tiles, [inside, outside]);
      expect(wall.deckSessions, isEmpty);
      expect(outside.controlPaused, isTrue);
      expect(find.text('独立窗控制中'), findsNothing);
      expect(native.preview.stopped, isEmpty);
      await wall.disconnect(outside);
      expect(native.preview.stopped, [2]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'batch adds saved devices in selection order despite failure and cancellation',
    (tester) async {
      final native = _ConnectionDesktop(
        saved: [
          _savedDevice(6, '最后一台'),
          _savedDevice(5, '先成功工作站'),
          _savedDevice(3, '连接失败工作站'),
          _savedDevice(4, '等待取消工作站'),
        ],
        fail: {'192.168.1.3'},
        wait: {'192.168.1.4'},
      );
      final calls = _recordWindowCalls(tester);
      await _mountShell(
        tester,
        const Size(1160, 740),
        desktop: native,
        validator: _ConnectValidator(),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-wall')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NdButton, '从近期连接添加'));
      await tester.pumpAndSettle();
      expect(find.text('待添加 0 / 4'), findsOneWidget);
      for (final label in ['连接失败工作站', '等待取消工作站', '先成功工作站', '最后一台']) {
        await tester.tap(find.text(label));
        await tester.pump();
      }
      await tester.tap(find.widgetWithText(NdButton, '加入屏幕墙 (4)'));
      await tester.pumpAndSettle();
      expect(native.attempts.map((attempt) => attempt.$1), ['192.168.1.3']);
      expect(find.text('连接失败'), findsOneWidget);
      await tester.tap(find.widgetWithText(NdButton, '关闭'));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
      expect(native.attempts.map((attempt) => attempt.$1), [
        '192.168.1.3',
        '192.168.1.4',
      ]);
      expect(find.text('正在加入屏幕墙…'), findsOneWidget);
      await tester.tap(find.widgetWithText(NdButton, '取消'));
      await tester.pumpAndSettle();

      expect(native.attempts.map((attempt) => attempt.$1), [
        '192.168.1.3',
        '192.168.1.4',
        '192.168.1.5',
        '192.168.1.6',
      ]);
      final wall = tester.widget<WallPage>(find.byType(WallPage)).wall;
      expect(wall.tiles.map((session) => session.label), ['先成功工作站', '最后一台']);
      expect(wall.focused, isNull);
      expect(find.text('已开 2'), findsOneWidget);
      expect(calls.where((call) => call.method == 'open'), isEmpty);

      await tester.tap(find.byTooltip('添加设备'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从近期连接添加'));
      await tester.pumpAndSettle();
      expect(find.text('已在屏幕墙'), findsNWidgets(2));
      expect(
        tester
            .widget<NdCheckbox>(
              find.byWidgetPredicate(
                (w) => w is NdCheckbox && w.label == '先成功工作站',
              ),
            )
            .onChanged,
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final opensWindow in [true, false]) {
    testWidgets(
      'wall thumbnail double click ${opensWindow ? 'opens a deck tab' : 'focuses the tile on fallback'}',
      (tester) async {
        final calls = _recordWindowCalls(tester, opensWindow: opensWindow);
        final wall = await _openWallShell(tester, const Size(1160, 720));
        final session = wall.add(_launch(1))!;
        wall.add(_launch(2));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pumpAndSettle();
        final first = find.byWidgetPredicate(
          (widget) => widget is ScreenTile && widget.session == session,
        );
        final surface = find.descendant(
          of: first,
          matching: find.byType(RemoteSurface),
        );
        await tester.tap(surface);
        await tester.pump(kDoubleTapTimeout);
        expect(wall.selected, session);
        expect(wall.focused, isNull);
        expect(calls, isEmpty);

        await tester.tap(surface);
        await tester.pump(kDoubleTapMinTime + const Duration(milliseconds: 10));
        await tester.tap(surface);
        await tester.pumpAndSettle();
        final opened = calls.single;
        expect(opened.method, 'open');
        expect(
          SessionWindowLaunch.decode(opened.arguments['launch'] as String)
              .fromWall,
          isTrue,
        );
        expect(session.inDeck, opensWindow);
        expect(wall.focused, opensWindow ? isNull : session);
        expect(wall.wallCount, 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final deckFirst in [true, false]) {
    testWidgets(
      'shared views keep one viewer when deck closes first: $deckFirst',
      (tester) async {
        final native = MenuDesktopFixture(control: true);
        final wall = WallController(native, onEnded: (_) {});
        addTearDown(wall.dispose);
        final calls = _recordWindowCalls(tester);
        final session = wall.add(_launch(7))!;
        wall.show(true);
        wall.tileVisibility(session, Object(), true);
        await tester.pump();
        final texture = session.texture;
        expect(texture, isNotNull);
        expect(session.canControl, isTrue);
        expect(await wall.popOut(session), isTrue);
        expect(wall.tiles.single, session);
        expect(session.texture, texture);
        expect(native.preview.detached, isEmpty);
        expect(session.inDeck, isTrue);
        expect(session.canControl, isFalse);
        expect(session.volume, 0);
        expect(
          wall.sendInput(7, DesktopAction.key, code: 4, down: true),
          isFalse,
        );
        expect(await wall.popOut(session), isTrue);
        expect(calls.map((c) => c.method), ['open', 'focus']);
        expect(native.preview.retained, [7]);
        expect(native.preview.refs[7], 2);
        if (deckFirst) {
          expect(native.preview.release(7), isFalse);
          wall.windowClosed(
            SessionTabReturn(
              7,
              tabEpoch: session.tabEpoch,
              connectionAttempt: native.info.connectionAttempt,
              controlPaused: false,
            ),
          );
          expect(session.inDeck, isFalse);
          expect(session.canControl, isTrue);
          expect(session.texture, texture);
          expect(native.preview.stopped, isEmpty);
          await wall.disconnect(session);
        } else {
          await wall.disconnect(session);
          expect(wall.tiles, isEmpty);
          expect(wall.deckSessions.single, session);
          expect(native.preview.stopped, isEmpty);
          expect(native.preview.release(7), isTrue);
          wall.windowClosed(const SessionTabReturn(7));
        }
        expect(native.preview.stopped, [7]);
        expect(wall.sessions, isEmpty);
      },
    );
  }

  testWidgets(
    'independent window retries transient defaults and releases control while video recovers',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.qualityErrors.add('timeout');
      await tester.pumpWidget(
        MaterialApp(
          home: LanSessionScreen(native: native, launch: _launch(1)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 110));
      expect(native.collaboration.qualityCalls, 1);
      await tester.pump(const Duration(milliseconds: 600));
      expect(native.collaboration.qualityCalls, 1);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 110));
      expect(native.collaboration.qualityCalls, 2);
      expect(
        tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
        isTrue,
      );
      native.info = const DesktopInfo(
        generation: 1,
        canInput: true,
        mediaInterrupted: true,
      );
      await tester.pump(const Duration(milliseconds: 110));
      expect(find.text(mediaRecoveryNotice), findsOneWidget);
      expect(
        tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
        isFalse,
      );
      native.info = const DesktopInfo(generation: 2, canInput: true);
      await tester.pump(const Duration(milliseconds: 110));
      expect(find.text(mediaRecoveryNotice), findsNothing);
      expect(
        tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
        isTrue,
      );

      native.preview.state = const PreviewState(status: 11);
      await tester.pump(const Duration(milliseconds: 110));
      native.collaboration.qualityErrors.add('denied');
      native.preview.state = const PreviewState(
        status: 2,
        width: 1920,
        height: 1080,
      );
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pump(const Duration(seconds: 10));
      expect(native.collaboration.qualityCalls, 3);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('distinguishes ICE candidate protocol and each local TURN hop', () {
    expect(turnTransport({'protocol': 'udp', 'relay_protocol': 'tcp'}), 'TCP');
    expect(turnTransport({'protocol': 'udp', 'relay_protocol': 'udp'}), 'UDP');
    expect(turnTransport({'protocol': 'udp', 'relay_protocol': 'tls'}), 'TLS');
    expect(turnTransport({'protocol': 'udp', 'local_relay': false}), '此端直连');
    expect(turnTransport({'protocol': 'udp'}), '未上报');
    expect(turnTransport(null), '未上报');
  });

  testWidgets(
    'feedback retains one bounded anonymous report after disconnect',
    (tester) async {
      final native = MenuDesktopFixture();
      final wall = WallController(native, onEnded: (_) {});
      try {
        native.collaboration.mediaSample = {
          'local_root': 'private-example',
          'decoded_frame': {
            'width': 1280,
            'height': 720,
            'private': 'private-example',
          },
          'session': {
            'frames_per_second': 29.5,
            'kilobits_per_second': double.nan,
            'media': {
              'ice': {
                'relayed': true,
                'relay_protocol': 'tcp',
                'address': 'private-example',
                'rtt_ms': 15,
              },
            },
            'recovery': [
              for (var i = 0; i < 40; i++)
                {
                  'stage': 'media_resumed',
                  'at_ms': i,
                  'identity': 'private-example',
                },
              {'stage': 'private-example', 'at_ms': 40},
            ],
          },
        };
        wall.add(_launch(1));
        final active = wall.mediaReports().single.toJson();
        expect(active['ended'], false);
        expect(active['decode_fps'], 29.5);
        expect(active['local_turn'], 'tcp');
        expect(active['decoded_frame'], {'width': 1280, 'height': 720});
        expect(active.containsKey('receive_kbps'), false);
        expect((active['events'] as List).first, {
          'stage': 'media_resumed',
          'at_ms': 9,
        });
        expect(active.toString(), isNot(contains('private-example')));
        await wall.disconnect(wall.sessions.single);
        expect(wall.mediaReports().single.toJson(), {...active, 'ended': true});
        native.collaboration.mediaSample = {
          'session': {
            'recovery': [
              {'stage': 'first_frame', 'at_ms': 600},
            ],
          },
        };
        wall.add(_launch(2));
        expect(wall.mediaReports().length, 2);
        await wall.disconnect(wall.sessions.single);
        expect(wall.mediaReports().single.toJson()['events'], [
          {'stage': 'first_frame', 'at_ms': 600},
        ]);
      } finally {
        wall.dispose();
      }
    },
  );

  testWidgets(
    'transport cap works for view-only sessions and displays measured pixels',
    (tester) async {
      final native = MenuDesktopFixture();
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        session.grant = 0;
        expect(native.collaboration.calls, isNot(contains('diagnostics')));
        await _tap(tester, '显示');
        expect(find.widgetWithText(NdMenuItem, '连接与媒体统计'), findsNothing);
        await _tap(tester, '画质调整');
        for (final label in ['流畅', '高清', '超清', '原画', '自动']) {
          expect(find.widgetWithText(NdMenuItem, label), findsOneWidget);
        }
        await _tap(tester, '超清');
        expect(session.appliedQuality?.resolution, StreamResolution.qhd);
        expect(session.appliedQuality?.maxMbps, 24);
        expect(native.collaboration.calls, isNot(contains('apply')));
        expect(native.collaboration.calls, isNot(contains('diagnostics')));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );
  test('workspace presets keep their bandwidth unless a limit is set', () {
    const expected = [
      (VideoProfile.auto, StreamResolution.native, null),
      (VideoProfile.smooth, StreamResolution.fullHd, 6),
      (VideoProfile.auto, StreamResolution.fullHd, 12),
      (VideoProfile.clear, StreamResolution.qhd, 24),
      (VideoProfile.clear, StreamResolution.native, 48),
    ];
    expect(
      const WorkspacePreferences().videoQuality().matches(const VideoQuality()),
      isTrue,
    );
    for (final p in SessionQualityPreset.values) {
      final preferences = WorkspacePreferences.fromJson({
        'quality': p.index,
        'fps': 144,
      });
      final quality = preferences.videoQuality();
      expect((
        quality.profile,
        quality.resolution,
        quality.maxMbps,
      ), expected[p.index]);
      expect(quality.fps, 144);
      expect(SessionQualityPreset.of(quality), p);
      final automatic = preferences.withValue('bandwidth', 0).videoQuality();
      expect(automatic.maxMbps, expected[p.index].$3);
      expect(SessionQualityPreset.of(automatic), p);
      final limited = preferences.withValue('bandwidth', 5).videoQuality();
      expect(limited.maxMbps, 5);
      expect(SessionQualityPreset.of(limited), p);
      expect(limited.manualBandwidth, isTrue);
      for (final cap in [1, 5, 80, p.mbps]) {
        expect(SessionQualityPreset.of(quality.withMaxMbps(cap)), p);
      }
      expect(
        SessionQualityPreset.of(
          quality.withCaps(fixedFps: true, lowLatency: true),
        ),
        p,
      );
    }
    expect(
      SessionQualityPreset.of(
        const VideoQuality(profile: VideoProfile.smooth, maxMbps: 5),
      ),
      isNull,
    );
  });

  test('video presets are local, survive overrides and handle old settings', () {
    final prefs = const WorkspacePreferences({
      'quality': 2,
      'bandwidth': 20,
      'fps': 160,
      'fixed_fps': true,
      'chroma_444': false,
      'low_latency': true,
    });
    final changed = prefs.videoQuality();
    expect(changed.presetLabel, '高清');
    expect(changed.maxMbps, 20);
    expect(changed.toJson(), isNot(contains('selected_preset')));
    final stored = SavedSessionPreset(quality: changed).toJson();
    expect(stored['quality'], containsPair('selected_preset', 'high'));
    final restored = SavedSessionPreset.fromJson(stored).quality!;
    expect(restored.presetLabel, '高清');
    expect(restored.matches(changed), isTrue);
    final reset = restored.selectPreset(SessionQualityPreset.high);
    expect(reset.maxMbps, 12);
    expect(reset.fps, 160);
    expect(reset.fixedFps && reset.lowLatency, isTrue);
    expect(reset.chroma444, isFalse);
    expect(reset.manualBandwidth, isFalse);
    // Older clients saved only effective parameters. Preserve unusual values
    // until the user chooses a preset. Don't guess the source of a 20 Mbps cap.
    final legacy = VideoQuality.fromPreference(changed.toJson());
    expect(legacy.presetLabel, '已手动调整');
    expect(legacy.maxMbps, 20);
    expect(legacy.withCaps(fps: 60).presetLabel, '已手动调整');
    expect(VideoQuality.fromPreference(reset.toJson()).presetLabel, '高清');
    expect(prefs.withValue('quality', 3).videoQuality().maxMbps, 24);
    expect(prefs.videoQuality().maxMbps, 20);
  });

  test(
    'auto FPS excludes fixed mode and uses the negotiated frame ceiling',
    () {
      final prefs = const WorkspacePreferences({'fps': 160, 'fixed_fps': true})
          .withValue('fps', 0);
      expect(prefs.toJson()['fixed_fps'], false);
      expect(prefs.withValue('fixed_fps', true).enabled('fixed_fps'), false);
      final automatic = prefs.videoQuality();
      expect(automatic.fps, 0);
      expect(automatic.withCaps(fixedFps: true).fixedFps, false);
      final ack = automatic.withCaps(fps: 60);
      expect(automatic.accepts(ack), isTrue);
      expect(automatic.confirmedLimit(ack), 60);
      expect(VideoQuality.frameRateOptions(0, limit: 60).keys, [0, 30, 60]);
      final requested = automatic.withCaps(fps: 160);
      expect(requested.accepts(ack), isFalse);
      expect(requested.confirmedLimit(ack), 60);
      expect(requested.confirmedLimit(null), isNull);
      expect(ack.confirmedLimit(ack), isNull);
      expect(ack.withCaps(fixedFps: true).withCaps(fps: 0).fixedFps, false);
      expect(VideoQuality.frameRateOptions(24).keys, [
        0,
        24,
        30,
        60,
        120,
        144,
        160,
        240,
      ]);
    },
  );

  test(
    'video quality only writes enabled flags and reads previous presets',
    () {
      const legacy = <String, Object?>{'preset': 'auto', 'fps': 30};
      final previous = VideoQuality.fromJson(legacy);
      expect(previous.isDefault, isTrue);
      expect(previous.toJson(), legacy);
      final quality = WorkspacePreferences.fromJson({
        'fixed_fps': true,
        'low_latency': true,
        'quality': SessionQualityPreset.original.index,
        'bandwidth': 5,
        'chroma_444': false,
      }).videoQuality();
      expect(quality.isDefault, isFalse);
      expect(quality.toJson(), {
        'preset': 'clear',
        'fps': 30,
        'max_mbps': 5,
        'fixed_fps': true,
        'low_latency': true,
        'chroma_444': false,
      });
      expect(VideoQuality.fromJson(quality.toJson()).matches(quality), isTrue);
    },
  );

  testWidgets(
    'still status refreshes even when local preferences return null',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      const channel = MethodChannel('dev.nexdesk/session_window');
      final messenger = tester.binding.defaultBinaryMessenger;
      final prefs = Completer<Object?>();
      messenger.setMockMethodCallHandler(channel, (_) => prefs.future);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SessionDisplayMenu(
                session: session,
                modes: session.displayModes,
                onOpenChanged: (_) {},
                layout: (_, actions, _) => Row(children: actions),
              ),
            ),
          ),
        );
        for (final enabled in [true, false, null]) {
          native.collaboration.mediaSample = {
            'session': {
              'media': {'still_rgb': enabled},
            },
          };
          await _tap(tester, '显示');
          await _tap(tester, '高级设置');
          final label = switch (enabled) {
            true => '自动',
            false => '对端未启用',
            null => '等待统计',
          };
          expect(find.text('静帧无损 · $label'), findsOneWidget);
          if (!prefs.isCompleted) prefs.complete(null);
          await _tap(tester, '显示');
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        session.dispose();
      }
    },
  );

  testWidgets(
    'focus view applies fixed FPS only after ACK and preserves it across presets',
    (tester) async {
      final native = MenuDesktopFixture();
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        await _tap(tester, '显示');
        await _tap(tester, '高级设置');
        final fixed = find.widgetWithText(NdMenuItem, '固定帧率');
        final pending = native.collaboration.pendingQuality = Completer();
        await _tap(tester, '固定帧率');
        expect(native.collaboration.qualities.last.fixedFps, isTrue);
        expect(tester.widget<NdMenuItem>(fixed).toggle, isFalse);
        expect(session.appliedQuality?.fixedFps, isNot(true));
        pending.complete(native.collaboration.qualities.last);
        await tester.pumpAndSettle();
        expect(tester.widget<NdMenuItem>(fixed).toggle, isTrue);
        expect(session.appliedQuality?.fixedFps, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('固定帧率'), findsNothing);
        await _tap(tester, '画质调整');
        await _tap(tester, '超清', option: true);
        final ultra = session.appliedQuality!;
        expect(SessionQualityPreset.of(ultra), SessionQualityPreset.ultra);
        expect(ultra.fixedFps, isTrue);
        await _tap(tester, '显示');
        expect(find.text('媒体状态条'), findsNothing);
        expect(native.collaboration.calls, isNot(contains('diagnostics')));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'focus tools share the guarded power actions and live cursor scaling',
    (tester) async {
      final native = _WallShellDesktop(powerActionsSupported: true);
      final wall = await _openWallShell(
        tester,
        const Size(1160, 780),
        desktop: native,
      );
      try {
        wall.add(_launch(1, label: '办公室电脑'));
        final session = wall.sessions.single;
        wall.focus(session);
        await tester.pumpAndSettle();
        final more = find.byTooltip('更多工具');
        await tester.tap(more);
        await tester.pumpAndSettle();
        for (final label in ['锁定计算机', '重启计算机', '关闭计算机']) {
          expect(find.widgetWithText(NdMenuItem, label), findsOneWidget);
        }
        await _tap(tester, '重启计算机');
        expect(find.textContaining('办公室电脑'), findsWidgets);
        expect(native.collaboration.powerRequests, isEmpty);
        await _tap(tester, '取消');
        expect(native.collaboration.powerRequests, isEmpty);
        await tester.tap(more);
        await tester.pumpAndSettle();
        await _tap(tester, '锁定计算机');
        expect(native.collaboration.powerRequests, [(1, 'lock')]);

        await _tap(tester, '显示');
        await _tap(tester, '高级设置');
        await _tap(tester, '根据被控分辨率缩放鼠标大小');
        final save = native.localCalls.singleWhere(
          (call) => call['operation'] == 'save_workspace_preferences',
        );
        expect(
          WorkspacePreferences.fromJson(save['settings']).scaleCursor,
          isFalse,
        );
        expect(session.scaleCursor, isFalse);
        expect(
          tester.widget<RemoteSurface>(find.byType(RemoteSurface)).scaleCursor,
          isFalse,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'focused quality menu retains HD, resets only its cap and preserves auto FPS',
    (tester) async {
      final native = MenuDesktopFixture();
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        await _tap(tester, '显示');
        await _tap(tester, '画质调整');
        await _tap(tester, '高清', option: true);
        await _tap(tester, '显示');
        await _tap(tester, '高级设置');
        await _tap(tester, '带宽限制');
        await _tap(tester, '20 Mbps');
        expect(session.preferredQuality.maxMbps, 20);
        expect(session.preferredQuality.presetLabel, '高清');
        await _tap(tester, '显示');
        await _tap(tester, '画面帧率');
        final pending = native.collaboration.pendingQuality = Completer();
        await _tap(tester, '自动', option: true);
        final requested = native.collaboration.qualities.last;
        expect(requested.fps, 0);
        pending.complete(requested.withCaps(fps: 60));
        await tester.pumpAndSettle();
        await _tap(tester, '显示');
        await _tap(tester, '画面帧率');
        expect(find.text('被控端当前上限 60 FPS'), findsOneWidget);
        expect(find.text('160 FPS'), findsNothing);
        expect(
          tester
              .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '自动'))
              .selected,
          isTrue,
        );
        await _tap(tester, '高级设置');
        expect(
          tester
              .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '固定帧率'))
              .onPressed,
          isNull,
        );
        expect(find.text('20 Mbps（手动）'), findsOneWidget);
        await _tap(tester, '画质调整');
        expect(find.text('自定义'), findsNothing);
        expect(
          tester
              .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '高清'))
              .selected,
          isTrue,
        );
        await _tap(tester, '恢复高清默认值');
        expect(session.preferredQuality.maxMbps, 12);
        expect(session.preferredQuality.fps, 0);
        expect(session.preferences.videoQuality().fps, 30);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'focus cascade applies fps and bandwidth and rolls back a physical trial on leaving',
    (tester) async {
      final native = MenuDesktopFixture();
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        await _tap(tester, '显示');
        await _tap(tester, '画面帧率');
        expect(find.textContaining('360Hz'), findsNothing);
        expect(find.text('160 FPS'), findsOneWidget);
        await _tap(tester, '144 FPS');
        expect(session.appliedQuality?.fps, 144);
        await _tap(tester, '显示');
        await _tap(tester, '高级设置');
        await _tap(tester, '带宽限制');
        await _tap(tester, '5 Mbps');
        expect(session.appliedQuality?.maxMbps, 5);
        await _tap(tester, '显示');
        expect(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is NdSubmenu && w.label == '画质调整',
            ),
            matching: find.text('自动'),
          ),
          findsOneWidget,
        );
        await _tap(tester, '画质调整');
        expect(find.text('自定义'), findsNothing);
        expect(find.text('恢复自动'), findsOneWidget);
        expect(
          tester
              .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '自动'))
              .selected,
          isTrue,
        );
        await _tap(tester, '高级设置');
        await _tap(tester, '带宽限制');
        await _tap(tester, '按画质自动', option: true);
        expect(session.appliedQuality?.maxMbps, isNull);
        await _openResolution(tester);
        await _tap(tester, '屏幕分辨率');
        expect(find.text('1920 × 1080'), findsOneWidget);
        expect(find.text('1280 × 720'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('1920 × 1080')).dy,
          lessThan(tester.getTopLeft(find.text('1280 × 720')).dy),
        );
        await _tap(tester, '1920 × 1080');
        expect(session.displayModes.preview?.mode, fastMode);
        expect(find.textContaining('秒后恢复'), findsOneWidget);
        expect(
          tester
              .widget<NdButton>(find.widgetWithText(NdButton, '保留'))
              .onPressed,
          isNull,
        );
        await _tap(tester, '返回');
        expect(native.collaboration.rolledBack, [17]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'focus monitor button matches the toolbar and preserves display selection and input release',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        final switcher = find.byTooltip('切换显示器');
        expect(tester.getSize(switcher), Size.square(NdButtonSize.sm.height));
        expect(
          tester.getSize(switcher),
          tester.getSize(find.byTooltip('更多工具')),
        );
        await tester.tap(switcher);
        await tester.pumpAndSettle();
        expect(
          tester.widget<RemoteSurface>(find.byType(RemoteSurface)).canInput,
          isFalse,
        );
        expect(
          find.descendant(
            of: find.widgetWithText(NdMenuItem, '显示器 1'),
            matching: find.byWidgetPredicate(
              (widget) => widget is NdIcon && widget.glyph == NdGlyph.check,
            ),
          ),
          findsOneWidget,
        );
        await _tap(tester, '显示器 2');
        expect(
          native.actions
              .where((a) => a.action == DesktopAction.select)
              .single
              .display,
          'second',
        );
        expect(find.text('显示器 2'), findsNothing);
        native.info = const DesktopInfo(
          canInput: true,
          generation: 2,
          selected: 'second',
          displays: [DisplayChoice('second', '显示器 2')],
        );
        session.poll();
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<NdIconButton>(
                find.byWidgetPredicate(
                  (widget) =>
                      widget is NdIconButton && widget.tooltip == '切换显示器',
                ),
              )
              .onPressed,
          isNull,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  for (final (width, height) in [(1365, 768), (1366, 767), (1365, 767)]) {
    testWidgets(
      'physical preview only accepts upward even padding $width x $height',
      (tester) async {
        final native = MenuDesktopFixture();
        final session = _session(native);
        final modes = session.displayModes;
        try {
          await modes.load();
          final mode = PhysicalDisplayMode(width, height, 60000);
          native.collaboration.pendingApply = Completer()
            ..complete({
              'ok': {'token': 42, 'mode': mode.toJson(), 'expires_ms': 15000},
            });
          await modes.apply(mode);
          bool check(
            int w,
            int h, {
            int generation = 2,
            String selected = 'first',
          }) {
            session.info = DesktopInfo(
              selected: selected,
              generation: generation,
              sourceWidth: w,
              sourceHeight: h,
            );
            return modes.canConfirm;
          }

          expect(check(width, height), isTrue);
          expect(check(1366, 768), isTrue);
          expect(check(width - 1, height), isFalse);
          expect(check(width, height - 1), isFalse);
          expect(check(width + 2, height), isFalse);
          expect(check(1366, 768, generation: 1), isFalse);
          expect(check(1366, 768, generation: 0), isFalse);
          expect(check(1366, 768, selected: 'second'), isFalse);
          expect(check(1366, 768), isTrue);
          await tester.pump(const Duration(seconds: 15));
          expect(modes.canConfirm, isFalse);
        } finally {
          session.dispose();
        }
      },
    );
  }

  testWidgets(
    'wall focus retries the physical preset once after failed virtual creation',
    (tester) async {
      final native = MenuDesktopFixture()
        ..info = const DesktopInfo(
          canInput: true,
          selected: 'first',
          generation: 1,
          virtualDisplaySupported: true,
        );
      native.collaboration
        ..failVirtual = true
        ..savedMode = fastMode;
      final session = WallSession(
        native,
        SessionWindowLaunch(
          viewer: 1,
          address: '192.168.1.1',
          port: 53980,
          origin: null,
          settings: const DesktopSettings(),
          saved: false,
          preferences: const WorkspacePreferences().withValue(
            WorkspacePreferences.autoVirtualDisplayKey,
            true,
          ),
        ),
      );
      try {
        session.poll(inspectHidden: true);
        session.displayModes.checkStartup(
          const Size(1920, 1080),
          defer: session.deferPhysicalPreset,
        );
        await tester.pump();
        session.poll(inspectHidden: true);
        session.displayModes.checkStartup(
          const Size(1920, 1080),
          defer: session.deferPhysicalPreset,
        );
        await tester.pump();
        expect(native.collaboration.virtualRequests, hasLength(1));
        expect(
          native.collaboration.calls.where((c) => c == 'apply'),
          hasLength(1),
        );
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets('manual mode selection survives late physical startup', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    native.collaboration.savedMode = fastMode;
    final session = _session(native);
    final modes = session.displayModes;
    try {
      await modes.load();
      await modes.apply(fastMode);
      await modes.finish(confirm: false);
      modes.checkStartup(const Size(1920, 1080), defer: false);
      await tester.pump();
      expect(
        native.collaboration.calls.where((c) => c == 'apply'),
        hasLength(1),
      );
      expect(modes.preview, isNull);
    } finally {
      session.dispose();
    }
  });

  testWidgets(
    'first controllable picture gets the deferred physical preset once',
    (tester) async {
      final native = MenuDesktopFixture();
      native.collaboration.savedMode = fastMode;
      final session = _session(native);
      final modes = session.displayModes;
      try {
        modes.checkStartup(const Size(1920, 1080), defer: false);
        await tester.pump();
        expect(native.collaboration.calls, isNot(contains('apply')));
        session.info = const DesktopInfo(
          selected: 'first',
          generation: 2,
          canInput: true,
        );
        modes.checkStartup(const Size(1920, 1080), defer: false);
        await tester.pump();
        expect(
          native.collaboration.calls.where((c) => c == 'apply'),
          hasLength(1),
        );
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets(
    'a resolution trial expires at 15 seconds and needs a new capture generation to confirm',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      final modes = session.displayModes;
      try {
        await modes.load();
        expect(modes.exact(1920, 1080), fastMode);
        expect(modes.nearest(const Size(1920, 1080)), fastMode);
        await modes.apply(fastMode);
        expect(modes.preview?.mode, fastMode);
        expect(modes.canConfirm, isFalse);
        await modes.finish(confirm: true);
        expect(native.collaboration.calls, ['modes', 'apply']);
        session.info = const DesktopInfo(
          selected: 'first',
          generation: 2,
          sourceWidth: 1920,
          sourceHeight: 1080,
        );
        expect(modes.canConfirm, isTrue);
        await tester.pump(const Duration(seconds: 14));
        expect(modes.preview, isNotNull);
        await tester.pump(const Duration(seconds: 1));
        expect(modes.preview, isNull);
        expect(modes.canConfirm, isFalse);
        expect(modes.current, slowMode);
        expect(native.collaboration.calls, ['modes', 'apply', 'modes']);
      } finally {
        session.dispose();
      }
    },
  );

  for (final confirmed in [false, true]) {
    testWidgets(
      'leaving during a pending confirmation cancels the countdown (acknowledged: $confirmed)',
      (tester) async {
        final native = MenuDesktopFixture();
        final session = _session(native);
        final modes = session.displayModes;
        try {
          await modes.load();
          await modes.apply(fastMode);
          session.info = const DesktopInfo(
            selected: 'first',
            generation: 2,
            sourceWidth: 1920,
            sourceHeight: 1080,
          );
          native.collaboration.pendingConfirm = Completer();
          final finish = modes.finish(confirm: true);
          expect(modes.busy, isTrue);
          modes.leaveView();
          expect(modes.preview, isNull);
          expect(modes.seconds, 0);
          if (confirmed) {
            native.collaboration.pendingConfirm!.complete(const {'ok': {}});
          } else {
            native.collaboration.pendingConfirm!.completeError(
              const CollaborationIssue('timeout'),
            );
          }
          await finish;
          await tester.pump(const Duration(seconds: 20));
          expect(native.collaboration.calls, [
            'modes',
            'apply',
            'confirm',
            if (!confirmed) 'rollback',
          ]);
          expect(modes.busy, isFalse);
          expect(modes.issue, isNull);
          // A new focus view may request fresh host state.
          await modes.load();
          expect(native.collaboration.calls.last, 'modes');
        } finally {
          session.dispose();
        }
      },
    );
  }

  testWidgets(
    'leaving while apply is in flight rolls back precisely the eventual token',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      final modes = session.displayModes;
      try {
        await modes.load();
        native.collaboration.pendingApply = Completer();
        final applying = modes.apply(fastMode);
        modes.leaveView();
        native.collaboration.pendingApply!.complete(modePreviewReply);
        await applying;
        expect(modes.preview, isNull);
        expect(native.collaboration.calls, ['modes', 'apply', 'rollback']);
        expect(native.collaboration.rolledBack, [17]);
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets(
    'reopening waits for the old rollback and a confirmed mode keeps its preset',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      final modes = session.displayModes;
      try {
        await modes.load();
        await modes.apply(fastMode);
        final rollback = native.collaboration.pendingRollback = Completer();
        modes.leaveView();
        expect(modes.preview, isNull);
        await modes.load();
        expect(native.collaboration.calls, ['modes', 'apply', 'rollback']);
        rollback.complete(const {'ok': {}});
        await tester.pump();
        await modes.load();
        await modes.apply(fastMode, keepAsPreset: true);
        session.info = const DesktopInfo(
          selected: 'first',
          generation: 2,
          sourceWidth: 1920,
          sourceHeight: 1080,
        );
        await modes.finish(confirm: true);
        expect(native.collaboration.remembered, isTrue);
        expect(modes.current, fastMode);
        expect(modes.preview, isNull);
        await tester.pump(const Duration(seconds: 16));
        expect(native.collaboration.calls, [
          'modes',
          'apply',
          'rollback',
          'modes',
          'apply',
          'confirm',
        ]);
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets(
    'read-only focus handles shortcuts before clicking and never forwards typing',
    (tester) async {
      final native = MenuDesktopFixture();
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        expect(session.canControl, isFalse);
        expect(
          tester
              .widget<RemoteSurface>(find.byType(RemoteSurface))
              .focus
              .hasFocus,
          isTrue,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await _chord(tester, LogicalKeyboardKey.end);
        await _chord(tester, LogicalKeyboardKey.keyM);
        final selection = native.actions
            .where((entry) => entry.action == DesktopAction.select)
            .single;
        expect(selection.display, 'second');
        expect(selection.generation, 1);
        await _chord(tester, LogicalKeyboardKey.keyF);
        expect(native.preview.fullscreen, [true]);
        expect(
          native.actions.where((entry) => entry.action == DesktopAction.key),
          isEmpty,
        );
        await _chord(tester, LogicalKeyboardKey.keyW);
        expect(wall.focused, isNull);
        expect(native.preview.fullscreen, [true, false]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'returning to the wall releases held input on every synchronized viewer',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      final wall = WallController(native, onEnded: (_) {});
      try {
        await _focusWall(tester, wall);
        final first = wall.focused!;
        wall.add(_launch(2));
        final second = wall.sessions.last;
        wall.tileVisibility(second, Object(), true);
        wall.setSyncTarget(second, true);
        wall.setSyncEnabled(true);
        wall.focus(first);
        await tester.pump();
        native.actions.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
        expect(
          native.actions
              .where((e) => e.action == DesktopAction.key && e.down)
              .map((e) => e.viewer),
          [1, 2],
        );
        await _chord(tester, LogicalKeyboardKey.keyW);
        expect(wall.focused, isNull);
        final released = native.actions
            .where((e) => e.action == DesktopAction.release)
            .map((e) => e.viewer);
        expect(released, containsAll([1, 2]));
        final count = native.actions.length;
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
        expect(native.actions.length, count);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'wall sends physical Caps to one Mac or each synchronized target',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.info = DesktopInfo(
        canInput: true,
        selected: 'first',
        generation: 1,
        displays: native.info.displays,
        sourceWidth: 1920,
        sourceHeight: 1080,
        remoteOs: 'macOS',
      );
      final wall = WallController(native, onEnded: (_) {});
      try {
        final first = await _focusWall(tester, wall);
        native.actions.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.capsLock);
        expect(
          native.actions
              .where((e) => e.action == DesktopAction.key)
              .map((e) => (e.viewer, e.code, e.down)),
          [(1, 0x70039, true), (1, 0x70039, false)],
        );
        wall.add(_launch(2));
        final second = wall.sessions.last;
        wall.tileVisibility(second, Object(), true);
        wall.setSyncTarget(second, true);
        wall.setSyncEnabled(true);
        wall.focus(first);
        await tester.pump();
        second.info = const DesktopInfo(
          generation: 1,
          canInput: true,
          remoteOs: 'Windows',
        );
        native.actions.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.capsLock);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.capsLock);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.capsLock);
        expect(
          native.actions
              .where((e) => e.action == DesktopAction.key)
              .map((e) => (e.viewer, e.code, e.down)),
          [
            (1, 0x70039, true),
            (2, 0x70039, true),
            (1, 0x70039, false),
            (2, 0x70039, false),
          ],
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets('synchronized keyboard mapping follows each target OS', (
    tester,
  ) async {
    final native = MenuDesktopFixture(control: true);
    final wall = WallController(native, onEnded: (_) {});
    try {
      final first = await _focusWall(tester, wall);
      wall.add(_launch(2));
      final second = wall.sessions.last;
      wall.tileVisibility(second, Object(), true);
      wall.setSyncTarget(second, true);
      wall.setSyncEnabled(true);
      wall.focus(first);
      await tester.pump();
      second.info = const DesktopInfo(
        generation: 1,
        canInput: true,
        remoteOs: 'macOS',
      );
      const preferences = WorkspacePreferences({
        WorkspacePreferences.mapModifiersKey: true,
      });
      wall.applyPreferences(preferences);
      native.actions.clear();
      bool send(bool down) => wall.sendInput(
        first.viewer,
        DesktopAction.key,
        generation: first.info.generation,
        code: 0x000700e0,
        down: down,
      );
      expect(send(true), isTrue);
      wall.applyPreferences(
        preferences.withValue(WorkspacePreferences.macCtrlKey, 'option'),
      );
      expect(
        native.actions
            .where((entry) => entry.action == DesktopAction.release)
            .map((entry) => entry.viewer),
        containsAll([1, 2]),
      );
      expect(send(false), isTrue);
      expect(send(true), isTrue);
      expect(send(false), isTrue);
      expect(
        native.actions
            .where((entry) => entry.action == DesktopAction.key)
            .map((entry) => (entry.viewer, entry.code, entry.down)),
        [
          (1, 0x000700e0, true),
          (2, 0x000700e3, true),
          (1, 0x000700e0, true),
          (2, 0x000700e2, true),
          (1, 0x000700e0, false),
          (2, 0x000700e2, false),
        ],
      );
      native.actions.clear();
      expect(wall.sendRemoteKeys(second.viewer, [0x700e0, 0x7002c]), isFalse);
      expect(wall.sendRemoteKeys(first.viewer, [0x700e0, 0x7002c]), isTrue);
      for (final viewer in [first.viewer, second.viewer]) {
        expect(
          native.actions
              .where((e) => e.viewer == viewer && e.action == DesktopAction.key)
              .map((e) => (e.code, e.down)),
          [
            (0x700e0, true),
            (0x7002c, true),
            (0x7002c, false),
            (0x700e0, false),
          ],
        );
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      wall.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('wall tabs show an alias or the LAN address as requested', (
    tester,
  ) async {
    final wall = await _openWallShell(tester, const Size(1160, 720));
    wall.add(_launch(1, label: '办公电脑'));
    await tester.pumpAndSettle();
    final toolbar = find.byKey(const ValueKey('wall-toolbar'));
    Finder tabText(String value) => find.descendant(
      of: toolbar,
      matching: find.widgetWithText(NdButton, value),
    );
    expect(tabText('办公电脑'), findsOneWidget);
    wall.applyPreferences(
      const WorkspacePreferences({
        WorkspacePreferences.tabShowDeviceCodeKey: true,
      }),
    );
    await tester.pumpAndSettle();
    expect(tabText('办公电脑'), findsNothing);
    expect(tabText('192.168.1.1:53980'), findsOneWidget);
    expect(find.byTooltip('办公电脑 · 192.168.1.1:53980'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final interruption in ['inactive', 'dialog', 'none', 'error']) {
    testWidgets('wall IME checks each text chunk after $interruption', (
      tester,
    ) async {
      final backend = _DelayedText()..grant |= CollaborationCapability.text.bit;
      final native = MenuDesktopFixture(control: true, collaboration: backend);
      final wall = WallController(native, onEnded: (_) {});
      final lifecycle = tester.binding.handleAppLifecycleStateChanged;
      try {
        wall.applyPreferences(
          const WorkspacePreferences({'remote_ime_mode': 'local'}),
        );
        await _focusWall(tester, wall);
        final first = 'a' * 4096;
        tester.testTextInput.enterText('$first后续');
        await tester.pump();
        expect(backend.textRequests, [(1, 1, first)]);
        switch (interruption) {
          case 'inactive':
            lifecycle(AppLifecycleState.inactive);
            await tester.pump();
            lifecycle(AppLifecycleState.resumed);
            await tester.pump();
          case 'dialog':
            final context = tester.element(find.byType(RemoteSurface));
            final dialog = showDialog<void>(
              context: context,
              requestFocus: false,
              builder: (_) => const AlertDialog(title: Text('本地对话框')),
            );
            await tester.pumpAndSettle();
            Navigator.of(context).pop();
            await dialog;
            await tester.pumpAndSettle();
        }
        if (interruption == 'error') {
          backend.gate.completeError(const CollaborationIssue('无法输入'));
        } else {
          backend.gate.complete();
        }
        await tester.pump();
        expect(backend.textRequests, [
          (1, 1, first),
          if (interruption == 'none') (1, 1, '后续'),
        ]);
      } finally {
        lifecycle(AppLifecycleState.resumed);
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    });
  }

  testWidgets(
    'focus view keeps its IME choice across control and focus changes',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant |= CollaborationCapability.text.bit;
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        RemoteImeMode mode() =>
            tester.widget<RemoteSurface>(find.byType(RemoteSurface)).imeMode;
        expect(mode(), RemoteImeMode.remote);
        await tester.tap(find.byTooltip('更多工具'));
        await tester.pumpAndSettle();
        await _tap(tester, '输入法模式');
        await _tap(tester, '使用本机输入法直输', option: true);
        expect(mode(), RemoteImeMode.local);
        expect(tester.testTextInput.hasAnyClients, isTrue);
        tester.testTextInput.enterText('屏幕墙');
        await tester.pump();
        expect(native.collaboration.textRequests, [(1, 1, '屏幕墙')]);
        wall.setSyncEnabled(true);
        await tester.pumpAndSettle();
        expect(mode(), RemoteImeMode.remote);
        expect(tester.testTextInput.hasAnyClients, isFalse);
        expect(
          tester.widget<RemoteSurface>(find.byType(RemoteSurface)).onCommitText,
          isNull,
        );
        await tester.tap(find.byTooltip('更多工具'));
        await tester.pumpAndSettle();
        await _tap(tester, '输入法模式');
        final local = tester.widget<NdMenuItem>(
          find.widgetWithText(NdMenuItem, '使用本机输入法直输'),
        );
        expect(local.onPressed, isNull);
        expect(local.hint, contains('群控'));
        expect(
          tester
              .widget<NdMenuItem>(find.widgetWithText(NdMenuItem, '使用被控端输入法'))
              .selected,
          isTrue,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        wall.setSyncEnabled(false);
        await tester.pumpAndSettle();
        expect(mode(), RemoteImeMode.local);
        session.toggleControl();
        await tester.pump();
        expect(mode(), RemoteImeMode.remote);
        expect(tester.testTextInput.hasAnyClients, isFalse);
        session.toggleControl();
        await tester.pumpAndSettle();
        expect(mode(), RemoteImeMode.local);
        wall.back();
        await tester.pumpAndSettle();
        expect(tester.testTextInput.hasAnyClients, isFalse);
        wall.focus(session);
        await tester.pumpAndSettle();
        expect(mode(), RemoteImeMode.local);
        wall.applyPreferences(
          const WorkspacePreferences({'unicode_input': false}),
        );
        await tester.pump();
        expect(mode(), RemoteImeMode.remote);
        wall.applyPreferences(const WorkspacePreferences());
        await tester.pump();
        expect(mode(), RemoteImeMode.local);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'status disappears, tools update live and fit and follow indicate actual state',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant |= CollaborationCapability.text.bit;
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        final status = find.textContaining('可控制 · 1920');
        expect(status, findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        expect(status, findsNothing);
        await tester.tap(find.byTooltip('更多工具'));
        await tester.pumpAndSettle();
        final sendText = find.widgetWithText(NdMenuItem, '发送文本');
        expect(tester.widget<NdMenuItem>(sendText).onPressed, isNotNull);
        expect(find.byType(NdModal), findsNothing);
        await _chord(tester, LogicalKeyboardKey.keyW);
        expect(wall.focused, same(session));
        expect(
          native.actions.where((e) => e.action == DesktopAction.key),
          isEmpty,
        );
        session.toggleControl();
        await tester.pump();
        expect(tester.widget<NdMenuItem>(sendText).onPressed, isNull);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        await _openResolution(tester);
        await _tap(tester, '画面窗口适配');
        expect(
          tester
              .widget<NdMenuItem>(
                find.byWidgetPredicate(
                  (w) => w is NdMenuItem && w.label == '自动适应窗口',
                ),
              )
              .selected,
          true,
        );
        await _tap(tester, '原始比例 (1:1)');
        expect(
          tester.widget<RemoteSurface>(find.byType(RemoteSurface)).scale,
          SurfaceScale.original,
        );
        await session.changeQuality(session.preferredQuality.withCaps(fps: 0));
        await tester.pump();
        await _tap(tester, '显示');
        await _tap(tester, '画面帧率');
        expect(
          tester
              .widget<NdMenuItem>(
                find.byWidgetPredicate(
                  (w) => w is NdMenuItem && w.label == '自动',
                ),
              )
              .selected,
          true,
        );
        expect(find.text('0 FPS'), findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('画质调整'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('画质调整'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'the default window fits the focus toolbar beside the workspace sidebar',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      native.collaboration.grant |= CollaborationCapability.fileWrite.bit;
      final wall = WallController(native, onEnded: (_) {});
      const label = '这是一台用来验证专注顶栏设备名称和按钮宽度的工作站';
      try {
        await _focusWall(
          tester,
          wall,
          size: const Size(1060, 680),
          leadingInset: WorkspaceSidebar.wideWidth,
          label: label,
        );
        final toolbar = find.byType(SessionControlBar);
        expect(tester.getSize(toolbar).width, 836);
        expect(tester.getSize(find.text(label)).width, lessThanOrEqualTo(104));

        for (final name in ['返回', '文件传输', '群控同步', '弹出独立窗口', '断开连接']) {
          final control = find.descendant(
            of: toolbar,
            matching: find.byTooltip(name),
          );
          expect(control.hitTestable(), findsOneWidget);
          expect(tester.getSize(control).height, 28);
          expect(tester.getRect(control).right, lessThanOrEqualTo(1060));
        }
        final scrollable = find.descendant(
          of: toolbar,
          matching: find.byType(Scrollable),
        );
        expect(scrollable, findsNothing);

        await _tap(tester, '显示');
        await _tap(tester, '画面窗口适配');
        expect(
          find.widgetWithText(NdMenuItem, '自动适应窗口').hitTestable(),
          findsOneWidget,
        );
        for (final panel
            in find.byKey(const ValueKey('nd-menu-panel')).evaluate()) {
          final bounds = tester.getRect(find.byWidget(panel.widget));
          expect(bounds.right, lessThanOrEqualTo(1060));
          expect(bounds.bottom, lessThanOrEqualTo(680));
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('群控同步'));
        await tester.pumpAndSettle();
        expect(
          find.byWidgetPredicate(
            (widget) => widget is NdSwitch && widget.label == '群控同步',
          ),
          findsOneWidget,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('断开连接'));
        await tester.pumpAndSettle();
        expect(find.widgetWithText(NdModal, '断开远程连接？'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  for (final width in [1060.0, 987.0]) {
    testWidgets(
      'wall fits two session tabs and all six actions at ${width.toInt()} px',
      (tester) async {
        final wall = await _openWallShell(tester, Size(width, 680));
        try {
          expect(tester.getSize(find.byType(WorkspaceSidebar)).width, 224);
          for (final id in [1, 2]) {
            wall.add(_launch(id, label: '测试工作站 $id'));
          }
          await tester.pump(const Duration(milliseconds: 210));
          await tester.pumpAndSettle();

          final toolbar = find.byKey(const ValueKey('wall-toolbar'));
          const actions = [
            '添加设备',
            '自动列数',
            '群控同步',
            '传文件',
            '弹出独立窗口',
            '断开屏幕墙内所有会话',
          ];
          for (final tooltip in [
            ...actions,
            for (final id in [1, 2]) ...['专注 测试工作站 $id', '断开 测试工作站 $id'],
          ]) {
            _expectToolbarAction(tester, toolbar, tooltip);
          }
          for (final id in [1, 2]) {
            expect(
              find.descendant(
                of: toolbar,
                matching: find.widgetWithText(NdButton, '测试工作站 $id'),
              ),
              findsOneWidget,
            );
          }
          final overflow = find.byKey(const ValueKey('wall-tab-overflow'));
          expect(overflow, findsNothing);

          wall.add(_launch(3, label: '测试工作站 3'));
          await tester.pumpAndSettle();
          if (width == 1060) {
            _expectToolbarAction(tester, toolbar, '专注 测试工作站 3');
            expect(overflow, findsNothing);
          } else {
            _expectToolbarAction(tester, toolbar, '专注 测试工作站 1');
            _expectToolbarAction(tester, toolbar, '专注 测试工作站 2');
            expect(overflow.hitTestable(), findsOneWidget);

            await tester.binding.setSurfaceSize(const Size(548, 680));
            await tester.pumpAndSettle();
            for (final tooltip in actions) {
              _expectToolbarAction(tester, toolbar, tooltip);
            }
            expect(overflow.hitTestable(), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
        }
      },
    );
  }

  testWidgets(
    'focus narrows the Windows sidebar and keeps actions visible down to half screen',
    (tester) async {
      const label = '这是一台用来验证专注顶栏设备名称和按钮宽度的工作站';
      final wall = await _openWallShell(tester, const Size(900, 680));
      final sidebar = find.byType(WorkspaceSidebar);
      final titleBar = find.byType(WindowTitleBar);
      final toolbar = find.byType(SessionControlBar);
      void expectSidebar(double width) {
        expect(tester.getSize(sidebar).width, width);
        expect(tester.widget<WindowTitleBar>(titleBar).sidebarWidth, width);
      }

      try {
        wall.add(_launch(1, label: label));
        await tester.pumpAndSettle();
        expectSidebar(224);
        await tester.tap(find.byTooltip('专注 $label'));
        await tester.pumpAndSettle();

        expectSidebar(64);
        expect(tester.getSize(toolbar), const Size(836, 44));
        for (final tooltip in ['弹出独立窗口', '断开连接']) {
          _expectToolbarAction(tester, toolbar, tooltip);
        }
        expect(
          find.descendant(of: toolbar, matching: find.byType(Scrollable)),
          findsNothing,
        );

        await tester.binding.setSurfaceSize(const Size(548, 680));
        await tester.pumpAndSettle();
        expectSidebar(64);
        expect(tester.getSize(toolbar).height, greaterThan(44));
        for (final tooltip in [
          '返回',
          '弹出独立窗口',
          '断开连接',
          '画质与帧率',
          '更多工具',
          '群控同步',
        ]) {
          _expectToolbarAction(tester, toolbar, tooltip);
        }

        await tester.binding.setSurfaceSize(const Size(900, 680));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();
        expectSidebar(224);
        expect(toolbar, findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'live metrics keep the toolbar fixed and display panels fit their content',
    (tester) async {
      final native = MenuDesktopFixture(control: true);
      DesktopInfo metrics(double fps, double rtt) => DesktopInfo(
        canInput: true,
        selected: 'first',
        generation: 1,
        sourceWidth: 1920,
        sourceHeight: 1080,
        displays: const [DisplayChoice('first', '显示器 1')],
        decodeFps: fps,
        rttMs: rtt,
        renderBackend: 'gpu_native',
      );
      native.info = metrics(10, 25);
      final wall = WallController(native, onEnded: (_) {});
      try {
        final session = await _focusWall(tester, wall);
        final trigger = find.byKey(const ValueKey('session-display-trigger'));
        final status = find.byKey(const ValueKey('session-media-button'));
        final more = find.byTooltip('更多工具');
        final before = [
          for (final button in [trigger, status, more]) tester.getRect(button),
        ];
        expect(find.text('10 fps · 25 ms'), findsOneWidget);
        expect(before[1].width, 122);
        native.info = metrics(120, 225);
        session.poll();
        await tester.pumpAndSettle();
        expect(find.text('120 fps · 225 ms'), findsOneWidget);
        expect([
          for (final button in [trigger, status, more]) tester.getRect(button),
        ], before);

        await tester.tap(status);
        await tester.pumpAndSettle();
        expect(find.text('网络诊断'), findsOneWidget);
        expect(find.byType(NdModal), findsNothing);
        native.actions.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        final surface = tester.getRect(find.byType(RemoteSurface));
        await tester.tapAt(
          Offset(surface.right - 160, surface.center.dy),
          kind: PointerDeviceKind.mouse,
        );
        expect(
          native.actions
              .where((event) => event.action == DesktopAction.key)
              .map((event) => event.down),
          [true, false],
        );
        expect(
          native.actions
              .where((event) => event.action == DesktopAction.button)
              .map((event) => event.down),
          [true, false],
        );
        expect(find.text('网络诊断'), findsOneWidget);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        expect(
          native.actions.last.code,
          PhysicalKeyboardKey.shiftLeft.usbHidUsage,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        expect(native.actions.last.action, DesktopAction.release);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(find.text('网络诊断'), findsNothing);

        final panels = find.byKey(const ValueKey('nd-menu-panel'));
        Rect panel(double width) => [
          for (var i = 0; i < panels.evaluate().length; i++)
            tester.getRect(panels.at(i)),
        ].singleWhere((rect) => rect.width == width);
        await _openResolution(tester);
        final root = panel(272);
        for (final (label, width) in [
          ('画质调整', 168.0),
          ('高级设置', 280.0),
          ('屏幕分辨率', 300.0),
        ]) {
          await _tap(tester, label);
          final child = panel(width);
          expect(child.left, root.right + 6);
          expect(child.right, lessThanOrEqualTo(1242));
          expect(child.bottom, lessThanOrEqualTo(812));
          expect(child.overlaps(root), isFalse);
          if (label == '高级设置') {
            final slider = find.byType(NdSlider);
            expect(slider.hitTestable(), findsOneWidget);
            final toggle = find.descendant(
              of: find.widgetWithText(NdMenuItem, '固定帧率'),
              matching: find.byType(NdSwitch),
            );
            expect(tester.getRect(toggle).right, lessThan(child.right));
            expect(tester.getSize(toggle).width, 32);
          }
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
        }
        await _tap(tester, '画面窗口适配');
        await _tap(tester, '原始比例 (1:1)');
        expect(session.scale, SurfaceScale.original);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        wall.dispose();
      }
    },
  );

  testWidgets(
    'transient quality errors retry while visible and permanent rejection stays idle',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      try {
        native.collaboration.qualityErrors.add('timeout');
        session.present(WallPresentation.full);
        await tester.pump();
        expect(native.collaboration.qualityCalls, 1);
        await tester.pump(const Duration(milliseconds: 999));
        expect(native.collaboration.qualityCalls, 1);
        await tester.pump(const Duration(milliseconds: 1));
        expect(native.collaboration.qualityCalls, 2);
        expect(session.appliedQuality, isNotNull);
        native.collaboration.qualityErrors.add('busy');
        session.present(WallPresentation.thumbnail);
        await tester.pump();
        session.present(WallPresentation.hidden);
        await tester.pump(const Duration(seconds: 30));
        expect(native.collaboration.qualityCalls, 3);
        native.collaboration.qualityErrors.add('denied');
        session.present(WallPresentation.thumbnail);
        await tester.pump(const Duration(seconds: 32));
        expect(native.collaboration.qualityCalls, 4);
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets(
    'display-aware hosts update the effective cap without replaying quality',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      try {
        session.preferredQuality = session.preferredQuality.withCaps(fps: 120);
        final response = native.collaboration.pendingQuality = Completer();
        session.present(WallPresentation.full);
        await tester.pump();
        response.complete(session.preferredQuality.withCaps(fps: 60));
        await tester.pump();
        DesktopInfo report(int requested, int effective) =>
            DesktopInfo.fromJson({
              'desktop': {
                'generation': 2,
                'selected': 'second',
                'width': 2560,
                'height': 1440,
                'display_rate': {
                  'requested': requested,
                  'effective': effective,
                },
              },
            });
        expect(report(120, 60).matches(report(120, 120)), isFalse);
        expect(report(120, 144).displayRate, isNull);
        expect(report(0, 0).displayRate, isNull);
        for (final fps in [120, 60, 120]) {
          native.info = report(120, fps);
          session.poll();
          await tester.pump();
          expect(session.effectiveQuality?.fps, fps);
          expect(session.preferredQuality.fps, 120);
          expect(native.collaboration.qualityCalls, 1);
        }
        native.info = report(0, 144);
        session.poll();
        expect(session.effectiveQuality?.fps, 60);
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets(
    'a reply for the previous display cannot suppress quality negotiation on the new display',
    (tester) async {
      final native = MenuDesktopFixture();
      final session = _session(native);
      try {
        session.preferredQuality = session.preferredQuality.withCaps(fps: 0);
        final response = native.collaboration.pendingQuality = Completer();
        session.present(WallPresentation.full);
        await tester.pump();
        native.info = const DesktopInfo(
          selected: 'second',
          generation: 2,
          sourceWidth: 2560,
          sourceHeight: 1440,
        );
        session.poll();
        response.complete(session.preferredQuality);
        await tester.pump();
        expect(native.collaboration.qualityCalls, 2);
        expect(session.appliedQuality, same(session.preferredQuality));
      } finally {
        session.dispose();
      }
    },
  );

  testWidgets(
    'disconnect all refreshes history once and leaves detached sessions alone',
    (tester) async {
      final ended = <String?>[];
      final wall = WallController(MenuDesktopFixture(), onEnded: ended.add);
      try {
        for (final id in [1, 2, 3]) {
          wall.add(_launch(id));
        }
        wall.sessions.last.inDeck = true;
        wall.native!.preview.retain(3);
        wall.disconnectAll();
        expect(wall.sessions.single.viewer, 3);
        expect(ended, [null]);
        wall.disconnectAll();
        expect(ended, [null]);
      } finally {
        wall.dispose();
      }
    },
  );
  testWidgets('chooses wall columns and opens quick connection in place', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      TwinsillApp(validator: RustTargetValidator.tryLoad()),
    );
    await tester.tap(find.text('屏幕墙'));
    await tester.pumpAndSettle();
    expect(find.text('已开 0'), findsOneWidget);

    var columnLabel = '自动列数';
    for (final columns in [2, 3, 4, 8]) {
      await tester.tap(find.byTooltip(columnLabel));
      await tester.pumpAndSettle();
      await tester.tap(find.text('$columns'));
      await tester.pumpAndSettle();
      columnLabel = '$columns 列';
      expect(find.byTooltip(columnLabel), findsOneWidget);
    }
    await tester.tap(find.byTooltip('8 列'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自动'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('自动列数'), findsOneWidget);

    await tester.tap(find.widgetWithText(NdButton, '通过 ID / IP 添加'));
    await tester.pumpAndSettle();
    expect(find.text('← 从近期连接选择'), findsOneWidget);
    await tester.enterText(find.byType(TextField).at(1), 'Ab12Cd');
    await tester.tap(find.text('局域网 IP'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).at(2)).controller!.text,
      isEmpty,
    );
    expect(find.text('53980'), findsOneWidget);
  });

  testWidgets('presents honest media state and applies local zoom in focus', (
    tester,
  ) async {
    final native = NativeDesktop.tryLoad(NativePreview.tryLoad())!;
    final wall = WallController(null, onEnded: (_) {});
    final session =
        WallSession(
            native,
            const SessionWindowLaunch(
              viewer: 17,
              address: '127.0.0.1',
              port: 53980,
              origin: null,
              settings: DesktopSettings(),
              saved: false,
            ),
          )
          ..frames = const PreviewState(status: 2, width: 1920, height: 1080)
          ..info = const DesktopInfo(
            route: 'relay',
            rttMs: 12.0,
            decodeFps: 29.8,
          )
          ..texture = 27
          ..grant = 0;
    addTearDown(wall.dispose);
    addTearDown(session.dispose);
    await tester.binding.setSurfaceSize(const Size(1100, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.dark),
        home: Scaffold(
          body: FocusSessionView(wall: wall, session: session),
        ),
      ),
    );
    expect(find.text('中继'), findsOneWidget);
    expect(find.text('30 fps · 12 ms'), findsOneWidget);
    await _tap(tester, '显示');
    expect(find.widgetWithText(NdMenuItem, '连接与媒体统计'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _openResolution(tester);
    await _tap(tester, '屏幕分辨率');
    expect(find.text('未授予物理分辨率权限'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _tap(tester, '画面窗口适配');
    await _tap(tester, '原始比例 (1:1)');
    expect(
      tester.widget<RemoteSurface>(find.byType(RemoteSurface)).scale,
      SurfaceScale.original,
    );
  }, skip: const String.fromEnvironment('NEXDESK_CORE_LIBRARY').isEmpty);
}

Future<void> _openResolution(WidgetTester tester) async {
  final anchor = find.byKey(const ValueKey('session-display-trigger'));
  await tester.ensureVisible(anchor);
  await tester.tap(anchor);
  await tester.pumpAndSettle();
}

Future<void> _tap(
  WidgetTester tester,
  String label, {
  bool option = false,
}) async {
  final finder = option
      ? find.widgetWithText(NdMenuItem, label)
      : find.text(label).last;
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

SessionWindowLaunch _launch(int viewer, {String? label}) => SessionWindowLaunch(
  viewer: viewer,
  address: '192.168.1.$viewer',
  port: 53980,
  origin: null,
  settings: const DesktopSettings(),
  saved: false,
  displayName: label,
);

WallSession _session(MenuDesktopFixture native) =>
    WallSession(native, _launch(1))
      ..frames = native.preview.inspect(1)
      ..info = native.info
      ..grant = CollaborationCapability.display.bit;

class _DelayedText extends MenuCollaborationFixture {
  final gate = Completer<void>();

  @override
  Future<Map<String, Object?>> remote(
    int viewer,
    String kind, {
    Map<String, Object?> fields = const {},
    bool remember = false,
  }) async {
    final result = await super.remote(
      viewer,
      kind,
      fields: fields,
      remember: remember,
    );
    if (kind == 'text') await gate.future;
    return result;
  }
}

class _WallShellDesktop extends MenuDesktopFixture {
  _WallShellDesktop({super.powerActionsSupported, super.preview})
    : super(control: true);

  @override
  bool get supportsDirectory => false;

  @override
  Future<Object?> local(Map<String, Object?> request) async {
    if (request['operation'] == 'save_workspace_preferences') {
      localCalls.add(request);
      return request['settings'];
    }
    return switch (request['operation']) {
      'desktop_preferences' => throw StateError('No receiver in wall test'),
      'recent' => const [],
      _ => super.local(request),
    };
  }
}

class _ConnectionPreview extends MenuPreviewFixture {
  final waiting = <int>{};

  @override
  PreviewState inspect(int viewer) => waiting.contains(viewer)
      ? const PreviewState(status: 1)
      : super.inspect(viewer);
}

class _ConnectionDesktop extends _WallShellDesktop {
  _ConnectionDesktop({
    this.saved = const [],
    this.fail = const {},
    this.wait = const {},
  }) : super(preview: _ConnectionPreview());

  final List<Map<String, Object?>> saved;
  final Set<String> fail, wait;
  final attempts = <(String, bool)>[];

  @override
  Future<Object?> local(Map<String, Object?> request) =>
      request['operation'] == 'recent'
      ? Future.value(saved)
      : super.local(request);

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
    attempts.add((address, password.control));
    if (fail.contains(address)) return 0;
    final viewer = 100 + attempts.length;
    if (wait.contains(address)) {
      (preview as _ConnectionPreview).waiting.add(viewer);
    }
    return viewer;
  }
}

class _ConnectValidator implements TargetValidator {
  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkDeviceId(String id) =>
      RegExp(r'^\d{9}$').hasMatch(id) ? null : TargetIssue.deviceId;

  @override
  TargetIssue? checkLan(String address, String port) {
    if (InternetAddress.tryParse(address) == null) return TargetIssue.address;
    final value = int.tryParse(port);
    return value == null || value < 1 || value > 65535
        ? TargetIssue.port
        : null;
  }
}

Map<String, Object?> _savedDevice(int id, String label) => {
  'endpoint': '192.168.1.$id:53980',
  'address': '192.168.1.$id',
  'port': 53980,
  'label': label,
  'remembered': true,
  'connected_at': id,
};

const _sessionWindows = MethodChannel('dev.nexdesk/session_window');

List<MethodCall> _recordWindowCalls(
  WidgetTester tester, {
  bool opensWindow = true,
}) {
  final calls = <MethodCall>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_sessionWindows, (call) async {
    calls.add(call);
    return call.method != 'open' || opensWindow;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_sessionWindows, null));
  return calls;
}

Future<void> _notifyWindow(WidgetTester tester, String method, Object args) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _sessionWindows.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      null,
    );

Future<void> _mountShell(
  WidgetTester tester,
  Size size, {
  MenuDesktopFixture? desktop,
  TargetValidator? validator,
}) async {
  useEmbeddedWall();
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: nexdeskTheme(Brightness.light)
          .copyWith(platform: TargetPlatform.windows),
      home: AppShell(
        validator: validator,
        desktop: desktop ?? _WallShellDesktop(),
        defaultDirectory: '',
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<WallController> _openWallShell(
  WidgetTester tester,
  Size size, {
  MenuDesktopFixture? desktop,
}) async {
  await _mountShell(tester, size, desktop: desktop);
  await tester.tap(find.byKey(const ValueKey('workspace-nav-wall')));
  await tester.pumpAndSettle();
  return tester.widget<WallPage>(find.byType(WallPage)).wall;
}

void _expectToolbarAction(WidgetTester tester, Finder toolbar, String tooltip) {
  final button = find.descendant(
    of: toolbar,
    matching: find.byTooltip(tooltip),
  );
  expect(button.hitTestable(), findsOneWidget, reason: tooltip);
  final viewport = tester.getRect(toolbar);
  final bounds = tester.getRect(button);
  expect(bounds.left, greaterThanOrEqualTo(viewport.left), reason: tooltip);
  expect(bounds.right, lessThanOrEqualTo(viewport.right), reason: tooltip);
  expect(bounds.top, greaterThanOrEqualTo(viewport.top), reason: tooltip);
  expect(bounds.bottom, lessThanOrEqualTo(viewport.bottom), reason: tooltip);
}

Future<WallSession> _focusWall(
  WidgetTester tester,
  WallController wall, {
  Size size = const Size(1250, 820),
  double leadingInset = 0,
  String? label,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  wall.show(true);
  wall.add(_launch(1, label: label));
  wall.focus(wall.sessions.first);
  await tester.pumpWidget(
    MaterialApp(
      theme: nexdeskTheme(Brightness.light),
      home: Scaffold(
        body: Padding(
          padding: EdgeInsets.only(left: leadingInset),
          child: ListenableBuilder(
            listenable: wall,
            builder: (_, _) {
              final session = wall.focused;
              return session == null
                  ? const Text('屏幕墙')
                  : FocusSessionView(
                      key: ValueKey(session.viewer),
                      wall: wall,
                      session: session,
                    );
            },
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return wall.focused!;
}

Future<void> _chord(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}
