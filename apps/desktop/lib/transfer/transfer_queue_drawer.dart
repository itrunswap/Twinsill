import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'local_directories.dart';
import 'transfer_center.dart';
import 'transfer_result_badge.dart';

enum _Filter { all, active, complete, failed }

class TransferQueueDrawer extends StatefulWidget {
  const TransferQueueDrawer({
    super.key,
    required this.transfers,
    this.viewer,
    this.initiallyExpanded = false,
    this.maxBodyHeight = 240,
    this.onClose,
    this.onHistory,
  });

  final TransferCenter transfers;
  final int? viewer;
  final bool initiallyExpanded;
  final double maxBodyHeight;
  final VoidCallback? onClose, onHistory;

  @override
  State<TransferQueueDrawer> createState() => _TransferQueueDrawerState();
}

class _TransferQueueDrawerState extends State<TransferQueueDrawer> {
  late bool _expanded = widget.initiallyExpanded;
  _Filter _filter = _Filter.all;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.transfers,
    builder: (context, _) {
      final center = widget.transfers;
      final all = widget.viewer == null
          ? center.tasks
          : center.tasksFor(widget.viewer!);
      final active = all.where((task) => !task.terminal).toList();
      double rate(bool download) => active
          .where((task) => task.downloading == download)
          .fold(0, (sum, task) => sum + task.bytesPerSecond);
      final summary =
          '${active.length} 项进行中  ↑ ${formatTransferSpeed(rate(false))}  ↓ ${formatTransferSpeed(rate(true))}';
      final filtered = switch (_filter) {
        _Filter.all => all,
        _Filter.active => active,
        _Filter.complete => all.where((task) => task.finished),
        _Filter.failed => all.where((task) => task.retryable),
      };
      final clear = NdButton(
        size: NdButtonSize.sm,
        variant: NdButtonVariant.ghost,
        onPressed: all.any((task) => task.finished)
            ? () {
                center.clearFinished(viewer: widget.viewer, completeOnly: true);
                if (center.tasks.isEmpty) widget.onClose?.call();
              }
            : null,
        child: const Text('清空已完成'),
      );
      final filters = NdSegmented<_Filter>(
        value: _filter,
        options: const {
          _Filter.all: '全部',
          _Filter.active: '进行中',
          _Filter.complete: '已完成',
          _Filter.failed: '异常',
        },
        onChanged: (value) => setState(() => _filter = value),
      );
      final tasks = filtered.toList().reversed;
      const empty = NdEmptyState(glyph: NdGlyph.transfer, title: '暂无传输任务');
      Widget row(TransferTask task) =>
          _TaskRow(key: ValueKey(task), task: task, transfers: center);
      if (widget.onClose != null) {
        final p = context.nd;
        return Container(
          key: const ValueKey('transfer-queue-drawer'),
          decoration: BoxDecoration(
            color: p.bgCard,
            borderRadius: BorderRadius.circular(NdRadius.lg),
            border: Border.all(color: p.border),
            boxShadow: p.elevation,
          ),
          child: ListView.separated(
            shrinkWrap: true,
            primary: false,
            padding: const EdgeInsets.all(NdSpace.sm),
            itemCount: tasks.isEmpty ? 2 : tasks.length + 1,
            separatorBuilder: (_, _) =>
                Divider(height: 1, thickness: 1, color: p.border),
            itemBuilder: (_, index) {
              if (index > 0) {
                return tasks.isEmpty ? empty : row(tasks.elementAt(index - 1));
              }
              return Padding(
                padding: const EdgeInsets.only(bottom: NdSpace.sm),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  runSpacing: NdSpace.xs,
                  children: [
                    filters,
                    Wrap(
                      children: [
                        clear,
                        NdButton(
                          size: NdButtonSize.sm,
                          variant: NdButtonVariant.ghost,
                          onPressed: widget.onHistory,
                          trailing: const NdIcon(
                            NdGlyph.chevronRight,
                            size: 14,
                          ),
                          child: const Text('全部记录'),
                        ),
                        NdIconButton(
                          size: NdButtonSize.sm,
                          glyph: NdGlyph.close,
                          tooltip: '关闭传输队列',
                          onPressed: widget.onClose,
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        );
      }
      return NdCollapsiblePanel(
        key: const ValueKey('transfer-queue-drawer'),
        title: const Text('传输任务'),
        summary: Tooltip(message: summary, child: Text(summary)),
        expanded: _expanded,
        onToggle: () => setState(() => _expanded = !_expanded),
        maxBodyHeight: widget.maxBodyHeight,
        trailing: _expanded ? clear : null,
        child: Padding(
          padding: const EdgeInsets.all(NdSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: NdSpace.xs,
            children: [
              filters,
              if (tasks.isEmpty) empty,
              for (final task in tasks) row(task),
            ],
          ),
        ),
      );
    },
  );
}

class _TaskRow extends StatelessWidget {
  const _TaskRow({super.key, required this.task, required this.transfers});
  final TransferTask task;
  final TransferCenter transfers;

  Future<void> _run(
    BuildContext context,
    Future<void> Function(TransferTask) action,
  ) async {
    try {
      await action(task);
    } on CollaborationIssue catch (error) {
      if (context.mounted) NdToastOverlay.show(context, error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.nd;
    final phase = task.phase;
    final paused = phase == 'paused';
    final text = switch (phase) {
      'failed' when task.needsReview => task.reviewHint,
      'failed' when task.omitted > 0 => '传输失败（遗漏 ${task.omitted} 项）',
      'failed' => CollaborationIssue(task.error ?? 'io').message,
      'canceled' => '已取消',
      _ when task.canceling => '正在取消',
      'queued' => '排队中',
      'scanning' || 'starting' => '准备中',
      'paused' => '已暂停',
      'reconnecting' => '重连后自动续传',
      _ => '${formatByteSize(task.bytes)} / ${formatByteSize(task.size)}',
    };
    final identification = Row(
      spacing: NdSpace.sm,
      children: [
        NdBadge(
          task.downloading ? '↓ 下载' : '↑ 上传',
          tone: task.downloading ? NdBadgeTone.purple : NdBadgeTone.blue,
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Tooltip(
                message: task.name,
                child: Text(
                  task.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                task.target.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.caption.copyWith(
                  color: palette.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    final progress = task.finished
        ? TransferResultBadge(task: task, showChecksum: true)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: NdSpace.xs,
            children: [
              Text(
                text,
                maxLines: task.needsReview ? 2 : 1,
                overflow: TextOverflow.ellipsis,
                style: phase == 'failed'
                    ? NdTextStyle.caption.copyWith(color: palette.dangerText)
                    : NdTextStyle.caption.merge(NdTextStyle.tnum),
              ),
              if (!task.terminal && (phase == 'transferring' || task.size > 0))
                NdProgress(
                  value: task.size > 0
                      ? (task.bytes / task.size).clamp(0.0, 1.0)
                      : null,
                ),
              if (task.bytesPerSecond > 0)
                Text(
                  '${formatTransferSpeed(task.bytesPerSecond)} · ${formatTransferEta(task.etaSeconds)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyle.caption
                      .merge(NdTextStyle.tnum)
                      .copyWith(color: palette.textSecondary),
                ),
            ],
          );
    final actions = Wrap(
      spacing: NdSpace.xs,
      children: [
        if (!task.terminal) ...[
          NdIconButton(
            size: NdButtonSize.sm,
            glyph: paused ? NdGlyph.play : NdGlyph.pause,
            tooltip: paused ? '继续' : '暂停',
            onPressed: !task.canceling && transfers.canPause(task)
                ? () => _run(
                    context,
                    paused ? transfers.resumeTask : transfers.pauseTask,
                  )
                : null,
          ),
          NdIconButton(
            size: NdButtonSize.sm,
            glyph: NdGlyph.cancel,
            tooltip: '取消任务',
            onPressed: task.canceling
                ? null
                : () => _run(context, transfers.cancelTask),
          ),
        ] else if (task.retryable)
          NdButton(
            size: NdButtonSize.sm,
            variant: NdButtonVariant.ghost,
            glyph: NdGlyph.refresh,
            onPressed: transfers.tracks(task.target.viewer)
                ? () => _run(context, transfers.retryTask)
                : null,
            child: Text(task.retryLabel),
          )
        else if (phase == 'complete' &&
            (task.localDirectory != null || task.downloading))
          NdButton(
            size: NdButtonSize.sm,
            variant: NdButtonVariant.ghost,
            glyph: NdGlyph.folder,
            onPressed: () => openDownloadDirectory(
              context,
              task.localDirectory ?? transfers.downloadRoot.value ?? '',
            ),
            child: const Text('打开目录'),
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.all(NdSpace.sm),
      child: LayoutBuilder(
        builder: (context, size) => size.maxWidth >= 480
            ? Row(
                spacing: NdSpace.md,
                children: [
                  Expanded(child: identification),
                  Expanded(child: progress),
                  actions,
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: NdSpace.xs,
                children: [identification, progress, actions],
              ),
      ),
    );
  }
}
