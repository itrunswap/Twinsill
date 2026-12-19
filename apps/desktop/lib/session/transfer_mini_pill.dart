import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../transfer/local_directories.dart';
import '../transfer/transfer_center.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

class TransferMiniPill extends StatelessWidget {
  const TransferMiniPill({
    super.key,
    required this.transfers,
    required this.viewer,
    required this.onExpand,
    this.onDismiss,
    this.allowCancel = false,
  });

  final TransferCenter transfers;
  final int viewer;
  final VoidCallback onExpand;
  final VoidCallback? onDismiss;
  final bool allowCancel;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: transfers,
    builder: (context, _) {
      final tasks = transfers.tasksFor(viewer).toList();
      if (tasks.isEmpty) return const SizedBox.shrink();
      final active = tasks.where((task) => !task.terminal).toList();
      final finished = tasks.where((task) => task.phase == 'complete').toList();
      final folder =
          (finished.where((task) => task.downloading).lastOrNull ??
                  finished.lastOrNull)
              ?.localDirectory;
      final skipped = tasks.fold(0, (n, task) => n + task.skipped);
      final omitted = tasks.fold(0, (n, task) => n + task.omitted);
      final caption = active.isNotEmpty
          ? '${active.length} 项传输中'
          : tasks.every((task) => task.phase == 'skipped')
          ? '已跳过'
          : (skipped > 0 || omitted > 0) && tasks.every((task) => task.finished)
          ? '已完成（${TransferTask.exclusions(skipped, omitted)}）'
          : omitted > 0
          ? '文件传输已结束（遗漏 $omitted 项）'
          : finished.length == tasks.length
          ? '文件传输已完成'
          : '文件传输已结束';
      const radius = BorderRadius.all(Radius.circular(NdRadius.lg));
      return Align(
        alignment: Alignment.bottomRight,
        child: SizedBox(
          width: 300,
          child: ClipRRect(
            borderRadius: radius,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: NdSpace.sm, sigmaY: NdSpace.sm),
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  borderRadius: radius,
                  color: NexDeskPalette.glassPanelBackground,
                  border: Border.fromBorderSide(
                    BorderSide(color: NexDeskPalette.glassBorder),
                  ),
                ),
                child: Theme(
                  data: Theme.of(context)
                      .copyWith(extensions: const [NexDeskPalette.obsidian]),
                  child: Padding(
                    padding: const EdgeInsets.all(NdSpace.sm),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: NdSpace.xs,
                      children: [
                        Text(
                          caption,
                          style: NdTextStyle.heading
                              .merge(NdTextStyle.tnum)
                              .copyWith(color: NexDeskPalette.glassText),
                        ),
                        for (final task in active.take(2)) ...[
                          Row(
                            spacing: NdSpace.sm,
                            children: [
                              NdIcon(
                                task.downloading
                                    ? NdGlyph.download
                                    : NdGlyph.upload,
                                size: NdSpace.lg,
                                color: NexDeskPalette.glassText,
                              ),
                              Expanded(
                                child: Text(
                                  task.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: NdTextStyle.caption.copyWith(
                                    color: NexDeskPalette.glassText,
                                  ),
                                ),
                              ),
                              Text(
                                task.phase == 'paused'
                                    ? '已暂停'
                                    : task.phase == 'reconnecting'
                                    ? '等待重连'
                                    : task.size <= 0
                                    ? '准备中'
                                    : formatTransferSpeed(task.bytesPerSecond),
                                style: NdTextStyle.caption
                                    .merge(NdTextStyle.tnum)
                                    .copyWith(color: NexDeskPalette.glassText),
                              ),
                              if (allowCancel)
                                NdIconButton(
                                  size: NdButtonSize.sm,
                                  glyph: NdGlyph.close,
                                  tooltip:
                                      '${task.downloading ? "取消下载" : "取消上传"} ${task.name}',
                                  onPressed: task.canceling
                                      ? null
                                      : () async {
                                          try {
                                            await transfers.cancelTask(task);
                                          } on CollaborationIssue catch (
                                            error
                                          ) {
                                            if (context.mounted) {
                                              NdToastOverlay.show(
                                                context,
                                                error.message,
                                              );
                                            }
                                          }
                                        },
                                ),
                            ],
                          ),
                          if (task.size > 0)
                            NdProgress(
                              value: (task.bytes / task.size).clamp(0.0, 1.0),
                            ),
                        ],
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: NdSpace.xs,
                          children: [
                            if (active.isEmpty && folder != null)
                              NdButton(
                                size: NdButtonSize.sm,
                                variant: NdButtonVariant.ghost,
                                glyph: NdGlyph.folder,
                                onPressed: () =>
                                    openDownloadDirectory(context, folder),
                                child: const Text('打开目录'),
                              ),
                            NdButton(
                              size: NdButtonSize.sm,
                              variant: NdButtonVariant.ghost,
                              glyph: NdGlyph.columns,
                              onPressed: onExpand,
                              child: const Text('打开文件窗口'),
                            ),
                            if (active.isEmpty && onDismiss != null)
                              NdIconButton(
                                size: NdButtonSize.sm,
                                glyph: NdGlyph.close,
                                tooltip: '关闭传输提示',
                                onPressed: onDismiss,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
