import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/desktop_settings.dart';
import 'package:twinsill_desktop/connection/native_library.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/session_window.dart';
import 'package:twinsill_desktop/main.dart' as app;
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/transfer/file_transfer_window.dart';
import 'package:twinsill_desktop/ui/app_shell.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/brand.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';
import 'package:twinsill_desktop/ui/window_title_bar.dart';
import 'package:twinsill_desktop/wall/wall_window.dart';
import 'package:twinsill_desktop/ui/workspace_sidebar.dart';

void main() {
  test('polished type uses even leading and dark accent text meets AA', () {
    for (final style in [
      NdTextStyle.button,
      NdTextStyle.label,
      NdTextStyle.caption,
      NdTextStyle.body,
      NdTextStyle.heading,
      NdTextStyle.tableHeader,
    ]) {
      expect(style.leadingDistribution, TextLeadingDistribution.even);
    }
    expect(NdTextStyle.heading.height, 1.35);
    expect(NdTextStyle.tableHeader.height, 1.25);
    const p = NexDeskPalette.obsidian;
    expect(p.accentFg, const Color(0xFFFFFFFF));
    for (final fill in [p.accent, p.accentHover]) {
      final contrast =
          (p.accentFg.computeLuminance() + .05) /
          (fill.computeLuminance() + .05);
      expect(contrast, greaterThanOrEqualTo(4.5));
    }
  });

  test('system mode and legacy launch preferences use two palettes', () {
    const initial = WorkspacePreferences();
    expect(initial.themeMode, ThemeMode.system);
    expect(
      NexDeskPalette.resolve(Brightness.dark),
      same(NexDeskPalette.obsidian),
    );
    expect(
      NexDeskPalette.resolve(Brightness.light),
      same(NexDeskPalette.porcelain),
    );

    final preferences = WorkspacePreferences.fromJson({
      'theme_preset': 'warm_paper',
      'theme_mode': 'light',
      'proxy': {'enabled': true},
    });
    expect(preferences.themeMode, ThemeMode.light);
    expect(preferences.toJson().containsKey('theme_preset'), isFalse);

    final launch = SessionWindowLaunch(
      viewer: 1,
      address: '192.168.1.20',
      port: 53980,
      origin: null,
      settings: const DesktopSettings(),
      saved: false,
      preferences: preferences,
    );
    final wire = jsonDecode(launch.encode()) as Map<String, dynamic>;
    final settings = wire['preferences'] as Map;
    expect(settings['theme_mode'], 'light');
    expect(settings.containsKey('theme_preset'), isFalse);
    expect(settings.containsKey('proxy'), isFalse);

    settings['theme_preset'] = 'warm_paper';
    expect(
      SessionWindowLaunch.decode(jsonEncode(wire)).preferences.themeMode,
      ThemeMode.light,
    );
    settings.remove('theme_mode');
    expect(
      SessionWindowLaunch.decode(jsonEncode(wire)).preferences.themeMode,
      ThemeMode.system,
    );
  });

  test(
    'desktop typography provides platform fallbacks and tabular metrics',
    () {
      const textFallback = [
        'HarmonyOS Sans SC',
        'Microsoft YaHei UI',
        'Segoe UI',
        'PingFang SC',
        'Noto Sans CJK SC',
      ];
      for (final style in const [
        NdTextStyle.title,
        NdTextStyle.identifier,
        NdTextStyle.heading,
        NdTextStyle.body,
        NdTextStyle.label,
        NdTextStyle.button,
        NdTextStyle.caption,
        NdTextStyle.tableHeader,
      ]) {
        expect(style.fontFamily, isNull);
        expect(style.fontFamilyFallback, isNull);
      }
      expect(NdTextStyle.caption.fontSize, 12.5);
      for (final (platform, fallback, mono) in const [
        (
          TargetPlatform.windows,
          ['Noto Sans SC', 'Microsoft YaHei UI', 'Segoe UI'],
          ['Cascadia Mono', 'JetBrains Mono', 'Consolas'],
        ),
        (
          TargetPlatform.macOS,
          ['.AppleSystemUIFont', 'PingFang SC'],
          ['SF Mono', 'Menlo'],
        ),
        (
          TargetPlatform.linux,
          ['Noto Sans CJK SC', 'Ubuntu', 'Cantarell'],
          ['JetBrains Mono', 'DejaVu Sans Mono'],
        ),
      ]) {
        final theme = buildNexDeskTheme(Brightness.light, platform: platform);
        final body = theme.textTheme.bodyMedium!;
        expect(body.fontFamily, 'Inter');
        expect(body.fontFamilyFallback, ['HarmonyOS Sans SC', ...fallback]);
        expect(body.fontWeight, FontWeight.w400);
        expect(body.fontSize, 13.5);
        expect(theme.textTheme.titleLarge!.fontFamily, 'Inter');
        expect(theme.textTheme.titleLarge!.fontSize, 18);
        expect(theme.textTheme.titleLarge!.fontWeight, FontWeight.w600);
        expect(NdTextStyle.identifier.fontSize, 24);
        expect(NdTextStyle.identifier.fontWeight, FontWeight.w400);
        expect(NdTextStyle.identifier.letterSpacing, 0.4);
        expect(
          NdTextStyle.identifier.fontFeatures,
          NdTextStyle.tnum.fontFeatures,
        );
        final numbers = NdTextStyle.monospace(platform);
        expect(numbers.fontFamily, mono.first);
        expect(numbers.fontFamilyFallback, [...mono.skip(1), ...textFallback]);
        expect(numbers.fontFeatures, NdTextStyle.tnum.fontFeatures);
      }
    },
  );

  test(
    'embedded fonts take priority before the platform fallback stack',
    () async {
      final manifest = _FontManifestBundle('''
      [
        {"family":"HarmonyOS_Sans_SC","fonts":[{"asset":"assets/fonts/HarmonyOS_Sans_SC_Regular.ttf"}]},
        {"family":"MiSans","fonts":[{"asset":"assets/fonts/MiSans-Regular.ttf","weight":400}]}
      ]
      ''');
      final family = await NdFonts.bundledFamily(bundle: manifest);
      expect(family, 'MiSans');
      final dark = buildNexDeskTheme(
        Brightness.dark,
        platform: TargetPlatform.windows,
        bundledFontFamily: family,
      );
      expect(dark.textTheme.bodyMedium!.fontFamily, 'Inter');
      expect(dark.textTheme.bodyMedium!.fontFamilyFallback, [
        'MiSans',
        'Noto Sans SC',
        'Microsoft YaHei UI',
        'Segoe UI',
      ]);
      expect(
        await NdFonts.bundledFamily(bundle: _FontManifestBundle('[]')),
        isNull,
      );
      expect(
        await NdFonts.bundledFamily(bundle: _FontManifestBundle(null)),
        isNull,
      );
      expect(
        await NdFonts.bundledFamily(bundle: _FontManifestBundle('{')),
        isNull,
      );
      expect(
        await NdFonts.bundledFamily(
          bundle: _FontManifestBundle('''
      [{"family":"HarmonyOS Sans SC","fonts":[{"asset":"assets/fonts/HarmonyOS_Sans_SC_Regular.ttf"}]}]
      '''),
        ),
        'HarmonyOS Sans SC',
      );
    },
  );

  testWidgets('play paints a solid triangle only when filled', (tester) async {
    for (final filled in [false, true]) {
      await tester.pumpWidget(
        Center(
          child: NdIcon(
            NdGlyph.play,
            size: 24,
            color: Colors.black,
            filled: filled,
          ),
        ),
      );
      expect(
        tester.renderObject(find.byType(CustomPaint)),
        paints..path(style: filled ? PaintingStyle.fill : PaintingStyle.stroke),
      );
    }
  });

  testWidgets('regular text and controls inherit the selected font stack', (
    tester,
  ) async {
    final theme = buildNexDeskTheme(
      Brightness.light,
      platform: TargetPlatform.windows,
      bundledFontFamily: 'MiSans',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Column(
            children: [
              const Text('正文', style: NdTextStyle.body),
              NdButton(onPressed: () {}, child: const Text('连接')),
              NdButton(
                variant: NdButtonVariant.navigation,
                active: true,
                onPressed: () {},
                child: const Text('设备'),
              ),
              NdSegmented<bool>(
                value: true,
                options: const {true: '设备 ID', false: '局域网直连'},
                onChanged: (_) {},
              ),
            ],
          ),
        ),
      ),
    );

    for (final label in ['正文', '连接', '设备', '设备 ID', '局域网直连']) {
      final style = tester
          .widget<RichText>(
            find.descendant(
              of: find.text(label),
              matching: find.byType(RichText),
            ),
          )
          .text
          .style!;
      expect(style.fontFamily, 'Inter', reason: label);
      expect(
        style.fontFamilyFallback,
        theme.textTheme.bodyMedium!.fontFamilyFallback,
        reason: label,
      );
    }
  });

  testWidgets('badge, field and buttons fit at 150 percent text size', (
    tester,
  ) async {
    const badge = ValueKey('scaled-badge');
    const input = ValueKey('scaled-input');
    final controller = TextEditingController(text: '远程设备');
    addTearDown(controller.dispose);
    Widget surface(double scale, {int lines = 1}) => MaterialApp(
      theme: buildNexDeskTheme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: Column(
          children: [
            const NdBadge('本设备', key: badge, dot: true),
            NdInput(
              key: input,
              controller: controller,
              lines: lines,
              prefixGlyph: NdGlyph.desktop,
              suffix: NdIconButton(
                glyph: NdGlyph.copy,
                tooltip: '复制',
                size: NdButtonSize.sm,
                onPressed: () {},
              ),
            ),
            for (final size in NdButtonSize.values)
              NdButton(
                key: ValueKey(size),
                size: size,
                onPressed: () {},
                child: const Text('连接设备'),
              ),
          ],
        ),
      ),
    );

    await tester.pumpWidget(surface(1));
    expect(tester.getSize(find.byKey(badge)).height, 20);
    expect(tester.getSize(find.byKey(input)).height, 32);
    for (final size in NdButtonSize.values) {
      expect(tester.getSize(find.byKey(ValueKey(size))).height, size.height);
    }

    await tester.pumpWidget(surface(1.5));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(badge)).height, greaterThan(20));
    expect(tester.getSize(find.byKey(input)).height, greaterThanOrEqualTo(32));
    expect(
      tester.getSize(find.byKey(const ValueKey(NdButtonSize.sm))).height,
      greaterThan(28),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(surface(1.5, lines: 3));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(input)).height, 3 * 20 + 2 * NdSpace.sm);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('light surfaces, badges and selected navigation use fills', (
    tester,
  ) async {
    final theme = buildNexDeskTheme(
      Brightness.light,
      platform: TargetPlatform.windows,
    );
    final p = NexDeskPalette.porcelain;
    const filledCard = ValueKey('filled-card');
    const blueBadge = ValueKey('blue-badge');
    const neutralBadge = ValueKey('neutral-badge');
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Row(
            children: [
              WorkspaceSidebar(
                destination: WorkspaceDestination.devices,
                onSelect: (_) {},
                onCommands: () {},
                compact: false,
                online: false,
                status: '本机已就绪',
                sessions: 0,
                onlineDevices: 0,
                transfers: 0,
                receiverEnabled: false,
                onReceiverChanged: (_) {},
              ),
              const NdCard(
                key: filledCard,
                filled: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    NdBadge('本设备', key: blueBadge, tone: NdBadgeTone.blue),
                    NdBadge('临时密码', key: neutralBadge),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    BoxDecoration decoration(Key key) =>
        tester
                .widget<Container>(
                  find
                      .descendant(
                        of: find.byKey(key),
                        matching: find.byType(Container),
                      )
                      .first,
                )
                .decoration!
            as BoxDecoration;

    expect(theme.scaffoldBackgroundColor, const Color(0xFFFFFFFF));
    expect(p.bgSurface, theme.scaffoldBackgroundColor);
    expect(p.bgSidebar, const Color(0xFFF4F6FA));
    expect(p.text, const Color(0xFF1D2129));
    expect(p.textSecondary, const Color(0xFF4E5969));
    expect(p.textMuted, const Color(0xFF86909C));
    expect(p.accentHover, const Color(0xFF0958D9));
    final card = decoration(filledCard);
    expect(card.color, const Color(0xFFF5F7FA));
    expect(card.border, isNull);
    expect(card.borderRadius, BorderRadius.circular(10));
    final badge = decoration(blueBadge);
    expect(badge.color, const Color(0xFFEBF3FF));
    expect(badge.border, isNull);
    expect(badge.borderRadius, BorderRadius.circular(NdRadius.pill));
    expect(decoration(neutralBadge).color, const Color(0xFFF2F4F7));
    expect(decoration(neutralBadge).border, isNull);

    Finder navPart(String key, Type type) => find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.byType(type),
    );
    const activeNav = 'workspace-nav-devices';
    final background = decoration(const ValueKey(activeNav));
    expect(background.color, badge.color);
    expect(background.border, Border.all(color: NexDeskPalette.clear));
    TextStyle style(String key) => tester
        .widget<DefaultTextStyle>(navPart(key, DefaultTextStyle).first)
        .style;
    final selected = style(activeNav);
    final idle = style('workspace-nav-assist');
    expect(selected.color, const Color(0xFF1677FF));
    expect(selected.fontWeight, FontWeight.w400);
    expect(idle.fontWeight, FontWeight.w400);
    expect(idle.fontSize, 13.5);
    final navIcons = find.descendant(
      of: find.byType(WorkspaceSidebar),
      matching: find.byType(NdIcon),
    );
    final glyphs = tester.widgetList<NdIcon>(navIcons).toList();
    expect(
      glyphs.singleWhere((icon) => icon.glyph == NdGlyph.desktop).filled,
      isTrue,
    );
    expect(
      glyphs.singleWhere((icon) => icon.glyph == NdGlyph.link).filled,
      isFalse,
    );
    final commands = decoration(const ValueKey('workspace-commands'));
    expect(commands.border, Border.all(color: p.borderStrong));
    expect(commands.color, p.bgCard);
    final shortcut =
        tester
                .widget<Container>(
                  find.byKey(const ValueKey('workspace-commands-shortcut')),
                )
                .decoration!
            as BoxDecoration;
    expect(shortcut.color, p.accentSoft);
    expect(shortcut.border, Border.all(color: p.borderStrong));
    expect(tester.widget<Text>(find.text('Ctrl+K')).style!.color, p.text);
    final searchIcon = glyphs.singleWhere(
      (icon) => icon.glyph == NdGlyph.search,
    );
    expect(searchIcon.color, p.accentText);
    expect(
      tester.getCenter(find.text('搜索与命令')).dy,
      closeTo(tester.getCenter(find.text('Ctrl+K')).dy, 1),
    );
    final logo = tester.widget<Image>(
      find.descendant(
        of: find.byType(TwinsillMark),
        matching: find.byType(Image),
      ),
    );
    expect(logo.image, const AssetImage('assets/twinsill.png'));
    expect(find.text(twinsillDisplayName), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'command entry fits enlarged text and stays usable when compact',
    (tester) async {
      var opened = 0;
      Widget sidebar({required bool compact}) => MaterialApp(
        theme: buildNexDeskTheme(
          Brightness.dark,
          platform: compact ? TargetPlatform.macOS : TargetPlatform.windows,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: WorkspaceSidebar(
              destination: WorkspaceDestination.assist,
              onSelect: (_) {},
              onCommands: () => opened++,
              compact: compact,
              online: false,
              status: '本机已就绪',
              sessions: 0,
              onlineDevices: 0,
              transfers: 0,
              receiverEnabled: false,
              onReceiverChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpWidget(sidebar(compact: false));
      final trigger = find.byKey(const ValueKey('workspace-commands'));
      final bounds = tester.getRect(trigger);
      for (final label in ['搜索与命令', 'Ctrl+K']) {
        final text = find.text(label);
        expect(
          tester.renderObject<RenderParagraph>(text).didExceedMaxLines,
          isFalse,
        );
        expect(bounds.contains(tester.getRect(text).topLeft), isTrue);
        expect(bounds.contains(tester.getRect(text).bottomRight), isTrue);
      }
      await tester.tap(trigger);
      expect(opened, 1);

      await tester.pumpWidget(sidebar(compact: true));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(WorkspaceSidebar)).width, 64);
      expect(find.byTooltip('搜索与命令（⌘K）'), findsOneWidget);
      expect(
        tester.widget<NdIconButton>(trigger).variant,
        NdButtonVariant.secondary,
      );
      await tester.tap(trigger);
      expect(opened, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('bundles three static weights for each desktop font', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final manifest =
          jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
      for (final family in [NdFonts.latin, NdFonts.chinese]) {
        final entry = manifest.whereType<Map>().singleWhere(
          (entry) => entry['family'] == family,
        );
        final fonts = (entry['fonts'] as List).whereType<Map>();
        expect(fonts.map((face) => face['weight']), [400, 500, 600]);
        for (final face in fonts) {
          final data = await rootBundle.load(face['asset'] as String);
          expect(data.getUint32(0), 0x00010000);
          final tableOffsets = <int, int>{};
          for (var i = 0; i < data.getUint16(4); i++) {
            final record = 12 + 16 * i;
            tableOffsets[data.getUint32(record)] = data.getUint32(record + 8);
          }
          expect(tableOffsets.containsKey(0x66766172), isFalse); // fvar
          final os2 = tableOffsets[0x4f532f32]!; // OS/2
          expect(data.getUint16(os2 + 4), face['weight']);
        }
      }
      expect(
        await rootBundle.loadString('assets/fonts/LICENSE.txt'),
        contains('Huawei Device'),
      );
    });
  });

  testWidgets('the Windows main shell offers drag, minimize and close only', (
    tester,
  ) async {
    const channel = MethodChannel('dev.nexdesk/window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method != 'isMaximized';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Widget shell(TargetPlatform platform) => MaterialApp(
      theme: buildNexDeskTheme(Brightness.dark, platform: platform),
      home: const AppShell(validator: null),
    );

    await tester.pumpWidget(shell(TargetPlatform.windows));
    await tester.pumpAndSettle();
    const p = NexDeskPalette.obsidian;
    final titleBar = find.byType(WindowTitleBar);
    expect(tester.getSize(titleBar).height, 36);
    expect(
      tester
          .widget<ColoredBox>(
            find
                .descendant(of: titleBar, matching: find.byType(ColoredBox))
                .first,
          )
          .color,
      p.bgShell,
    );
    final dragRegion = find.byKey(const ValueKey('window-drag-region'));
    final side =
        tester
                .widget<DecoratedBox>(
                  find.descendant(
                    of: dragRegion,
                    matching: find.byType(DecoratedBox),
                  ),
                )
                .decoration
            as BoxDecoration;
    expect(side.border, Border(right: BorderSide(color: p.border)));
    await tester.drag(dragRegion, const Offset(80, 0));
    await tester.tap(find.byTooltip('最小化'));
    expect(find.byTooltip('最大化'), findsNothing);
    expect(find.byTooltip('还原窗口'), findsNothing);
    await tester.tap(dragRegion);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(dragRegion);
    await tester.pumpAndSettle();
    expect(calls, ['startDrag', 'minimize']);
    final close = find.byTooltip('关闭窗口');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(close));
    await tester.pumpAndSettle();
    final closeControl = find.descendant(
      of: close,
      matching: find.byType(NdTappable),
    );
    final hover =
        tester
                .widget<DecoratedBox>(
                  find.descendant(
                    of: closeControl,
                    matching: find.byType(DecoratedBox),
                  ),
                )
                .decoration
            as BoxDecoration;
    expect(hover.color, p.danger);
    expect(
      tester
          .widget<NdIcon>(
            find.descendant(of: close, matching: find.byType(NdIcon)),
          )
          .color,
      p.accentFg,
    );
    await tester.tap(close);
    expect(calls.last, 'close');
    await mouse.removePointer();

    for (final platform in [TargetPlatform.macOS, TargetPlatform.linux]) {
      await tester.pumpWidget(shell(platform));
      await tester.pumpAndSettle();
      expect(find.byType(WindowTitleBar), findsNothing);
    }
  });

  testWidgets('work windows delegate maximize, restore and caption actions', (
    tester,
  ) async {
    const channel = MethodChannel('dev.nexdesk/window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method != 'isMaximized';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> notifyMaximized(bool value) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('maximizedChanged', value)),
        null,
      );
      await tester.pump();
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(
          Brightness.dark,
          platform: TargetPlatform.windows,
        ),
        home: const Scaffold(
          body: WindowTitleBar(sidebarWidth: 0, allowMaximize: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('最小化'));
    await tester.tap(find.byTooltip('最大化'));
    await notifyMaximized(true);
    await tester.tap(find.byTooltip('还原窗口'));
    await notifyMaximized(false);
    expect(find.byTooltip('最大化'), findsOneWidget);
    final dragRegion = find.byKey(const ValueKey('window-drag-region'));
    await tester.tap(dragRegion);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(dragRegion);
    await tester.tap(find.byTooltip('关闭窗口'));
    await tester.pumpAndSettle();
    expect(calls, [
      'isMaximized',
      'minimize',
      'toggleMaximize',
      'toggleMaximize',
      'toggleMaximize',
      'close',
    ]);
  });

  test(
    'workspace storage persists mode and accepts old theme keys',
    () async {
      final native = NativeDesktop.tryLoad(NativePreview.tryLoad())!;
      final before = WorkspacePreferences.fromJson(
        await native.local({'operation': 'workspace_preferences'}),
      );
      addTearDown(
        () => native.local({
          'operation': 'save_workspace_preferences',
          'settings': before.toJson(),
        }),
      );
      for (final mode in ThemeMode.values) {
        final ime = mode == ThemeMode.system
            ? RemoteImeMode.remote
            : RemoteImeMode.local;
        final cover = mode == ThemeMode.dark
            ? DeviceCoverStyle.slate
            : DeviceCoverStyle.soft;
        final assist = mode == ThemeMode.light
            ? AssistLayout.split
            : AssistLayout.stacked;
        final devices = mode == ThemeMode.system
            ? DevicesLayout.list
            : DevicesLayout.split;
        await native.local({
          'operation': 'save_workspace_preferences',
          'settings': {
            ...before.withThemeMode(mode).toJson(),
            WorkspacePreferences.deviceCoverStyleKey: cover.name,
            WorkspacePreferences.assistLayoutKey: assist.name,
            WorkspacePreferences.devicesLayoutKey: devices.name,
            'remote_ime_mode': ime.name,
            'unicode_input': mode != ThemeMode.dark,
            'map_windows_modifiers': mode == ThemeMode.light,
            'windows_backspace_key': 'delete',
            'ignored_shortcuts': [
              SessionHotkey(LogicalKeyboardKey.keyJ.keyId, 1).toJson(),
            ],
            'theme_preset': 'warm_paper',
          },
        });
        final reloaded = NativeDesktop.tryLoad(NativePreview.tryLoad())!;
        final value =
            await reloaded.local({'operation': 'workspace_preferences'}) as Map;
        final saved = WorkspacePreferences.fromJson(value);
        expect(value.containsKey('theme_preset'), isFalse);
        expect(saved.themeMode, mode);
        expect(saved.deviceCoverStyle, cover);
        expect(saved.assistLayout, assist);
        expect(saved.devicesLayout, devices);
        expect(saved.remoteImeMode, ime);
        expect(saved.unicodeInput, mode != ThemeMode.dark);
        expect(saved.mapWindowsModifiers, mode == ThemeMode.light);
        expect(saved.windowsModifierKeys.backspace, 'delete');
        expect(saved.ignoredShortcuts, [
          SessionHotkey(LogicalKeyboardKey.keyJ.keyId, 1),
        ]);
        expect(saved.wheelSpeed, before.wheelSpeed);
      }
    },
    skip:
        const String.fromEnvironment('NEXDESK_CORE_LIBRARY').isEmpty ||
        !Platform.environment.containsKey('NEXDESK_DATA_DIR'),
  );

  testWidgets(
    'compact fields, finite button sizes, loading and switch semantics',
    (tester) async {
      final input = TextEditingController();
      addTearDown(input.dispose);
      const field = ValueKey('demo-input');
      const toggle = ValueKey('demo-switch');
      var activations = 0;
      var enabled = false;
      var selected = 30;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(Brightness.dark),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Column(
                children: [
                  for (final size in NdButtonSize.values)
                    NdButton(
                      key: ValueKey(size),
                      size: size,
                      onPressed: () => activations++,
                      child: Text(size.name),
                    ),
                  NdButton(
                    loading: true,
                    onPressed: () => activations++,
                    child: const Text('保存中'),
                  ),
                  NdInput(
                    key: field,
                    controller: input,
                    mono: true,
                    errorText: input.text.isEmpty ? null : '需要有效识别码',
                    onChanged: (_) => setState(() {}),
                  ),
                  NdSelect<int>(
                    value: selected,
                    width: 160,
                    options: const {30: '30 FPS', 60: '60 FPS'},
                    onChanged: (next) => setState(() => selected = next!),
                  ),
                  NdSwitch(
                    key: toggle,
                    value: enabled,
                    label: '共享测试',
                    onChanged: (value) => setState(() => enabled = value),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      for (final size in NdButtonSize.values) {
        expect(tester.getSize(find.byKey(ValueKey(size))).height, size.height);
      }
      expect(tester.getSize(find.byKey(field)).height, 32);
      expect(tester.getSize(find.byKey(toggle)), const Size(32, 18));
      await tester.tap(find.text('保存中'));
      expect(activations, 0);
      await tester.tap(find.byKey(ValueKey(NdButtonSize.md)));
      expect(activations, 1);
      await tester.tap(find.byKey(toggle));
      expect(enabled, isTrue);
      await tester.enterText(find.byType(TextField), '123');
      await tester.pump();
      expect(find.text('需要有效识别码'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).style?.fontFeatures,
        isNotEmpty,
      );
      await tester.tap(find.text('30 FPS'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('60 FPS').last);
      await tester.pump(const Duration(milliseconds: 300));
      expect(selected, 60);
    },
  );

  testWidgets('modal, HUD, table and bounded toast run on the same theme', (
    tester,
  ) async {
    var opens = 0;
    bool? confirmed;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.light),
        home: NdToastOverlay(
          child: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  const NdGlassChip(label: '60 FPS', mono: true),
                  NdDataTable(
                    headings: const ['设备', '延迟'],
                    numericColumns: const {1},
                    rows: [
                      NdTableRow(
                        cells: const [Text('办公室'), Text('12 ms')],
                        onPressed: () => opens++,
                      ),
                    ],
                  ),
                  NdButton(
                    onPressed: () => NdToastOverlay.show(context, '设置已保存'),
                    child: const Text('显示提示'),
                  ),
                  NdButton(
                    onPressed: () async {
                      confirmed = await NdModal.show<bool>(
                        context,
                        builder: (context) => NdModal(
                          title: '确认设置',
                          actions: [
                            NdButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: const Text('应用设置'),
                            ),
                          ],
                          child: const NdBadge(
                            '在线',
                            tone: NdBadgeTone.green,
                            dot: true,
                          ),
                        ),
                      );
                    },
                    child: const Text('打开设置确认'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);
    await tester.tap(find.text('办公室'));
    expect(opens, 1);
    await tester.tap(find.text('显示提示'));
    await tester.pumpAndSettle();
    expect(find.text('设置已保存'), findsOneWidget);
    await tester.pump(NdMotion.toast);
    await tester.pumpAndSettle();
    expect(find.text('设置已保存'), findsNothing);
    await tester.tap(find.text('打开设置确认'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('应用设置'));
    await tester.pumpAndSettle();
    expect(confirmed, isTrue);
  });

  testWidgets('warning toast stays visible under the mouse and animates out', (
    tester,
  ) async {
    const p = NexDeskPalette.obsidian;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexDeskTheme(Brightness.dark),
        home: NdToastOverlay(
          child: Scaffold(
            body: Builder(
              builder: (context) => NdButton(
                onPressed: () => NdToastOverlay.show(
                  context,
                  '警告提示',
                  tone: NdBadgeTone.amber,
                ),
                child: const Text('显示警告'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('显示警告'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<NdIcon>(
            find.byWidgetPredicate(
              (widget) => widget is NdIcon && widget.glyph == NdGlyph.alert,
            ),
          )
          .color,
      p.amberText,
    );
    final warning = find.text('警告提示');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(warning));
    await tester.pump(NdMotion.toast * 2);
    expect(warning, findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pump(NdMotion.toast);
    expect(warning, findsOneWidget);
    await tester.pumpAndSettle();
    expect(warning, findsNothing);
    await mouse.removePointer();
  });

  testWidgets(
    'appearance is configured in settings and follows platform brightness',
    (tester) async {
      const channel = MethodChannel('dev.nexdesk/session_window');
      final messenger = tester.binding.defaultBinaryMessenger;
      final broadcasts = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'themeMode') broadcasts.add(call.arguments);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.binding.setSurfaceSize(const Size(1040, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final platform = tester.binding.platformDispatcher;
      addTearDown(platform.clearPlatformBrightnessTestValue);
      platform.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpWidget(const app.TwinsillApp(validator: _Targets()));
      await tester.pumpAndSettle();
      expect(_palette(tester).bgShell, NexDeskPalette.obsidian.bgShell);
      expect(find.byKey(const ValueKey('workspace-top-bar')), findsNothing);
      expect(
        find.byKey(const ValueKey('workspace-theme-toggle')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('workspace-nav-settings')));
      await tester.pumpAndSettle();
      final appearance = find.byKey(
        const ValueKey('settings-category-appearance'),
      );
      expect(
        tester.widget<NdButton>(appearance).variant,
        NdButtonVariant.navigation,
      );
      await tester.tap(appearance);
      await tester.pump();
      expect(tester.widget<NdButton>(appearance).active, isTrue);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('settings-theme-preset')), findsNothing);
      await tester.tap(find.text('亮色'));
      await tester.pumpAndSettle();
      expect(_palette(tester).bgShell, NexDeskPalette.porcelain.bgShell);
      await tester.tap(find.text('暗色'));
      await tester.pumpAndSettle();
      expect(_palette(tester).bgShell, NexDeskPalette.obsidian.bgShell);
      platform.platformBrightnessTestValue = Brightness.light;
      await tester.tap(find.text('跟随系统'));
      await tester.pumpAndSettle();
      expect(_palette(tester).bgShell, NexDeskPalette.porcelain.bgShell);
      platform.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(_palette(tester).bgShell, NexDeskPalette.obsidian.bgShell);
      expect(broadcasts, ['light', 'dark', 'system']);
    },
  );

  for (final (argument, channelName) in const [
    (SessionWindowLaunch.deckArgument, 'dev.nexdesk/session_window'),
    (SessionWindowLaunch.argument, 'dev.nexdesk/session_window'),
    (FileTransferWindowLaunch.deckArgument, 'dev.nexdesk/file_transfer_window'),
    (WallWindow.argument, 'dev.nexdesk/wall_window'),
  ]) {
    testWidgets(
      '$argument applies live theme messages and follows the system again',
      (tester) async {
        final messenger = tester.binding.defaultBinaryMessenger;
        final channel = MethodChannel(channelName);
        final platform = tester.binding.platformDispatcher;
        final files = argument == FileTransferWindowLaunch.deckArgument;
        final launch = SessionWindowLaunch(
          viewer: 1,
          address: '192.168.1.20',
          port: 53980,
          origin: null,
          settings: const DesktopSettings(),
          saved: false,
          preferences: const WorkspacePreferences().withThemeMode(
            ThemeMode.dark,
          ),
          videoEnabled: !files,
        );
        final wire = switch (argument) {
          WallWindow.argument => WallWindowLaunch(
            preferences: launch.preferences,
          ).encode(),
          FileTransferWindowLaunch.deckArgument => FileTransferWindowLaunch(
            session: launch,
          ).encode(),
          _ => launch.encode(),
        };
        var ready = false;
        rootBundle.evict('FontManifest.json');
        messenger.setMockMessageHandler('flutter/assets', (_) async {
          return ByteData.sublistView(Uint8List.fromList(utf8.encode('[]')));
        });
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method ==
              (argument == WallWindow.argument ? 'wallReady' : 'deckReady')) {
            ready = true;
          }
          return true;
        });
        addTearDown(() {
          rootBundle.evict('FontManifest.json');
          messenger.setMockMessageHandler('flutter/assets', null);
          messenger.setMockMethodCallHandler(channel, null);
          platform.clearPlatformBrightnessTestValue();
          SessionWindow.onCloseRequested(null);
        });
        platform.platformBrightnessTestValue = Brightness.dark;
        await app.main([argument, wire]);
        await tester.pumpAndSettle();
        expect(ready, isTrue);
        expect(
          tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
          ThemeMode.dark,
        );

        Future<void> receive(String mode) async {
          await messenger.handlePlatformMessage(
            channelName,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('themeMode', mode),
            ),
            (_) {},
          );
          await tester.pumpAndSettle();
        }

        bool isDark() => tester.element(find.byType(Scaffold).first).nd.isDark;
        await receive('light');
        expect(isDark(), isFalse);
        await receive('invalid-theme');
        expect(isDark(), isFalse);
        await receive('dark');
        expect(isDark(), isTrue);
        await receive('system');
        expect(
          tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
          ThemeMode.system,
        );
        expect(isDark(), isTrue);
        platform.platformBrightnessTestValue = Brightness.light;
        await tester.pumpAndSettle();
        expect(isDark(), isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      skip: locateCoreLibrary() != null,
    );
  }

  testWidgets(
    'Ctrl+K and command+K filter, navigate, and resolve an IP and ID',
    (tester) async {
      await tester.pumpWidget(const app.TwinsillApp(validator: _Targets()));
      await tester.pumpAndSettle();
      final search = find.descendant(
        of: find.byKey(const ValueKey('nd-command-search')),
        matching: find.byType(TextField),
      );
      await _openPalette(tester, LogicalKeyboardKey.controlLeft);
      await tester.enterText(search, '前往设置');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(NdCommandPalette), findsNothing);
      expect(
        find.byKey(const ValueKey('settings-category-appearance')),
        findsOneWidget,
      );

      await _openPalette(tester, LogicalKeyboardKey.metaLeft);
      await tester.enterText(search, ' [fd00::20] : 49313 ');
      await tester.pump();
      expect(find.text('[fd00::20]:49313'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('远端 IP 与端口'), findsOneWidget);
      expect(find.text('fd00::20'), findsOneWidget);
      expect(find.text('49313'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await _openPalette(tester, LogicalKeyboardKey.metaLeft);
      await tester.enterText(search, '012 345 678');
      await tester.pump();
      expect(find.widgetWithText(NdTappable, '012 345 678'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.byType(NdCommandPalette), findsNothing);
      expect(find.text('012 345 678'), findsOneWidget);
      expect(find.text('记住密码'), findsOneWidget);
      final fields = find.descendant(
        of: find.byType(NdModal),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(1), 'Ab12Cd');
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加并连接'));
      await tester.pumpAndSettle();
      expect(find.text('当前构建未加载远控核心。'), findsOneWidget);
      await tester.pump(NdMotion.toast);
    },
  );

  testWidgets('Enter and IME submit dismiss only the command palette', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('主页')),
      ),
    );
    unawaited(
      navigator.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('当前工作区')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final workspace = find.text('当前工作区');
    final command = NdCommand(
      id: 'action',
      label: '执行命令',
      glyph: NdGlyph.play,
      run: () {},
    );
    final result = NdModal.show<NdCommand>(
      tester.element(workspace),
      builder: (_) => NdCommandPalette(commands: [command]),
    );
    await tester.pumpAndSettle();
    final search = tester.widget<NdSearchInput>(
      find.byKey(const ValueKey('nd-command-search')),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    search.onSubmitted!('');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(await result, same(command));
    expect(find.byType(NdCommandPalette), findsNothing);
    expect(workspace, findsOneWidget);
  });

  testWidgets('command hover moves the single active row used by Enter', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: const Scaffold(body: Text('主页')),
        theme: buildNexDeskTheme(Brightness.light),
      ),
    );
    final commands = [
      for (final label in ['命令一', '命令二', '命令三'])
        NdCommand(id: label, label: label, run: () {}),
    ];
    final result = NdModal.show<NdCommand>(
      tester.element(find.text('主页')),
      builder: (_) => NdCommandPalette(commands: commands),
    );
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    bool selected(String label) => tester
        .widget<NdTappable>(find.widgetWithText(NdTappable, label))
        .selected!;
    expect(selected('命令二'), isTrue);
    await mouse.moveTo(tester.getCenter(find.text('命令三')));
    await tester.pumpAndSettle();
    expect(selected('命令二'), isFalse);
    expect(selected('命令三'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(await result, same(commands.last));
    await mouse.removePointer();
  });

  testWidgets('a lost shortcut key-up does not consume a later plain K', (
    tester,
  ) async {
    await tester.pumpWidget(const app.TwinsillApp(validator: _Targets()));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    expect(find.byType(NdCommandPalette), findsOneWidget);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

    // Update the key state without routing the release to the focus tree.
    HardwareKeyboard.instance.handleKeyEvent(
      const KeyUpEvent(
        physicalKey: PhysicalKeyboardKey.keyK,
        logicalKey: LogicalKeyboardKey.keyK,
        timeStamp: Duration.zero,
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(NdCommandPalette), findsNothing);

    var forwarded = 0;
    KeyEventResult observe(KeyEvent event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.keyK) {
        forwarded++;
      }
      return KeyEventResult.ignored;
    }

    final focus = FocusManager.instance;
    focus.addLateKeyEventHandler(observe);
    addTearDown(() => focus.removeLateKeyEventHandler(observe));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    expect(forwarded, 1);
    expect(find.byType(NdCommandPalette), findsNothing);
    await _openPalette(tester, LogicalKeyboardKey.controlLeft);
  });
}

NexDeskPalette _palette(WidgetTester tester) =>
    tester.element(find.byType(WorkspaceSidebar)).nd;

Future<void> _openPalette(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
  expect(find.byType(NdCommandPalette), findsOneWidget);
}

final class _FontManifestBundle extends CachingAssetBundle {
  _FontManifestBundle(this.manifest);

  final String? manifest;

  @override
  Future<ByteData> load(String key) async {
    final source = manifest;
    if (key != 'FontManifest.json' || source == null) {
      throw FlutterError('Missing asset $key');
    }
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(source)));
  }
}

final class _Targets implements TargetValidator {
  const _Targets();

  @override
  int get defaultLanPort => 53980;

  @override
  TargetIssue? checkDeviceId(String id) =>
      RegExp(r'^\d{9}$').hasMatch(id) ? null : TargetIssue.deviceId;

  @override
  TargetIssue? checkLan(String address, String port) =>
      InternetAddress.tryParse(address) != null && int.tryParse(port) == 49313
      ? null
      : TargetIssue.address;
}
