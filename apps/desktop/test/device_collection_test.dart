import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

void main() {
  testWidgets(
    'LAN tags inherit slate contrast and capsule text can grow past 27 px',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexDeskTheme(Brightness.light),
          home: const Scaffold(
            body: NdDeviceCoverScope(
              style: DeviceCoverStyle.slate,
              child: Column(
                children: [
                  NdDeviceCover(
                    os: 'linux',
                    isLan: true,
                    online: true,
                    height: 70,
                    statusLabel: '在线',
                    statusTone: NdBadgeTone.green,
                    topTrailing: NdDeviceTag('局域网'),
                  ),
                  MediaQuery(
                    data: MediaQueryData(textScaler: TextScaler.linear(2.5)),
                    child: NdQuickConnectCapsule(
                      onControl: null,
                      onFiles: null,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final tags = find.byType(NdDeviceTag);
      Color? fill(Finder tag) {
        final surface = find
            .descendant(of: tag, matching: find.byType(Container))
            .first;
        return (tester.widget<Container>(surface).decoration! as BoxDecoration)
            .color;
      }

      expect(tags, findsNWidgets(2));
      expect(fill(tags.first), const Color(0xEBFFFFFF));
      expect(fill(tags.last), fill(tags.first));
      final text = tester.getRect(find.text('远控'));
      final capsule = tester.getRect(find.byType(NdQuickConnectCapsule));
      expect(text.height, greaterThan(27));
      expect(capsule.height, greaterThanOrEqualTo(text.height));
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'legacy and unknown appearance preferences normalize to stable wire values',
    () {
      for (final prefs in [
        const WorkspacePreferences(),
        WorkspacePreferences.fromJson({'theme_mode': 'dark'}),
        WorkspacePreferences.fromJson({
          'device_cover_style': 'unknown',
          'assist_layout': null,
          'devices_layout': 1,
        }),
      ]) {
        expect(prefs.deviceCoverStyle, DeviceCoverStyle.soft);
        expect(prefs.assistLayout, AssistLayout.stacked);
        expect(prefs.devicesLayout, DevicesLayout.split);
        final json = prefs.toJson();
        expect(json['device_cover_style'], 'soft');
        expect(json['assist_layout'], 'stacked');
        expect(json['devices_layout'], 'split');
      }
    },
  );

  testWidgets(
    'device cards retain empty columns in the last row and respect both breakpoints',
    (tester) async {
      for (final (width, columns) in [
        (720.0, 3),
        (568.0, 3),
        (567.9, 2),
        (380.0, 2),
        (379.9, 1),
      ]) {
        expect(ndDeviceGridColumns(width), columns);
        for (final count in [1, 2, 4]) {
          await tester.pumpWidget(
            MaterialApp(
              home: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: NdDeviceCollection(
                    nested: count != 4,
                    listView: false,
                    itemCount: count,
                    itemBuilder: (_, i, list) {
                      expect(list, isFalse);
                      return SizedBox(key: ValueKey(i), height: 64);
                    },
                  ),
                ),
              ),
            ),
          );
          final inset = count == 4 ? 2.0 : 0.0;
          final cell =
              (width - 2 * inset - NdSpace.sm * (columns - 1)) / columns;
          for (var i = 0; i < count; i++) {
            final rect = tester.getRect(find.byKey(ValueKey(i)));
            expect(rect.width, closeTo(cell, .001));
            expect(
              rect.left,
              closeTo(inset + (cell + NdSpace.sm) * (i % columns), .001),
            );
            expect(
              rect.top,
              (count == 4 ? 2 : 0) + (64 + NdSpace.sm) * (i ~/ columns),
            );
          }
        }
      }
    },
  );

  testWidgets(
    'the cover follows its scope, permits local previews and keeps offline contrast',
    (tester) async {
      Future<void> render({
        DeviceCoverStyle? style,
        DeviceCoverStyle? scope,
        String? os = 'windows',
        bool online = true,
        Brightness brightness = Brightness.light,
      }) async {
        final cover = NdDeviceCover(
          style: style,
          os: os,
          isLan: false,
          online: online,
          height: 62,
          statusLabel: online ? '在线' : '离线',
          statusTone: online ? NdBadgeTone.green : NdBadgeTone.neutral,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(brightness),
            home: Scaffold(
              body: scope == null
                  ? cover
                  : NdDeviceCoverScope(style: scope, child: cover),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      List<Color> gradient() {
        final container = tester.widget<Container>(
          find
              .descendant(
                of: find.byType(NdDeviceCover),
                matching: find.byType(Container),
              )
              .first,
        );
        return ((container.decoration! as BoxDecoration).gradient!
                as LinearGradient)
            .colors;
      }

      await render();
      expect(gradient(), const [Color(0xFFEDF4FF), Color(0xFFDCEBFF)]);
      for (final (os, start, end) in [
        ('windows', 0xFF1E3A5F, 0xFF172A46),
        ('macos', 0xFF334155, 0xFF1E293B),
        ('linux', 0xFF11423B, 0xFF0B2E29),
        (null, 0xFF273449, 0xFF1A2332),
      ]) {
        await render(scope: DeviceCoverStyle.slate, os: os);
        expect(gradient(), [Color(start), Color(end)]);
        expect(
          tester.widget<NdDeviceTag>(find.byType(NdDeviceTag)).highContrast,
          isTrue,
        );
        final watermark = tester.widget<NdIcon>(find.byType(NdIcon).first);
        expect(watermark.color, Colors.white.withValues(alpha: .085));
      }
      await render(scope: DeviceCoverStyle.slate, style: DeviceCoverStyle.soft);
      expect(gradient(), const [Color(0xFFEDF4FF), Color(0xFFDCEBFF)]);
      await render(
        scope: DeviceCoverStyle.soft,
        style: DeviceCoverStyle.slate,
        online: false,
      );
      expect(gradient(), const [Color(0xFF5C6470), Color(0xFF474F5B)]);
      expect(
        tester.widget<Text>(find.text('Windows')).style?.color,
        const Color(0xFFF8FAFC).withValues(alpha: .92),
      );
      await render(
        scope: DeviceCoverStyle.slate,
        brightness: Brightness.dark,
        online: false,
      );
      expect(gradient(), const [Color(0xFF343B46), Color(0xFF272D36)]);
      expect(
        tester.widget<Text>(find.text('Windows')).style?.color,
        const Color(0xFFE2E8F0).withValues(alpha: .86),
      );
    },
  );

  testWidgets(
    'a narrow collection toolbar wraps and keeps both view buttons accessible',
    (tester) async {
      final search = TextEditingController();
      addTearDown(search.dispose);
      final changes = <bool>[];
      for (final width in [400.0, 212.0]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildNexDeskTheme(Brightness.light),
            home: Scaffold(
              body: SizedBox(
                width: width,
                child: NdDeviceCollectionToolbar(
                  filters: const [Text('筛选')],
                  search: NdSearchInput(controller: search),
                  viewMode: NdViewModeToggle(
                    listView: false,
                    onChanged: changes.add,
                  ),
                ),
              ),
            ),
          ),
        );
        expect(
          tester.getTopLeft(find.byType(NdSearchInput)).dy,
          greaterThan(tester.getBottomLeft(find.text('筛选')).dy),
        );
        await tester.tap(find.byTooltip('列表视图'));
        await tester.tap(find.byTooltip('卡片视图'));
        expect(tester.takeException(), isNull);
      }
      expect(changes, [true, false, true, false]);
    },
  );
}
