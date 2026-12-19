import 'dart:async';

import 'package:flutter/material.dart';

import '../lan/native_collaboration.dart';
import '../transfer/transfer_center.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

/// A compact, non-focusable status indicator for a single remote session.
/// Dismissing the indicator never detaches the viewer from the transfer queue.
class QuickTransferPill extends StatefulWidget {
  const QuickTransferPill({
    super.key,
    required this.transfers,
    required this.viewer,
  });
  final TransferCenter transfers;
  final int viewer;

  @override
  State<QuickTransferPill> createState() => _QuickTransferPillState();
}

class _QuickTransferPillState extends State<QuickTransferPill> {
  final _waiting = <QuickTransferBatch, Timer>{};
  final _finished = <QuickTransferBatch, Timer>{};
  final _visible = <QuickTransferBatch>{};
  QuickTransferBatch? _selected;
  bool _expanded = false, _minimized = false, _working = false;
  List<_Summary> _batches = [];

  @override
  void initState() {
    super.initState();
    widget.transfers.addListener(_changed);
    _read();
  }

  @override
  void didUpdateWidget(QuickTransferPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewer == widget.viewer &&
        oldWidget.transfers == widget.transfers) {
      return;
    }
    _clear(oldWidget.transfers);
    widget.transfers.addListener(_changed);
    _read();
  }

  void _clear(TransferCenter transfers) {
    transfers.removeListener(_changed);
    for (final timer in [..._waiting.values, ..._finished.values]) {
      timer.cancel();
    }
    _waiting.clear();
    _finished.clear();
    _visible.clear();
    _selected = null;
    _expanded = _minimized = _working = false;
  }

  @override
  void dispose() {
    _clear(widget.transfers);
    super.dispose();
  }

  void _changed() => setState(_read);

  void _read() {
    final groups = <QuickTransferBatch, List<TransferTask>>{};
    for (final task in widget.transfers.tasksFor(widget.viewer)) {
      final batch = task.quickBatch;
      if (batch != null && !batch.dismissed) (groups[batch] ??= []).add(task);
    }
    for (final key in {
      ..._waiting.keys,
      ..._visible,
    }.difference(groups.keys.toSet())) {
      _waiting.remove(key)?.cancel();
      _finished.remove(key)?.cancel();
      _visible.remove(key);
    }
    final summaries = <_Summary>[];
    for (final entry in groups.entries) {
      final batch = entry.key;
      final info = _Summary(batch, entry.value);
      if (!info.active) {
        _waiting.remove(batch)?.cancel();
        _visible.add(batch);
      } else if (!_visible.contains(batch)) {
        _waiting.putIfAbsent(
          batch,
          () => Timer(const Duration(milliseconds: 300), () {
            _waiting.remove(batch);
            _visible.add(batch);
            _changed();
          }),
        );
      }
      if (!info.active && !info.attention) {
        _finished.putIfAbsent(
          batch,
          () => Timer(const Duration(seconds: 3), () {
            batch.dismissed = true;
            _changed();
          }),
        );
      } else {
        _finished.remove(batch)?.cancel();
      }
      if (_visible.contains(batch)) summaries.add(info);
    }
    _batches = summaries;
    if (!summaries.any((info) => info.batch == _selected)) {
      _selected = summaries.firstOrNull?.batch;
      _expanded = false;
      _minimized = false;
    }
  }

  Future<void> _run(Future<void> Function() operation) async {
    if (_working) return;
    setState(() => _working = true);
    try {
      await operation();
    } on CollaborationIssue catch (error) {
      if (mounted) NdToastOverlay.show(context, error.message);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_batches.isEmpty) return const SizedBox.shrink();
    final index = _batches.indexWhere((info) => info.batch == _selected);
    final info = _batches[index];
    final showDetails = _expanded || info.attention;
    final caption = NdTextStyle.caption
        .merge(NdTextStyle.tnum)
        .copyWith(color: NexDeskPalette.glassText);
    final failed = info.failed;
    final retry = failed.any((t) => t.needsReview)
        ? const <TransferTask>[]
        : failed;
    final next = _batches[(index + 1) % _batches.length];
    return ExcludeFocus(
      child: Align(
        alignment: Alignment.bottomRight,
        child: Theme(
          data: Theme.of(context)
              .copyWith(extensions: const [NexDeskPalette.obsidian]),
          child: DecoratedBox(
            decoration: const BoxDecoration(
              borderRadius: BorderRadius.all(Radius.circular(NdRadius.lg)),
              color: NexDeskPalette.glassPanelBackground,
              border: Border.fromBorderSide(
                BorderSide(color: NexDeskPalette.glassBorder),
              ),
            ),
            child: LayoutBuilder(
              builder: (context, box) {
                if (_minimized || box.maxWidth < 196 && !showDetails) {
                  return NdIconButton(
                    glyph: info.icon,
                    tooltip: '查看文件传输进度',
                    onPressed: () => setState(() {
                      _minimized = false;
                      _expanded = true;
                    }),
                  );
                }
                return SizedBox(
                  width: showDetails ? 314 : 262,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: NdSpace.sm,
                      vertical: NdSpace.xs,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                info.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: NdTextStyle.body
                                    .merge(NdTextStyle.tnum)
                                    .copyWith(color: NexDeskPalette.glassText),
                              ),
                            ),
                            if (info.active)
                              NdIconButton(
                                glyph: NdGlyph.cancel,
                                tooltip: '取消整批传输',
                                size: NdButtonSize.sm,
                                onPressed: _working || info.canceling
                                    ? null
                                    : () => _run(
                                        () => widget.transfers.cancelQuickBatch(
                                          widget.viewer,
                                          info.batch,
                                        ),
                                      ),
                              ),
                            if (_batches.length > 1)
                              NdIconButton(
                                glyph: NdGlyph.chevronRight,
                                tooltip:
                                    '下一批 · ${index + 1}/${_batches.length}',
                                size: NdButtonSize.sm,
                                onPressed: () =>
                                    setState(() => _selected = next.batch),
                              ),
                            if (!info.attention)
                              NdIconButton(
                                glyph: _expanded
                                    ? NdGlyph.chevronDown
                                    : NdGlyph.up,
                                tooltip: _expanded ? '收起传输详情' : '展开传输详情',
                                size: NdButtonSize.sm,
                                onPressed: () =>
                                    setState(() => _expanded = !_expanded),
                              ),
                            NdIconButton(
                              glyph: info.active
                                  ? NdGlyph.minimize
                                  : NdGlyph.close,
                              tooltip: info.active ? '隐藏传输提示' : '关闭传输提示',
                              size: NdButtonSize.sm,
                              onPressed: () {
                                if (info.active) {
                                  setState(() => _minimized = true);
                                } else {
                                  info.batch.dismissed = true;
                                  _changed();
                                }
                              },
                            ),
                          ],
                        ),
                        if (info.active && info.progress != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: NdSpace.xs),
                            child: NdProgress(
                              value: info.progress,
                              label: '整批文件进度',
                            ),
                          ),
                        if (showDetails) ...[
                          Text(
                            '${info.download ? '来自' : '发往'}${info.tasks.first.target.label}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: caption,
                          ),
                          Text(info.detail, style: caption),
                          if (info.problem case final String problem?)
                            Text(problem, style: caption),
                          if (!info.active &&
                              retry.isNotEmpty &&
                              !info.batch.temporary &&
                              info.batch.authorized())
                            Align(
                              alignment: Alignment.centerRight,
                              child: NdButton(
                                variant: NdButtonVariant.ghost,
                                size: NdButtonSize.sm,
                                glyph: NdGlyph.refresh,
                                onPressed: _working
                                    ? null
                                    : () => _run(() async {
                                        for (final task in retry) {
                                          await widget.transfers.retryTask(
                                            task,
                                          );
                                        }
                                      }),
                                child: const Text('重试失败项'),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _Summary {
  _Summary(this.batch, this.tasks);
  final QuickTransferBatch batch;
  final List<TransferTask> tasks;
  late final running = tasks.where((task) => !task.terminal).toList();
  late final failed = tasks.where((task) => task.phase == 'failed').toList();
  late final count = tasks.fold(0, (n, t) => n + t.itemCount);
  late final completed = tasks
      .where((t) => t.phase == 'complete' && t.skipped == 0 && t.omitted == 0)
      .fold(0, (n, t) => n + t.itemCount);
  late final excluded = TransferTask.exclusions(
    tasks.fold(0, (n, t) => n + t.skipped),
    tasks.fold(0, (n, t) => n + t.omitted),
  );
  late final download = tasks.first.downloading;
  late final active = running.isNotEmpty;
  late final canceling = active && running.every((task) => task.canceling);
  late final attention =
      !active &&
      (failed.isNotEmpty ||
          excluded.isNotEmpty ||
          tasks.any((t) => t.phase == 'skipped'));
  late final size = tasks.fold(0, (n, t) => n + t.size);
  late final bytes = tasks.fold(0, (n, t) => n + t.bytes);
  double? get progress => size <= 0 || running.any((t) => t.size <= 0)
      ? null
      : (bytes / size).clamp(0.0, 1.0);
  NdGlyph get icon => attention
      ? NdGlyph.alert
      : !active
      ? NdGlyph.check
      : download
      ? NdGlyph.download
      : NdGlyph.upload;
  String get title {
    if (canceling) return '正在取消';
    if (!active) {
      if (attention) {
        if (excluded.isNotEmpty) return '部分项目未传输';
        return completed == 0
            ? '传输未完成'
            : '已完成 $completed 项，未完成 ${count - completed} 项';
      }
      if (completed != count) {
        return completed == 0
            ? '已取消传输'
            : '已完成 $completed 项，已取消 ${count - completed} 项';
      }
      if (batch.temporary) return '已准备好 $count 项';
      return '${download ? '已接收' : '已发送'} $count 项';
    }
    if (running.every((task) => task.phase == 'paused')) return '传输已暂停';
    if (running.any((task) => task.phase == 'reconnecting')) return '等待重新连接';
    if (running.every(
      (task) =>
          task.phase == 'saving' || task.size > 0 && task.bytes >= task.size,
    )) {
      return '正在保存 $count 项';
    }
    if (!running.any((task) => task.phase == 'transferring')) {
      return '正在准备 $count 项';
    }
    return '${download ? '正在接收' : '正在发送'} $count 项';
  }

  String get detail {
    final rate = running.fold(0.0, (n, t) => n + t.bytesPerSecond);
    final verified = tasks.fold(0, (n, t) => n + t.verifiedFiles);
    return [
      // Nested omissions are counted per file, not per top-level selection.
      if (excluded.isEmpty)
        '已完成 $completed / $count 项'
      else if (verified > 0)
        '已校验 $verified 个文件',
      if (active && bytes > 0)
        progress == null
            ? formatByteSize(bytes)
            : '${formatByteSize(bytes)} / ${formatByteSize(size)}',
      if (active && rate > 0) formatTransferSpeed(rate),
      if (excluded.isNotEmpty) excluded,
    ].join(' · ');
  }

  String? get problem {
    for (final task in failed) {
      if (task.needsReview) {
        return download ? '保存结果尚未确认，请先检查本机目录。' : '对方是否已保存还不确定，请先检查对方目录。';
      }
    }
    if (failed.isEmpty) return null;
    if (batch.temporary) return '未能准备全部文件，请重新复制并粘贴。';
    if (!batch.authorized()) return '传输权限或连接已变化，请重新选择文件。';
    return switch (failed.first.error) {
      'full' => '目标磁盘空间不足，请清理空间后重试。',
      'missing' => '找不到源文件，请重新选择。',
      'disconnected' => '连接已断开，请重连后再试。',
      'io' || null => '无法读写文件，请检查目录权限和可用空间。',
      final code => CollaborationIssue(code).message,
    };
  }
}
