import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'local_directories.dart';
import 'transfer_center.dart';
import 'transfer_result_badge.dart';

final class FileTransferEvent {
  const FileTransferEvent(this.time, this.device, this.action);
  final DateTime time;
  final String device, action;
}

class FileTransferPanel extends StatefulWidget {
  const FileTransferPanel({
    super.key,
    required this.transfers,
    required this.events,
    required this.maxHeight,
  });

  final TransferCenter transfers;
  final ValueNotifier<List<FileTransferEvent>> events;
  final double maxHeight;

  @override
  State<FileTransferPanel> createState() => _FileTransferPanelState();
}

class _FileTransferPanelState extends State<FileTransferPanel> {
  bool _showLog = false;
  double _height = 176;

  double get _minHeight => math.min(112, widget.maxHeight);

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final height = _height.clamp(_minHeight, widget.maxHeight);
    return SizedBox(
      key: const ValueKey('file-transfer-panel'),
      height: height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: p.bgCard,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Column(
          children: [
            MouseRegion(
              cursor: SystemMouseCursors.resizeUpDown,
              child: GestureDetector(
                key: const ValueKey('file-transfer-panel-resize'),
                behavior: HitTestBehavior.opaque,
                onVerticalDragUpdate: (event) => setState(() {
                  _height = (height - event.delta.dy).clamp(
                    _minHeight,
                    widget.maxHeight,
                  );
                }),
                child: SizedBox(
                  height: NdSpace.sm,
                  child: Center(
                    child: Container(
                      width: 36,
                      height: 2,
                      decoration: BoxDecoration(
                        color: p.borderStrong,
                        borderRadius: BorderRadius.circular(NdRadius.pill),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: widget.transfers,
                builder: (context, _) {
                  final tasks = widget.transfers.tasks.toList();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _toolbar(tasks),
                      Expanded(child: _showLog ? _events() : _table(tasks)),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _toolbar(List<TransferTask> tasks) {
    final active = tasks.where((task) => !task.terminal);
    final speed = active.fold(0.0, (sum, task) => sum + task.bytesPerSecond);
    final left = active.fold(
      0,
      (sum, task) => sum + math.max(0, task.size - task.bytes),
    );
    final eta = speed > 0 ? (left / speed).ceil() : null;
    final summary =
        '当前 ${active.length}/${tasks.length} · 传输速度 ${formatTransferSpeed(speed)} · 剩余时间 ${formatTransferEta(eta)}';
    return Container(
      color: context.nd.bgSubtle,
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.sm,
        vertical: NdSpace.xs,
      ),
      child: Row(
        spacing: NdSpace.sm,
        children: [
          NdSegmented<bool>(
            key: const ValueKey('file-transfer-panel-tabs'),
            value: _showLog,
            options: const {false: '传输列表', true: '传输日志'},
            onChanged: (value) => setState(() => _showLog = value),
          ),
          Expanded(
            child: Tooltip(
              message: summary,
              child: Text(
                summary,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.caption
                    .merge(NdTextStyle.tnum)
                    .copyWith(color: context.nd.textSecondary),
              ),
            ),
          ),
          NdButton(
            onPressed: tasks.any((task) => task.finished)
                ? () => widget.transfers.clearFinished(completeOnly: true)
                : null,
            size: NdButtonSize.sm,
            child: const Text('清除已完成'),
          ),
        ],
      ),
    );
  }

  Widget _table(List<TransferTask> tasks) => LayoutBuilder(
    builder: (context, bounds) {
      final p = context.nd;
      final table = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              color: p.bgSubtle,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: _row([
              for (final label in ['名称', '大小', '已传输', '耗时', '速度', '进度', '操作'])
                Text(
                  label,
                  style: NdTextStyle.tableHeader.copyWith(
                    color: p.textSecondary,
                  ),
                ),
            ]),
          ),
          Expanded(
            child: tasks.isEmpty
                ? Center(
                    child: Text(
                      '暂无传输任务',
                      style: NdTextStyle.caption.copyWith(color: p.textMuted),
                    ),
                  )
                : ListView.builder(
                    primary: false,
                    itemCount: tasks.length,
                    itemBuilder: (context, index) => _task(tasks[index]),
                  ),
          ),
        ],
      );
      const minWidth = 650.0;
      return bounds.maxWidth >= minWidth
          ? table
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: minWidth,
                height: bounds.maxHeight,
                child: table,
              ),
            );
    },
  );

  Widget _row(List<Widget> cells) {
    const widths = [4, 2, 2, 2, 2, 3];
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.sm,
        vertical: NdSpace.xs,
      ),
      child: Row(
        spacing: NdSpace.sm,
        children: [
          for (var i = 0; i < widths.length; i++)
            Expanded(flex: widths[i], child: cells[i]),
          SizedBox(width: 104, child: cells.last),
        ],
      ),
    );
  }

  Widget _task(TransferTask task) {
    final p = context.nd;
    Widget value(String text) => Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: NdTextStyle.caption
          .merge(NdTextStyle.tnum)
          .copyWith(color: p.textSecondary),
    );
    final progress = task.size == 0
        ? 0.0
        : (task.bytes / task.size).clamp(0.0, 1.0);
    final status = switch (task.phase) {
      'failed' when task.needsReview => '结果待核对',
      'failed' when task.omitted > 0 => '失败（遗漏 ${task.omitted} 项）',
      'failed' => '失败',
      'canceled' => '已取消',
      'paused' => '已暂停',
      'reconnecting' => '等待重连',
      'transferring' => '${(progress * 100).round()}%',
      _ => '准备中',
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: _row([
        Row(
          spacing: NdSpace.xs,
          children: [
            NdIcon(
              task.downloading ? NdGlyph.download : NdGlyph.upload,
              color: p.accent,
              size: 16,
            ),
            Expanded(
              child: Tooltip(
                message: '${task.name} · ${task.target.label}',
                child: Text(
                  task.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyle.caption,
                ),
              ),
            ),
          ],
        ),
        value(task.size > 0 || task.finished ? formatByteSize(task.size) : '—'),
        value(formatByteSize(task.bytes)),
        value(formatTransferEta(task.elapsedSeconds)),
        value(formatTransferSpeed(task.bytesPerSecond)),
        if (task.finished)
          TransferResultBadge(task: task)
        else
          Row(
            spacing: NdSpace.xs,
            children: [
              if (!task.terminal && task.size > 0)
                Expanded(child: NdProgress(value: progress)),
              Flexible(
                child: task.needsReview
                    ? Tooltip(message: task.reviewHint, child: value(status))
                    : value(status),
              ),
            ],
          ),
        _actions(task),
      ]),
    );
  }

  Widget _actions(TransferTask task) {
    final transfers = widget.transfers;
    Future<void> run(Future<void> Function(TransferTask) action) async {
      try {
        await action(task);
      } on CollaborationIssue catch (error) {
        if (mounted) NdToastOverlay.show(context, error.message);
      }
    }

    return Row(
      children: [
        if (task.phase == 'complete' &&
            (task.downloading || task.localDirectory != null))
          NdButton(
            size: NdButtonSize.sm,
            glyph: NdGlyph.folder,
            variant: NdButtonVariant.ghost,
            onPressed: () => openDownloadDirectory(
              context,
              task.localDirectory ?? transfers.downloadRoot.value ?? '',
            ),
            child: const Text('打开目录'),
          )
        else if (task.retryable)
          NdIconButton(
            size: NdButtonSize.sm,
            glyph: NdGlyph.refresh,
            tooltip: task.retryLabel,
            onPressed: transfers.tracks(task.target.viewer)
                ? () => run(transfers.retryTask)
                : null,
          )
        else if (!task.terminal) ...[
          if (task.phase == 'paused' || transfers.canPause(task))
            NdIconButton(
              size: NdButtonSize.sm,
              glyph: task.phase == 'paused' ? NdGlyph.play : NdGlyph.pause,
              tooltip: task.phase == 'paused' ? '继续' : '暂停',
              onPressed: task.canceling
                  ? null
                  : () => run(
                      task.phase == 'paused'
                          ? transfers.resumeTask
                          : transfers.pauseTask,
                    ),
            ),
          NdIconButton(
            size: NdButtonSize.sm,
            glyph: NdGlyph.cancel,
            tooltip: '取消',
            onPressed: task.canceling ? null : () => run(transfers.cancelTask),
          ),
        ],
      ],
    );
  }

  Widget _events() => ValueListenableBuilder(
    valueListenable: widget.events,
    builder: (context, events, _) => ListView.builder(
      primary: false,
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.sm,
        vertical: NdSpace.xs,
      ),
      itemCount: events.length,
      itemBuilder: (context, index) {
        final event = events[index];
        String two(int unit) => unit.toString().padLeft(2, '0');
        final time =
            '${two(event.time.hour)}:${two(event.time.minute)}:${two(event.time.second)}';
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: NdSpace.xs),
          child: Row(
            spacing: NdSpace.sm,
            children: [
              Text(
                time,
                style: NdTextStyle.caption
                    .merge(NdTextStyle.tnum)
                    .copyWith(color: context.nd.textMuted),
              ),
              Expanded(
                child: Text(
                  '${event.device} · ${event.action}',
                  style: NdTextStyle.caption,
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}
