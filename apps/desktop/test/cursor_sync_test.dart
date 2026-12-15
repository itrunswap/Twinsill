import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/remote_surface.dart';

void main() {
  test(
    'maps all twelve system cursor shapes and defaults unknown peers to arrow',
    () {
      expect(List.generate(12, remoteCursor), [
        SystemMouseCursors.basic,
        SystemMouseCursors.text,
        SystemMouseCursors.click,
        SystemMouseCursors.wait,
        SystemMouseCursors.precise,
        SystemMouseCursors.resizeUpDown,
        SystemMouseCursors.resizeLeftRight,
        SystemMouseCursors.resizeUpLeftDownRight,
        SystemMouseCursors.resizeUpRightDownLeft,
        SystemMouseCursors.move,
        SystemMouseCursors.forbidden,
        SystemMouseCursors.none,
      ]);
      expect(remoteCursor(255), SystemMouseCursors.basic);
    },
  );

  testWidgets(
    'only an interactive full surface applies remote cursor changes under a stationary mouse',
    (tester) async {
      final changes = StreamController<int>.broadcast(sync: true);
      final focus = FocusNode();
      addTearDown(focus.dispose);
      Stream<int> cursorChanges(int viewer) {
        expect(viewer, 7);
        return changes.stream;
      }

      Future<void> showSurface({
        required bool canInput,
        bool preview = false,
      }) => tester.pumpWidget(
        MaterialApp(
          home: RemoteSurface(
            viewer: 7,
            texture: 1,
            generation: 1,
            frameWidth: 800,
            frameHeight: 600,
            focus: focus,
            canInput: canInput,
            onOpenPreview: preview ? () {} : null,
            send: (
              viewer,
              action, {
              generation = 0,
              x = 0,
              y = 0,
              code = 0,
              down = false,
            }) => true,
            cursorChanges: cursorChanges,
          ),
        ),
      );
      await showSurface(canInput: true);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(
        mouse.addPointer(
          location: tester.getCenter(find.byType(RemoteSurface)),
        ),
      );
      MouseCursor? activeCursor() =>
          tester.binding.mouseTracker.debugDeviceActiveCursor(mouse.device);

      changes.add(11);
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.none);

      // Viewing only or opening the session menu disables input for this surface.
      await showSurface(canInput: false);
      expect(activeCursor(), SystemMouseCursors.basic);
      changes.add(1);
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.basic);
      await showSurface(canInput: true);
      expect(activeCursor(), SystemMouseCursors.text);

      await showSurface(canInput: true, preview: true);
      changes.add(11);
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.basic);
      await showSurface(canInput: false, preview: true);
      expect(activeCursor(), SystemMouseCursors.basic);
      await showSurface(canInput: true);
      expect(activeCursor(), SystemMouseCursors.none);
      await tester.sendEventToBinding(mouse.removePointer());
      await tester.pumpWidget(const SizedBox());
      expect(changes.hasListener, isFalse);
      unawaited(changes.close());
    },
  );

  testWidgets(
    'paints a scaled arrow without rebuilding the texture or blocking input',
    (tester) async {
      final changes = StreamController<int>.broadcast(sync: true);
      final remoteClicks = <bool>[];
      final focus = FocusNode();
      addTearDown(focus.dispose);
      Stream<int> cursorChanges(int _) => changes.stream;
      Future<void> showSurface({
        bool scaleCursor = true,
        bool canInput = true,
      }) => tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(devicePixelRatio: 1),
            child: child!,
          ),
          home: RemoteSurface(
            viewer: 7,
            texture: 1,
            generation: 1,
            frameWidth: 1600,
            frameHeight: 800,
            focus: focus,
            canInput: canInput,
            scaleCursor: scaleCursor,
            cursorChanges: cursorChanges,
            send:
                (
                  viewer,
                  action, {
                  generation = 0,
                  x = 0,
                  y = 0,
                  code = 0,
                  down = false,
                }) {
                  if (action == DesktopAction.button) remoteClicks.add(down);
                  return true;
                },
          ),
        ),
      );

      await showSurface();
      final paint = find.byKey(const ValueKey('remote-scaled-cursor'));
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      final origin = tester.getTopLeft(paint);
      final painter = tester.widget<CustomPaint>(paint);
      final texture = tester.element(find.byType(Texture));
      MouseCursor? activeCursor() =>
          tester.binding.mouseTracker.debugDeviceActiveCursor(mouse.device);
      await tester.sendEventToBinding(
        mouse.addPointer(location: origin + const Offset(20, 30)),
      );
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.none);
      expect(
        paint,
        paints
          ..translate(x: 20, y: 30)
          ..scale(x: .75)
          ..path(),
      );
      await tester.sendEventToBinding(
        mouse.hover(origin + const Offset(55, 40)),
      );
      await tester.pump();
      expect(
        paint,
        paints
          ..translate(x: 55, y: 40)
          ..path(),
      );
      expect(tester.widget<CustomPaint>(paint), same(painter));
      await tester.sendEventToBinding(
        mouse.down(origin + const Offset(55, 40)),
      );
      await tester.sendEventToBinding(mouse.up());
      expect(remoteClicks, [true, false]);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(paint, paintsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(paint, paintsNothing);
      await tester.sendEventToBinding(
        mouse.hover(origin + const Offset(55, 40)),
      );
      await tester.pump();
      expect(paint, paints..path());

      // An embedded macOS cursor must not be covered by a second scaled arrow.
      changes.add(11);
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.none);
      expect(paint, findsNothing);
      expect(tester.element(find.byType(Texture)), same(texture));

      changes.add(1);
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.text);
      expect(paint, findsNothing);
      expect(tester.element(find.byType(Texture)), same(texture));
      changes.add(0);
      await tester.pump();
      expect(
        paint,
        paints
          ..translate(x: 55, y: 40)
          ..path(),
      );

      await showSurface(scaleCursor: false);
      expect(activeCursor(), SystemMouseCursors.basic);
      expect(paint, findsNothing);
      await showSurface(canInput: false);
      expect(activeCursor(), SystemMouseCursors.basic);
      expect(paint, findsNothing);
      await showSurface();
      await tester.sendEventToBinding(mouse.hover(const Offset(10, 10)));
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.basic);
      expect(paint, paintsNothing);
      await tester.sendEventToBinding(mouse.removePointer());
      await tester.pumpWidget(const SizedBox());
      unawaited(changes.close());
    },
  );

  testWidgets(
    'uses logical cursor scale at 200% DPR and ignores a hovering pen',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final focus = FocusNode();
      addTearDown(focus.dispose);

      Future<void> showFrame(int width, int height) => tester.pumpWidget(
        MaterialApp(
          home: RemoteSurface(
            viewer: 7,
            texture: 1,
            generation: 1,
            frameWidth: width,
            frameHeight: height,
            focus: focus,
            canInput: true,
            send: (
              viewer,
              action, {
              generation = 0,
              x = 0,
              y = 0,
              code = 0,
              down = false,
            }) => true,
          ),
        ),
      );

      final painter = find.byKey(const ValueKey('remote-scaled-cursor'));
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await showFrame(800, 600);
      await tester.sendEventToBinding(
        mouse.addPointer(location: tester.getCenter(find.byType(Texture))),
      );
      expect(painter, findsNothing);
      expect(
        tester.binding.mouseTracker.debugDeviceActiveCursor(mouse.device),
        SystemMouseCursors.basic,
      );
      await tester.sendEventToBinding(mouse.removePointer());

      await showFrame(1000, 750);
      final point = tester.getTopLeft(painter) + const Offset(40, 40);
      final pen = TestPointer(2, PointerDeviceKind.stylus);
      await tester.sendEventToBinding(pen.addPointer(location: point));
      await tester.sendEventToBinding(pen.hover(point + const Offset(10, 0)));
      await tester.pump();
      expect(painter, paintsNothing);
      await tester.sendEventToBinding(pen.removePointer());

      await tester.sendEventToBinding(mouse.addPointer(location: point));
      await tester.pump();
      expect(
        painter,
        paints
          ..scale(x: .8)
          ..path(),
      );
      await tester.sendEventToBinding(mouse.removePointer());
      await tester.pumpWidget(const SizedBox());
    },
  );
}
