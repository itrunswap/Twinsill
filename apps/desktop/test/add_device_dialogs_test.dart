import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/add_device_dialogs.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/lan/connection_password.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

class _Validator implements TargetValidator {
  @override
  int get defaultLanPort => 53980;
  @override
  TargetIssue? checkDeviceId(String id) =>
      id == '731048295' ? null : TargetIssue.deviceId;
  @override
  TargetIssue? checkLan(String address, String port) =>
      ['192.168.1.108', 'fd00::1'].contains(address) &&
          (int.tryParse(port) ?? 0) > 0
      ? null
      : TargetIssue.address;
}

const _office = RecentDevice(
  endpoint: '731048295 · https://office.test',
  address: '731048295',
  origin: 'https://office.test',
  port: 0,
  label: '绘图室',
  hostName: 'Studio-PC',
  hostOs: 'windows',
  remembered: true,
  group: '设计组',
);
const _unnamed = RecentDevice(
  endpoint: '832000111 · https://office.test',
  address: '832000111',
  origin: 'https://office.test',
  port: 0,
  label: '832 000 111',
  hostOs: 'linux',
  remembered: true,
);
const _choices = [
  RecentDeviceChoice(device: _office, online: true),
  RecentDeviceChoice(device: _unnamed, online: false),
  RecentDeviceChoice(
    device: RecentDevice(
      address: '192.168.1.108',
      port: 53980,
      endpoint: '192.168.1.108:53980',
      label: '会议室',
      hostOs: 'macos',
      remembered: true,
    ),
    disabledReason: '已在屏幕墙',
  ),
];

Future<void> _show(
  WidgetTester tester,
  Widget dialog, {
  ValueChanged<AddDeviceSelection?>? onResult,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: nexdeskTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (context) => NdButton(
            onPressed: () async {
              final value = await NdModal.show<AddDeviceSelection>(
                context,
                builder: (_) => dialog,
              );
              onResult?.call(value);
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

Finder _field(int index) => find.byType(TextField).at(index);
String _value(WidgetTester tester, int index) =>
    tester.widget<TextField>(_field(index)).controller!.text;
NdButton _button(WidgetTester tester, String label) =>
    tester.widget<NdButton>(find.widgetWithText(NdButton, label));

void main() {
  testWidgets('a keyboard paste is retired by an intervening ID edit', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final read = Completer<void>();
    var reading = false;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reading = true;
      await read.future;
      return {'text': '731-048-295'};
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _show(tester, AddDeviceDialog(validator: _Validator()));
    await tester.tap(_field(0));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(reading, isTrue);
    await tester.enterText(_field(0), '832000111');
    read.complete();
    await tester.pumpAndSettle();
    expect(_value(tester, 0), '832 000 111');
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('standard paste and trailing invitation', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    String clipboard = '731-048-295';
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? {'text': clipboard} : null,
    );
    await _show(tester, AddDeviceDialog(validator: _Validator()));
    await tester.tap(_field(0));
    await tester.pumpAndSettle();
    for (final sample in ['731-048-295', '731048295\nAb12Cd', '731 048 295']) {
      clipboard = sample;
      await tester
          .state<EditableTextState>(find.byType(EditableText).first)
          .pasteText(SelectionChangedCause.keyboard);
      await tester.pumpAndSettle();
      expect(_value(tester, 0), '731 048 295');
      await tester.enterText(_field(0), '');
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final scenario in ['typing', 'two pastes', 'switch back', 'port']) {
    testWidgets('a late paste cannot overwrite $scenario', (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final gate = Completer<void>();
      var reads = 0;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method != 'Clipboard.getData') return null;
        if (++reads == 1) {
          await gate.future;
          return {
            'text': scenario == 'port' ? '192.168.1.1:50000' : '731048295',
          };
        }
        return {'text': '832000111'};
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _show(
        tester,
        AddDeviceDialog(
          validator: _Validator(),
          initialLan: scenario == 'port',
        ),
      );
      await tester.tap(find.byTooltip('粘贴'));
      await tester.pump();
      switch (scenario) {
        case 'typing':
          await tester.enterText(_field(0), '832000111');
        case 'two pastes':
          await tester.tap(find.byTooltip('粘贴'));
        case 'switch back':
          await tester.tap(find.text('局域网 IP'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('设备 ID').first);
        case 'port':
          await tester.enterText(_field(1), '54123');
      }
      await tester.pumpAndSettle();
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        _value(tester, 0),
        ['typing', 'two pastes'].contains(scenario) ? '832 000 111' : '',
      );
      if (scenario == 'port') expect(_value(tester, 1), '54123');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final query in ['832000', '无匹配结果']) {
    testWidgets(
      'single picker drops a hidden target when filtering by $query',
      (tester) async {
        AddDeviceSelection? selected;
        await _show(
          tester,
          const RecentDevicePickerDialog(choices: _choices, multiSelect: false),
          onResult: (value) => selected = value,
        );
        await tester.tap(find.text('绘图室'));
        await tester.enterText(_field(0), 'studio-pc');
        await tester.pumpAndSettle();
        expect(_button(tester, '添加并连接').onPressed, isNotNull);
        await tester.enterText(_field(0), query);
        await tester.pumpAndSettle();
        expect(find.text('绘图室'), findsNothing);
        expect(_button(tester, '添加并连接').onPressed, isNull);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(selected, isNull);
        await tester.enterText(_field(0), '');
        await tester.pumpAndSettle();
        expect(_button(tester, '添加并连接').onPressed, isNull);
        await tester.tap(find.text('832 000 111'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('添加并连接'));
        await tester.pumpAndSettle();
        expect(selected?.recent, [_unnamed]);
      },
    );
  }

  testWidgets(
    'a long list scrolls within the minimum wall size while the group and footer remain visible',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(720, 460));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _show(
        tester,
        RecentDevicePickerDialog(
          showGroup: true,
          choices: [
            for (var i = 1; i < 23; i++)
              RecentDeviceChoice(
                device: RecentDevice(
                  label: '电脑 $i',
                  endpoint: '192.168.1.$i:53980',
                  address: '192.168.1.$i',
                  port: 53980,
                  remembered: true,
                ),
              ),
          ],
        ),
      );
      expect(_field(1).hitTestable(), findsOneWidget);
      await tester.drag(find.byType(ListView), const Offset(0, -1500));
      await tester.pumpAndSettle();
      expect(find.text('电脑 22').hitTestable(), findsOneWidget);
      expect(_field(0).hitTestable(), findsOneWidget);
      expect(find.text('取消').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.binding.setSurfaceSize(const Size(560, 350));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'address tabs align, preserve group and remember but clear password and security',
    (tester) async {
      AddDeviceSelection? result;
      await _show(
        tester,
        AddDeviceDialog(validator: _Validator(), defaultPort: 50100),
        onResult: (selection) => result = selection,
      );
      final bounds = tester.getRect(find.byType(Dialog));
      expect(_button(tester, '添加并连接').onPressed, isNull);
      await tester.enterText(_field(0), '731048295');
      expect(_value(tester, 0), '731 048 295');
      await tester.enterText(_field(1), 'Ab12Cd');
      await tester.pumpAndSettle();
      expect(find.byType(SecurityPasswordChoice), findsOneWidget);
      expect(tester.widget<TextField>(_field(1)).obscureText, isTrue);
      await tester.tap(find.byTooltip('显示密码'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_field(1)).obscureText, isFalse);
      await tester.tap(find.text('用安全密码验证'));
      await tester.tap(find.text('记住密码'));
      await tester.enterText(_field(2), 'A\u0001\u0080${'组' * 52}');
      await tester.pump();
      expect(_value(tester, 2), 'A${'组' * 39}');
      await tester.enterText(_field(2), '  设计组  ');
      await tester.tap(find.text('局域网 IP'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(Dialog)), bounds);
      expect(_value(tester, 1), '50100');
      expect(_value(tester, 2), isEmpty);
      expect(_value(tester, 3), '  设计组  ');
      expect(tester.widget<NdCheckbox>(find.byType(NdCheckbox)).value, isFalse);
      expect(find.byType(SecurityPasswordChoice), findsNothing);
      expect(tester.widget<TextField>(_field(2)).obscureText, isTrue);
      await tester.enterText(_field(0), '192.168.1.108:54001');
      expect(_value(tester, 0), '192.168.1.108');
      expect(_value(tester, 1), '54001');
      await tester.enterText(_field(0), '[fd00::1]:53980');
      expect(_value(tester, 0), 'fd00::1');
      expect(_value(tester, 1), '53980');
      await tester.enterText(_field(2), 'Ab12Cd');
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SecurityPasswordChoice>(find.byType(SecurityPasswordChoice))
            .value,
        isFalse,
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(result?.group, '设计组');
      expect(result?.input?.remember, isFalse);
      expect(jsonDecode(jsonEncode(result!.toRequests())), [
        {
          'address': 'fd00::1',
          'port': 53980,
          'lan': true,
          'group': '设计组',
          'code': 'Ab12Cd',
          'security': false,
          'remember': false,
        },
      ]);
    },
  );

  testWidgets(
    'paste sanitizes invitations and preserves fields when clipboard data is unavailable',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      Object? clipboard;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method != 'Clipboard.getData') return null;
        if (clipboard case final Exception error) throw error;
        return clipboard == null ? null : {'text': clipboard};
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _show(tester, AddDeviceDialog(validator: _Validator()));
      Future<void> paste(Object? value) async {
        clipboard = value;
        await tester.tap(find.byTooltip('粘贴'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await paste('设备 ID：731-048-295');
      expect(_value(tester, 0), '731 048 295');
      await paste('832000111\nAb12Cd');
      expect(_value(tester, 0), '832 000 111');
      expect(_value(tester, 1), isEmpty);
      await paste('  731048295000 ');
      expect(_value(tester, 0), '731 048 295');
      await paste('123-456\r\nAb12Cd');
      expect(_value(tester, 0), '123 456');
      for (final unavailable in [
        '无设备代码',
        null,
        '',
        ' \r\n\t ',
        PlatformException(code: 'clipboard-busy'),
        MissingPluginException(),
      ]) {
        await paste(unavailable);
        expect(_value(tester, 0), '123 456');
      }

      await tester.tap(find.text('局域网 IP'));
      await tester.pumpAndSettle();
      await paste('192.168.1.108:54444');
      await paste('  \n ');
      await paste(PlatformException(code: 'clipboard-denied'));
      expect(_value(tester, 0), '192.168.1.108');
      expect(_value(tester, 1), '54444');
      await paste('${'x' * 101}:54321');
      expect(_value(tester, 0), 'x' * 100);
      expect(_value(tester, 1), '54444');
    },
  );

  testWidgets('address prefill is consumed on first entry only', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: const Scaffold(),
      ),
    );
    for (final entry in [AddDeviceEntry.id, AddDeviceEntry.lan]) {
      final result = showAddDeviceFlow(
        tester.element(find.byType(Scaffold)),
        destination: AddDeviceDestination.wall,
        initial: entry,
        initialAddress: entry == AddDeviceEntry.id
            ? '731048295'
            : '192.168.1.108',
        validator: _Validator(),
      );
      await tester.pumpAndSettle();
      expect(
        _value(tester, 0),
        entry == AddDeviceEntry.id ? '731 048 295' : '192.168.1.108',
      );
      await tester.tap(find.text('← 从近期连接选择'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通过 ID / IP 添加 →'));
      await tester.pumpAndSettle();
      expect(_value(tester, 0), isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }
  });

  testWidgets('clipboard, disabled saving and switch link', (tester) async {
    var switches = 0;
    var clipboard = '731 048 295';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _show(
      tester,
      AddDeviceDialog(
        validator: _Validator(),
        allowRememberPassword: false,
        onSwitchToRecent: () => switches++,
      ),
    );
    await tester.tap(find.byTooltip('粘贴'));
    await tester.pumpAndSettle();
    expect(_value(tester, 0), '731 048 295');
    final remember = tester.widget<NdCheckbox>(find.byType(NdCheckbox));
    expect(remember.value, isFalse);
    expect(remember.onChanged, isNull);
    await tester.tap(find.text('局域网 IP'));
    await tester.pumpAndSettle();
    clipboard = '[fd00::1]:52345';
    await tester.tap(find.byTooltip('粘贴'));
    await tester.pumpAndSettle();
    expect(_value(tester, 0), 'fd00::1');
    expect(_value(tester, 1), '52345');
    await tester.tap(find.text('← 从近期连接选择'));
    expect(switches, 1);
  });

  testWidgets(
    'picker searches identity and groups, toggles filtered rows and skips disabled rows',
    (tester) async {
      AddDeviceSelection? result;
      await _show(
        tester,
        RecentDevicePickerDialog(
          choices: _choices,
          showGroup: true,
          submitLabelBuilder: (n) => '添加 ($n)',
        ),
        onResult: (value) => result = value,
      );
      expect(_button(tester, '添加 (0)').onPressed, isNull);
      expect(find.text('待添加 0 / 2'), findsOneWidget);
      expect(find.text('832 000 111'), findsOneWidget);
      for (final glyph in [NdGlyph.windows, NdGlyph.terminal, NdGlyph.laptop]) {
        expect(
          find.byWidgetPredicate((w) => w is NdIcon && w.glyph == glyph),
          findsOneWidget,
        );
      }
      await tester.tap(find.text('会议室'));
      await tester.pump();
      expect(find.text('待添加 0 / 2'), findsOneWidget);
      for (final query in ['studio', '绘图', '731048', '设计组']) {
        await tester.enterText(_field(0), query);
        await tester.pumpAndSettle();
        expect(find.text('绘图室'), findsOneWidget);
        expect(find.text('832 000 111'), findsNothing);
      }
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(find.text('待添加 1 / 2'), findsOneWidget);
      await tester.enterText(_field(0), '192.168.');
      await tester.pumpAndSettle();
      expect(find.text('已在屏幕墙'), findsOneWidget);
      await tester.enterText(_field(0), '');
      await tester.pumpAndSettle();
      expect(find.text('待添加 1 / 2'), findsOneWidget);
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(find.text('待添加 2 / 2'), findsOneWidget);
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(find.text('待添加 0 / 2'), findsOneWidget);
      await tester.tap(find.text('832 000 111'));
      await tester.tap(find.text('绘图室'));
      await tester.enterText(_field(1), '  研发  ');
      await tester.pump();
      await tester.tap(find.text('添加 (2)'));
      await tester.pumpAndSettle();
      expect(result?.recent, [_unnamed, _office]);
      expect(result?.toRequests().map((r) => r['group']), ['研发', '研发']);
      expect(result?.toRequests().any((r) => r.containsKey('code')), isFalse);
    },
  );

  testWidgets(
    'filtering changes select-all scope but never the total eligible count',
    (tester) async {
      AddDeviceSelection? result;
      await _show(
        tester,
        const RecentDevicePickerDialog(choices: _choices),
        onResult: (value) => result = value,
      );
      NdCheckbox all() =>
          tester.widget<NdCheckbox>(find.widgetWithText(NdCheckbox, '全选'));
      await tester.tap(find.text('绘图室'));
      await tester.enterText(_field(0), '832000');
      await tester.pumpAndSettle();
      expect(find.text('待添加 1 / 2'), findsOneWidget);
      expect(all().value, isFalse);
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(all().value, isTrue);
      expect(find.text('待添加 2 / 2'), findsOneWidget);
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(find.text('待添加 1 / 2'), findsOneWidget);
      for (final query in ['无匹配项', '会议室']) {
        await tester.enterText(_field(0), query);
        await tester.pumpAndSettle();
        expect(find.text('待添加 1 / 2'), findsOneWidget);
        expect(all().value, isFalse);
        expect(all().onChanged, isNull);
      }
      await tester.tap(find.text('添加并连接'));
      await tester.pumpAndSettle();
      expect(result?.recent, [_office]);
    },
  );

  testWidgets(
    'single picker replaces selection and supports the address link',
    (tester) async {
      AddDeviceSelection? result;
      var switches = 0;
      await _show(
        tester,
        RecentDevicePickerDialog(
          choices: _choices,
          multiSelect: false,
          onSwitchToAddress: () => switches++,
        ),
        onResult: (value) => result = value,
      );
      expect(find.text('全选'), findsNothing);
      expect(find.text('分组'), findsNothing);
      await tester.tap(find.text('通过 ID / IP 添加 →'));
      expect(switches, 1);
      await tester.tap(find.text('绘图室'));
      await tester.pump();
      await tester.tap(find.text('832 000 111'));
      await tester.pump();
      await tester.tap(find.text('添加并连接'));
      await tester.pumpAndSettle();
      expect(result!.recent.single, _unnamed);
      expect(result!.toRequests().single.containsKey('group'), isFalse);
    },
  );

  testWidgets(
    'dropdown has three single-line actions and stays closed at capacity',
    (tester) async {
      final choices = <AddDeviceEntry>[];
      Widget page(bool full) => MaterialApp(
        theme: nexdeskTheme(Brightness.light),
        home: Scaffold(
          body: AddDeviceDropdown(disabled: full, onSelected: choices.add),
        ),
      );
      await tester.pumpWidget(page(false));
      const titles = ['通过设备 ID 添加', '通过局域网 IP 添加', '从近期连接添加'];
      for (final title in titles) {
        await tester.tap(find.text('添加设备'));
        await tester.pumpAndSettle();
        for (final item in titles) {
          expect(tester.widget<Text>(find.text(item)).maxLines, 1);
          expect(
            tester.widget<Text>(find.text(item)).overflow,
            TextOverflow.ellipsis,
          );
        }
        await tester.tap(find.text(title));
        await tester.pumpAndSettle();
      }
      expect(choices, AddDeviceEntry.values);
      await tester.pumpWidget(page(true));
      expect(_button(tester, '添加设备').onPressed, isNull);
      await tester.tap(find.text('添加设备'));
      await tester.pumpAndSettle();
      expect(find.text(titles.first), findsNothing);
    },
  );
}
