import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

void main() {
  for (final brightness in Brightness.values) {
    Widget frame(Widget child) => MaterialApp(
      theme: nexdeskTheme(brightness),
      home: Scaffold(body: Center(child: child)),
    );

    testWidgets(
      'breadcrumb ancestors navigate and long paths scroll in $brightness',
      (tester) async {
        var selected = false;
        await tester.pumpWidget(
          frame(
            SizedBox(
              width: 230,
              child: NdBreadcrumb(
                items: [
                  NdBreadcrumbItem(
                    label: '共享目录',
                    onPressed: () => selected = true,
                  ),
                  const NdBreadcrumbItem(label: '很长很长的目录名称'),
                  const NdBreadcrumbItem(label: '报告'),
                ],
              ),
            ),
          ),
        );
        expect(
          tester.widget<Text>(find.text('报告')).style?.fontWeight,
          FontWeight.w600,
        );
        final scroll = tester.widget<SingleChildScrollView>(
          find.byType(SingleChildScrollView),
        );
        expect(scroll.scrollDirection, Axis.horizontal);
        await tester.drag(find.byType(NdBreadcrumb), const Offset(202, 0));
        await tester.pumpAndSettle();
        await tester.tap(find.text('共享目录'));
        expect(selected, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'empty state and collapsed drawer remain usable in $brightness',
      (tester) async {
        var connected = 0;
        await tester.pumpWidget(
          frame(
            NdEmptyState(
              glyph: NdGlyph.desktop,
              title: '暂无设备',
              description: '连接后即可继续',
              actions: [
                NdButton(onPressed: () => connected++, child: const Text('连接')),
              ],
            ),
          ),
        );
        expect(find.text('连接后即可继续'), findsOneWidget);
        await tester.tap(find.text('连接'));
        expect(connected, 1);

        var expanded = false;
        await tester.pumpWidget(
          frame(
            SizedBox(
              width: 340,
              child: StatefulBuilder(
                builder: (_, update) => NdCollapsiblePanel(
                  title: const Text('传输任务'),
                  summary: const Text('3 项进行中'),
                  expanded: expanded,
                  onToggle: () => update(() => expanded = !expanded),
                  trailing: const Text('选项'),
                  maxBodyHeight: 88,
                  child: const SizedBox(height: 230, child: Text('任务列表')),
                ),
              ),
            ),
          ),
        );
        expect(find.text('任务列表'), findsNothing);
        await tester.tap(find.text('传输任务'));
        await tester.pumpAndSettle();
        expect(find.text('任务列表'), findsOneWidget);
        expect(
          tester.getSize(find.byType(SingleChildScrollView)).height,
          lessThanOrEqualTo(88),
        );
        await tester.tap(find.text('传输任务'));
        await tester.pumpAndSettle();
        expect(find.text('任务列表'), findsNothing);
      },
    );

    testWidgets(
      'drop zone paints and keeps the overlay pointer-transparent in $brightness',
      (tester) async {
        var hits = 0;
        await tester.pumpWidget(
          frame(
            SizedBox(
              width: 260,
              height: 120,
              child: NdDropZone.inline(
                label: '选择文件',
                onPressed: () => hits++,
                highlighted: true,
              ),
            ),
          ),
        );
        expect(
          find.descendant(
            of: find.byType(NdDropZone),
            matching: find.byType(CustomPaint),
          ),
          findsWidgets,
        );
        await tester.tap(find.text('选择文件'));
        expect(hits, 1);
        await tester.pumpWidget(
          frame(
            SizedBox(
              width: 260,
              height: 120,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  NdButton(onPressed: () => hits++, child: const Text('远控鼠标')),
                  const NdDropZone.overlay(label: '释放鼠标以上传'),
                ],
              ),
            ),
          ),
        );
        await tester.tap(find.text('远控鼠标'));
        expect(hits, 2);
        expect(find.text('释放鼠标以上传'), findsOneWidget);
      },
    );
  }
}
