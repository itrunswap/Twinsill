import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/assist/assist_page.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/main.dart';

void main() {
  testWidgets('settings reset action aligns with the right edge of its cards', (
    tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(880, 580));
    await tester.pumpWidget(TwinsillApp(validator: _RecordingValidator()));
    await tester.tap(find.byKey(const ValueKey('workspace-nav-settings')));
    for (final size in [
      const Size(880, 580),
      const Size(1000, 650),
      const Size(1160, 740),
      const Size(1600, 900),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      final reset = find.ancestor(
        of: find.text('恢复默认设置'),
        matching: find.byType(NdButton),
      );
      final general = find.ancestor(
        of: find.text('系统运行'),
        matching: find.byType(NdSectionCard),
      );
      expect(tester.getRect(general).right, tester.getRect(reset).right);
      expect(tester.getSize(general).width, lessThanOrEqualTo(880));
      if (size.width == 1600) expect(tester.getSize(general).width, 880);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('stacks assist cards and aligns the inputs above 40px actions', (
    tester,
  ) async {
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.devicePixelRatio = 1;
    final local = find.byKey(const ValueKey('assist-local-card'));
    final remote = find.byKey(const ValueKey('assist-remote-card'));
    final copy = find.byKey(const ValueKey('assist-copy'));
    final password = find.byKey(const ValueKey('assist-password'));
    final remember = find.byKey(const ValueKey('assist-remember'));
    final files = find.byKey(const ValueKey('assist-connect-files'));
    final connect = find.byKey(const ValueKey('assist-connect'));
    for (final size in const [
      Size(650, 620),
      Size(880, 580),
      Size(1000, 650),
      Size(1280, 740),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(TwinsillApp(validator: _RecordingValidator()));
      for (final mode in ['设备 ID', '局域网直连']) {
        await tester.tap(find.text(mode));
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: remote, matching: find.text('发起远程控制')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: remote, matching: find.text('仅文件传输')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: remote, matching: find.text('仅观看')),
          findsNothing,
        );
        final localBounds = tester.getRect(local);
        final remoteBounds = tester.getRect(remote);
        expect(localBounds.width, remoteBounds.width);
        expect(localBounds.width, lessThanOrEqualTo(880));
        if (size.width == 1280) {
          expect(localBounds.width, 880);
          final modes = find.byType(NdSegmented<AssistMode>);
          expect(tester.getRect(modes).right, localBounds.right);
        }
        expect(localBounds.left, remoteBounds.left);
        expect(
          remoteBounds.top - localBounds.bottom,
          size.height < 640 ? 12 : 16,
        );
        expect(find.descendant(of: local, matching: copy), findsOneWidget);
        final copyBounds = tester.getRect(copy);
        expect(localBounds.contains(copyBounds.topLeft), isTrue);
        expect(localBounds.contains(copyBounds.bottomRight), isTrue);
        expect(copyBounds.bottom, lessThan(remoteBounds.top));
        expect(tester.widget(remote), isA<NdCard>());
        final input = find.byKey(
          ValueKey(mode == '设备 ID' ? 'assist-id' : 'assist-ip'),
        );
        final passwordBounds = tester.getRect(password);
        for (final field in [
          input,
          if (mode == '局域网直连') find.byKey(const ValueKey('assist-port')),
        ]) {
          expect(tester.getRect(field).right, lessThan(passwordBounds.left));
          expect(
            tester.getCenter(field).dy,
            closeTo(passwordBounds.center.dy, 1),
          );
        }
        final actionBounds = tester.getRect(connect);
        expect(actionBounds.top, greaterThan(passwordBounds.bottom));
        for (final action in [remember, files, connect]) {
          expect(tester.getSize(action).height, 40);
          expect(tester.getCenter(action).dy, actionBounds.center.dy);
        }
        expect(
          tester.getRect(remember).right,
          lessThan(tester.getRect(files).left),
        );
        expect(tester.getRect(files).right, lessThan(actionBounds.left));
        final button = tester.widget<NdButton>(connect);
        expect(button.onPressed, isNull);
        final fill = tester.widget<Opacity>(
          find.descendant(of: connect, matching: find.byType(Opacity)),
        );
        expect(fill.opacity, lessThan(.5));
      }
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('preserves ID and LAN drafts while clearing the password', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1120, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final validator = _RecordingValidator();
    await tester.pumpWidget(TwinsillApp(validator: validator));

    final deviceId = find.byKey(const ValueKey('assist-id'));
    final lanAddress = find.byKey(const ValueKey('assist-ip'));
    final port = find.byKey(const ValueKey('assist-port'));
    final password = find.byKey(const ValueKey('assist-password'));
    final connect = find.byKey(const ValueKey('assist-connect'));

    await tester.enterText(deviceId, '012 345 678');
    await tester.enterText(password, 'Vk4jXY');
    await tester.pump();
    expect(validator.deviceIdInput, '012345678');
    expect(tester.widget<NdButton>(connect).onPressed, isNotNull);

    await tester.tap(find.text('局域网直连'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(password).controller!.text, isEmpty);
    await tester.enterText(lanAddress, '[fd00::20]');
    await tester.enterText(port, '0');
    await tester.enterText(password, 'Ab23qR');
    await tester.pump();
    expect(validator.lanInput, ('fd00::20', '0'));
    expect(tester.widget<NdButton>(connect).onPressed, isNull);

    await tester.enterText(port, '49313');
    await tester.pump();
    expect(tester.widget<NdButton>(connect).onPressed, isNotNull);
    await tester.tap(find.text('设备 ID'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(deviceId).controller!.text, '012 345 678');
    expect(tester.widget<TextField>(password).controller!.text, isEmpty);
    await tester.tap(find.text('局域网直连'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(lanAddress).controller!.text, '[fd00::20]');
    expect(tester.widget<TextField>(port).controller!.text, '49313');
  });

  testWidgets('shows an unavailable native core in a narrow window', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(340, 590));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const TwinsillApp(validator: null));
    await tester.tap(find.text('局域网直连'));
    await tester.pumpAndSettle();

    final local = tester.getRect(
      find.byKey(const ValueKey('assist-local-card')),
    );
    final remote = tester.getRect(
      find.byKey(const ValueKey('assist-remote-card')),
    );
    expect(local.width, remote.width);
    expect(local.bottom, lessThan(remote.top));
    final ip = tester.getRect(find.byKey(const ValueKey('assist-ip')));
    final password = tester.getRect(
      find.byKey(const ValueKey('assist-password')),
    );
    final remember = tester.getRect(
      find.byKey(const ValueKey('assist-remember')),
    );
    final button = find.byKey(const ValueKey('assist-connect'));
    expect(ip.bottom, lessThan(password.top));
    expect(password.bottom, lessThan(remember.top));
    expect(remember.bottom, lessThan(tester.getRect(button).top));
    await tester.ensureVisible(button);
    expect(tester.widget<NdButton>(button).onPressed, isNull);
    expect(find.byTooltip('远控核心不可用'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _RecordingValidator implements TargetValidator {
  String? deviceIdInput;
  (String, String)? lanInput;

  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkDeviceId(String id) {
    deviceIdInput = id;
    return id.length == 9 ? null : TargetIssue.deviceId;
  }

  @override
  TargetIssue? checkLan(String address, String port) {
    lanInput = (address, port);
    return int.tryParse(port) == 0 ? TargetIssue.port : null;
  }
}
