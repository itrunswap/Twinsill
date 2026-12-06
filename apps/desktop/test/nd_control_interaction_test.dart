import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/session/cascading_menu.dart';
import 'package:twinsill_desktop/ui/anchored_popover.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

void main() {
  testWidgets(
    'navigation changes selection immediately, with stable type and keyboard focus',
    (tester) async {
      final manager = FocusManager.instance;
      final strategy = manager.highlightStrategy;
      manager.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() => manager.highlightStrategy = strategy);
      const key = ValueKey('navigation');
      const p = NexDeskPalette.porcelain;
      var activations = 0;
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => NdButton(
              key: key,
              variant: NdButtonVariant.navigation,
              active: activations > 0,
              glyph: NdGlyph.desktop,
              onPressed: () => setState(() => activations++),
              child: const Text('设备'),
            ),
          ),
        ),
      );
      final button = find.byKey(key);
      TextStyle label() =>
          DefaultTextStyle.of(tester.element(find.text('设备'))).style;
      expect(label().fontWeight, FontWeight.w400);
      expect(_decoration(tester, button).color, NexDeskPalette.clear);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(button));
      await mouse.down(tester.getCenter(button));
      await tester.pump(const Duration(milliseconds: 130));
      expect(_border(tester, button), Border.all(color: NexDeskPalette.clear));
      await mouse.up();
      await tester.pump();
      expect(activations, 1);
      expect(_decoration(tester, button).color, p.accentSoft);
      expect(label().fontWeight, FontWeight.w400);
      expect(label().color, p.accentText);
      expect(tester.widget<NdIcon>(find.byType(NdIcon)).filled, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(_border(tester, button), Border.all(color: p.borderFocus));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(activations, 2);

      await mouse.down(tester.getCenter(button));
      await tester.pump();
      expect(_border(tester, button), Border.all(color: NexDeskPalette.clear));
      expect(_decoration(tester, button).color, p.accentSoft);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(activations, 3);
      expect(find.byType(InkWell), findsNothing);
      await mouse.removePointer();
    },
  );

  testWidgets('transparent control transitions preserve the target hue', (
    tester,
  ) async {
    const p = NexDeskPalette.porcelain;
    var checked = false;
    await tester.pumpWidget(
      _app(
        StatefulBuilder(
          builder: (context, setState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdButton(
                variant: NdButtonVariant.ghost,
                onPressed: () {},
                child: const Text('悬停'),
              ),
              NdButton(
                variant: NdButtonVariant.danger,
                onPressed: () {},
                child: const Text('删除'),
              ),
              NdCheckbox(
                label: '记住密码',
                value: checked,
                onChanged: (value) => setState(() => checked = value),
              ),
            ],
          ),
        ),
      ),
    );
    void expectIntermediateTint(Color color, Color target) {
      expect(
        color.withValues(alpha: 0),
        isSameColorAs(target.withValues(alpha: 0)),
      );
      expect(color.a, allOf(greaterThan(0), lessThan(target.a)));
    }

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();
    for (final (label, color) in [
      ('悬停', p.bgHover),
      ('删除', p.danger.withValues(alpha: .12)),
    ]) {
      final button = find.widgetWithText(NdButton, label);
      expect(_decoration(tester, button).color, color.withValues(alpha: 0));
      await mouse.moveTo(tester.getCenter(button));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      expectIntermediateTint(_decoration(tester, button).color!, color);
    }
    await mouse.removePointer();

    final box = find.descendant(
      of: find.byType(NdCheckbox),
      matching: find.byType(AnimatedContainer),
    );
    await tester.tap(find.text('记住密码'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 48));
    expectIntermediateTint(_decoration(tester, box).color!, p.accent);
    await tester.pumpAndSettle();
  });

  testWidgets('input padding focuses the same editor without adding a halo', (
    tester,
  ) async {
    const p = NexDeskPalette.porcelain;
    final focus = FocusNode();
    final controller = TextEditingController();
    addTearDown(focus.dispose);
    addTearDown(controller.dispose);
    var suffixClicks = 0;
    const field = ValueKey('field');
    await tester.pumpWidget(
      _app(
        SizedBox(
          width: 230,
          child: NdInput(
            fieldKey: field,
            controller: controller,
            focusNode: focus,
            suffix: NdIconButton(
              glyph: NdGlyph.eye,
              tooltip: '显示内容',
              onPressed: () => suffixClicks++,
            ),
          ),
        ),
      ),
    );

    final input = find.byType(NdInput);
    final idle = _decoration(tester, input);
    expect(idle.border, Border.all(color: p.border));
    final mouse = await tester.startGesture(
      tester.getTopLeft(input) + const Offset(3, 16),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.up();
    await tester.pumpAndSettle();
    expect(focus.hasPrimaryFocus, isTrue);
    final focused = _decoration(tester, input);
    expect((focused.border! as Border).top.color, p.borderFocus);
    expect((idle.border! as Border).dimensions, focused.border!.dimensions);
    expect(focused.boxShadow!.single.color.a, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final halo = _decoration(tester, input).boxShadow!.single;
    expect(halo.color, p.focusHalo);
    expect(halo.spreadRadius, 2);
    await tester.enterText(find.byKey(field), '53980');
    await tester.tap(find.byTooltip('显示内容'));
    await tester.pumpAndSettle();
    expect(controller.text, '53980');
    expect(suffixClicks, 1);
    expect(focus.hasPrimaryFocus, isTrue);
  });

  testWidgets(
    'select anchors focus through pointer, keyboard, Escape and outside taps',
    (tester) async {
      const trigger = ValueKey('select');
      int? selection;
      final changes = <int?>[];
      var outsideClicks = 0;
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 210,
            child: StatefulBuilder(
              builder: (context, setState) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  NdSelect<int?>(
                    key: trigger,
                    value: selection,
                    options: const {null: '不指定', 1: '流畅', 2: '清晰'},
                    onChanged: (value) => setState(() {
                      changes.add(value);
                      selection = value;
                    }),
                  ),
                  const SizedBox(height: 132),
                  NdButton(
                    onPressed: () => outsideClicks++,
                    child: const Text('面板外'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final select = find.byKey(trigger);
      final mouse = await tester.startGesture(
        tester.getCenter(select),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.up();
      await tester.pumpAndSettle();
      final anchor = FocusManager.instance.primaryFocus;
      expect(anchor, isNotNull);
      expect(
        _border(tester, select),
        Border.all(
          color: NexDeskPalette.porcelain.border,
          strokeAlign: BorderSide.strokeAlignInside,
        ),
      );
      expect(_decoration(tester, select).boxShadow!.first.color.a, 0);
      expect(find.text('清晰'), findsOneWidget);
      await tester.tap(find.text('清晰'));
      await tester.pumpAndSettle();
      expect(changes, [2]);
      expect(FocusManager.instance.primaryFocus, same(anchor));
      expect(find.text('不指定'), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(
        _decoration(tester, select).boxShadow!.first.color,
        NexDeskPalette.porcelain.focusHalo,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(changes, [2, 1]);
      expect(FocusManager.instance.primaryFocus, same(anchor));

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('清晰'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('清晰'), findsNothing);
      expect(changes, [2, 1]);
      expect(FocusManager.instance.primaryFocus, same(anchor));

      await tester.tap(select);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不指定'));
      await tester.pumpAndSettle();
      expect(changes, [2, 1, null]);

      await tester.tap(select);
      await tester.pumpAndSettle();
      await tester.tap(find.text('面板外'));
      await tester.pumpAndSettle();
      expect(find.text('清晰'), findsNothing);
      expect(outsideClicks, 1);
    },
  );

  testWidgets('select has one highlight and Enter chooses the hovered option', (
    tester,
  ) async {
    const p = NexDeskPalette.porcelain;
    int? chosen;
    await tester.pumpWidget(
      _app(
        NdSelect<int>(
          width: 200,
          value: 1,
          options: const {1: '第一项', 2: '第二项', 3: '第三项'},
          onChanged: (value) => chosen = value,
        ),
      ),
    );
    await tester.tap(find.byType(NdSelect<int>));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    final second = find.byKey(const ValueKey(2));
    final third = find.byKey(const ValueKey(3));
    expect(_decoration(tester, second).color, p.accentSoft);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(third));
    await tester.pumpAndSettle();
    expect(_decoration(tester, second).color!.a, 0);
    expect(
      _decoration(tester, third).color,
      Color.alphaBlend(p.bgHover, p.accentSoft),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(chosen, 3);
    await mouse.removePointer();
  });

  testWidgets('segmented control aligns with fields in both palettes', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    for (final p in [NexDeskPalette.porcelain, NexDeskPalette.obsidian]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(p.brightness),
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(width: 160, child: NdInput(controller: controller)),
                NdSegmented<int>(
                  value: 1,
                  options: const {1: '自动', 2: '手动'},
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final segment = find.byType(NdSegmented<int>);
      expect(tester.getSize(segment).height, 32);
      expect(
        tester.getSize(segment).height,
        tester.getSize(find.byType(NdInput)).height,
      );
      expect(_border(tester, segment), Border.all(color: p.border));
      final selected = _decoration(tester, find.byKey(const ValueKey(1)));
      expect(selected.color, p.bgElevated);
      if (p.isDark) expect(selected.border, Border.all(color: p.border));
    }
  });

  testWidgets('anchored popovers fit and contain nested selects and menus', (
    tester,
  ) async {
    const viewport = Size(520, 360);
    await tester.binding.setSurfaceSize(viewport);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var opened = 0;
    var closed = 0;
    var outside = 0;
    int? selection;
    var actions = 0;
    await tester.pumpWidget(
      _app(
        Stack(
          children: [
            Positioned(
              left: 24,
              top: 24,
              child: NdButton(
                onPressed: () => outside++,
                child: const Text('外部操作'),
              ),
            ),
            Positioned(
              right: 4,
              bottom: 4,
              child: AnchoredPopover(
                width: 220,
                onOpen: () => opened++,
                onClose: () => closed++,
                anchor: (_, menu) => NdButton(
                  onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                  child: const Text('打开浮层'),
                ),
                panel: (_, _) => Column(
                  spacing: NdSpace.sm,
                  children: [
                    NdSelect<int>(
                      value: 1,
                      options: const {1: '自动适配', 2: '原始像素'},
                      onChanged: (value) => selection = value,
                    ),
                    NdMenu(
                      anchor: (menu) => NdButton(
                        onPressed: menu.toggle,
                        child: const Text('打开菜单'),
                      ),
                      items: [NdMenuItem('菜单操作', onPressed: () => actions++)],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
    final trigger = find.text('打开浮层');
    await tester.tap(trigger);
    await tester.pumpAndSettle();
    final select = find.byType(NdSelect<int>);
    expect(
      tester.getBottomRight(select).dy,
      lessThan(tester.getTopRight(trigger).dy),
    );
    expect(
      tester.getTopRight(select).dx,
      lessThan(viewport.width - NdSpace.sm),
    );
    expect(find.byType(MenuAnchor), findsNothing);
    await tester.tap(select);
    await tester.pumpAndSettle();
    await tester.tap(find.text('原始像素'));
    await tester.pumpAndSettle();
    expect(selection, 2);
    expect(closed, 0);

    await tester.tap(find.text('打开菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('菜单操作'));
    await tester.pumpAndSettle();
    expect(actions, 1);
    expect(closed, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(closed, 1);
    expect(select, findsNothing);

    await tester.tap(trigger);
    await tester.pumpAndSettle();
    expect(opened, 2);
    await tester.tap(find.text('外部操作'));
    await tester.pumpAndSettle();
    expect(closed, 2);
    expect(outside, 0);
  });

  testWidgets('select flips above a low anchor and reveals the active option', (
    tester,
  ) async {
    const trigger = ValueKey('bottom-select');
    int? chosen;
    await tester.pumpWidget(
      _app(
        Stack(
          children: [
            Positioned(
              bottom: 8,
              left: 24,
              child: NdSelect<int>(
                key: trigger,
                width: 170,
                value: 24,
                options: {for (var i = 1; i <= 24; i++) i: '档位 $i'},
                onChanged: (value) => chosen = value,
              ),
            ),
          ],
        ),
      ),
    );
    final select = find.byKey(trigger);
    await tester.tap(select);
    await tester.pumpAndSettle();
    final option = find.byKey(const ValueKey(24)).hitTestable();
    expect(option, findsOneWidget);
    expect(
      tester.getBottomLeft(option).dy,
      lessThan(tester.getTopLeft(select).dy),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(chosen, 23);
  });

  testWidgets('switch press preserves track color before the value changes', (
    tester,
  ) async {
    var toggled = false;
    await tester.pumpWidget(
      _app(
        StatefulBuilder(
          builder: (context, setState) => NdSwitch(
            label: '启动',
            value: toggled,
            onChanged: (value) => setState(() => toggled = value),
          ),
        ),
      ),
    );
    final control = find.byType(NdSwitch);
    final initial = _decoration(tester, control);
    final mouse = await tester.startGesture(
      tester.getCenter(control),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 130));
    expect(_decoration(tester, control), initial);
    expect(toggled, isFalse);
    await mouse.up();
    await tester.pumpAndSettle();
    expect(toggled, isTrue);
    expect(_decoration(tester, control).color, NexDeskPalette.porcelain.accent);
    expect(
      tester.widget<AnimatedAlign>(find.byType(AnimatedAlign)).alignment,
      Alignment.centerRight,
    );
  });

  testWidgets('checkbox, radio and segmented controls update their selection', (
    tester,
  ) async {
    var checked = false;
    var radio = 1;
    var segment = 1;
    final radioChanges = <int>[];
    await tester.pumpWidget(
      _app(
        StatefulBuilder(
          builder: (context, setState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdCheckbox(
                label: '记住密码',
                value: checked,
                onChanged: (value) => setState(() => checked = value),
              ),
              for (var i = 1; i <= 2; i++)
                NdRadio<int>(
                  value: i,
                  groupValue: radio,
                  label: '连接模式 $i',
                  onChanged: (value) => setState(() {
                    radio = value;
                    radioChanges.add(value);
                  }),
                ),
              NdSegmented<int>(
                value: segment,
                options: const {1: '设备 ID', 2: '局域网直连'},
                onChanged: (value) => setState(() => segment = value),
              ),
            ],
          ),
        ),
      ),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(checked, isTrue);
    await tester.tap(find.text('记住密码'));
    await tester.pumpAndSettle();
    expect(checked, isFalse);
    await tester.tap(find.text('连接模式 2'));
    await tester.pumpAndSettle();
    expect(radio, 2);
    await tester.tap(find.text('连接模式 2'));
    await tester.pumpAndSettle();
    expect(radioChanges, [2]);
    await tester.tap(find.text('局域网直连'));
    await tester.pumpAndSettle();
    expect(segment, 2);
    final selected = tester.widget<NdTappable>(
      find.widgetWithText(NdTappable, '局域网直连'),
    );
    expect(selected.selected, isTrue);
    expect(find.byType(InkWell), findsNothing);
  });
}

Widget _app(Widget child) => MaterialApp(
  theme: buildNexDeskTheme(Brightness.light),
  home: Scaffold(body: Center(child: child)),
);

BoxDecoration _decoration(WidgetTester tester, Finder control) =>
    tester
            .widget<DecoratedBox>(
              find
                  .descendant(of: control, matching: find.byType(DecoratedBox))
                  .first,
            )
            .decoration
        as BoxDecoration;

BoxBorder? _border(WidgetTester tester, Finder control) =>
    _decoration(tester, control).border;
