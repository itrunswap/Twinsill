import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/transfer/file_transfer_panel.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';

const _target = (viewer: 7, label: '测试设备');

void main() {
  testWidgets(
    'completed tasks have no retry and downloads open the configured root',
    (tester) async {
      final center = TransferCenter.withTransport(
        (_, _) async => {'ok': null},
        (_) => {
          'tasks': [
            _task(1, '上传完成.txt', 'complete'),
            _task(2, '下载完成.txt', 'complete', downloading: true),
            _task(3, '上传失败.txt', 'failed'),
          ],
        },
      );
      final log = ValueNotifier<List<FileTransferEvent>>([]);
      center.setSessions(center, [_target]);
      try {
        await _mountPanel(tester, center, log);
        expect(find.text('上传完成.txt'), findsOneWidget);
        expect(find.text('下载完成.txt'), findsOneWidget);
        expect(find.text('上传失败.txt'), findsOneWidget);
        expect(find.byTooltip('断点重试'), findsOneWidget);
        final open = find.widgetWithText(NdButton, '打开目录');
        expect(open, findsOneWidget);

        const downloads = r'C:\接收目录';
        center.setDownloadRoot(downloads);
        final paths = <String>[];
        IOOverrides.runZoned(
          tester.widget<NdButton>(open).onPressed!,
          createDirectory: (path) {
            paths.add(path);
            return _MissingDirectory();
          },
        );
        await tester.pump();
        expect(paths, [downloads]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        log.dispose();
        center.dispose();
      }
    },
  );

  testWidgets(
    'pending cancellation disables pause and resume for their own tasks',
    (tester) async {
      final cancel = Completer<Map<String, Object?>>();
      final controls = <Object?>[];
      final center = TransferCenter.withTransport(
        (_, request) {
          controls.add(request['control']);
          return cancel.future;
        },
        (_) => {
          'tasks': [
            _task(1, '传输中.txt', 'transferring'),
            _task(2, '已暂停.txt', 'paused'),
          ],
        },
      );
      final log = ValueNotifier<List<FileTransferEvent>>([]);
      center.setSessions(center, [_target]);
      try {
        await _mountPanel(tester, center, log);
        VoidCallback? action(String tooltip) => tester
            .widget<NdIconButton>(
              find.byWidgetPredicate(
                (widget) => widget is NdIconButton && widget.tooltip == tooltip,
              ),
            )
            .onPressed;
        expect(action('暂停'), isNotNull);
        expect(action('继续'), isNotNull);
        await tester.tap(find.byTooltip('取消').first);
        await tester.pump();
        expect(action('暂停'), isNull);
        expect(action('继续'), isNotNull);
        await tester.tap(find.byTooltip('取消').last);
        await tester.pump();
        expect(action('继续'), isNull);
        expect(controls, ['cancel', 'cancel']);
      } finally {
        cancel.complete({'ok': null});
        await tester.pumpWidget(const SizedBox.shrink());
        log.dispose();
        center.dispose();
      }
    },
  );
}

Future<void> _mountPanel(
  WidgetTester tester,
  TransferCenter center,
  ValueNotifier<List<FileTransferEvent>> log,
) async {
  await tester.binding.setSurfaceSize(const Size(1060, 540));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: FileTransferPanel(transfers: center, events: log, maxHeight: 420),
      ),
    ),
  );
  await tester.drag(
    find.byKey(const ValueKey('file-transfer-panel-resize')),
    const Offset(0, -100),
  );
  await tester.pumpAndSettle();
}

Map<String, Object?> _task(
  int id,
  String label,
  String phase, {
  bool downloading = false,
}) => {
  'id': id,
  'label': label,
  'phase': phase,
  'direction': downloading ? 'download' : 'upload',
  'size': 100,
  'bytes': phase == 'complete' ? 100 : 10,
};

class _MissingDirectory extends Fake implements Directory {
  @override
  bool get isAbsolute => true;

  @override
  Future<bool> exists() async => false;
}
