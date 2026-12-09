import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/mobile/mobile_home.dart';
import 'package:twinsill_desktop/mobile/mobile_theme.dart';

const _profile = MethodChannel('dev.nexdesk/mobile_profile');

void main() {
  testWidgets('directory errors clear on cancel, dismiss and successful save', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final views = _stubViews(tester);
    const origin = 'https://desk.example.test';
    var failSave = true;
    final saves = <String>[];
    messenger.setMockMethodCallHandler(_profile, (call) async {
      switch (call.method) {
        case 'getDirectory':
          throw PlatformException(code: 'read');
        case 'saveDirectory':
          if (failSave) throw PlatformException(code: 'save');
          saves.add(call.arguments as String);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_profile, null));

    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(find.text('无法读取连接服务设置。'), findsOneWidget);
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(MaterialBanner), findsNothing);

    Future<void> save(Finder settings) async {
      await tester.tap(settings);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), origin);
      await tester.tap(find.text('连接此服务'));
      await tester.pumpAndSettle();
    }

    final settings = find.byTooltip('连接服务设置');
    await save(settings);
    expect(find.text('无法保存连接服务设置。'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(MaterialBanner), findsNothing);

    await save(settings);
    expect(find.text('无法保存连接服务设置。'), findsOneWidget);
    failSave = false;
    await save(find.text('设置'));
    expect(saves, [origin]);
    expect(views, hasLength(1));
    expect(find.byType(MaterialBanner), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('page progress clears and fullscreen keeps the same web view', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 480));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final messenger = tester.binding.defaultBinaryMessenger;
    final views = _stubViews(tester, initialProgress: 28);
    messenger.setMockMethodCallHandler(
      _profile,
      (_) async => 'https://desk.example.test',
    );
    addTearDown(() => messenger.setMockMethodCallHandler(_profile, null));

    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    final view = views.single;
    final progress = find.byType(LinearProgressIndicator);
    expect(tester.widget<LinearProgressIndicator>(progress).value, .28);
    await _reportLoad(messenger, view, null);
    await tester.pumpAndSettle();
    expect(progress, findsNothing);

    await tester.tap(find.byTooltip('全屏显示'));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing);
    expect(views.single, same(view));
    await _reportLoad(messenger, view, 0);
    await tester.pump();
    expect(tester.widget<LinearProgressIndicator>(progress).value, isNull);
    await _reportLoad(messenger, view, 65);
    await tester.pumpAndSettle();
    expect(tester.widget<LinearProgressIndicator>(progress).value, .65);
    await _reportLoad(messenger, view, null);
    await tester.pumpAndSettle();
    expect(progress, findsNothing);

    await tester.tap(find.byTooltip('退出全屏'));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    expect(views.single, same(view));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

Widget _app() =>
    MaterialApp(theme: mobileTheme(Brightness.light), home: const MobileHome());

List<MethodChannel> _stubViews(WidgetTester tester, {int? initialProgress}) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final views = <MethodChannel>[];
  messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
    call,
  ) async {
    if (call.method == 'create') {
      final id = (call.arguments as Map)['id'];
      final channel = MethodChannel('dev.nexdesk/mobile_web/$id');
      views.add(channel);
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'observeLoad') {
          await _reportLoad(messenger, channel, initialProgress);
        }
        return null;
      });
    }
    return null;
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    for (final channel in views) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });
  return views;
}

Future<void> _reportLoad(
  TestDefaultBinaryMessenger messenger,
  MethodChannel view,
  int? progress,
) async {
  await messenger.handlePlatformMessage(
    view.name,
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('loadProgress', progress),
    ),
    (_) {},
  );
}
