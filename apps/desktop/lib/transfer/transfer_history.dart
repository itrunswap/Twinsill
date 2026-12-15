import 'dart:async';

import 'package:flutter/material.dart';

import '../connection/device_id.dart';
import '../lan/native_desktop.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'local_directories.dart';
import 'transfer_center.dart';
import 'transfer_list.dart';

final class TransferHistory extends ChangeNotifier {
  TransferHistory(this._native) {
    _events = _native?.transferHistoryChanges().listen((_) {
      _refreshTimer ??= Timer(const Duration(milliseconds: 100), () {
        _refreshTimer = null;
        unawaited(refresh());
      });
    });
  }

  static const _pageSize = 16;
  final NativeDesktop? _native;
  StreamSubscription<int>? _events;
  Timer? _refreshTimer;
  List<Map<String, Object?>> _entries = const [];
  int? _count;
  int _revision = 0;
  bool _hasMore = false;
  bool _disposed = false;
  bool loading = false;
  bool clearing = false;
  bool loadFailed = false;

  bool get available => _native != null;
  bool get hasEntries => _entries.isNotEmpty;
  bool get hasMore => _hasMore && (_count == null || _count! > _entries.length);
  String? get countLabel {
    if (_count case final count?) return '$count';
    if (_entries.isEmpty) return null;
    return '${_entries.length}${_hasMore ? '+' : ''}';
  }

  Future<void> refresh({bool nextPage = false}) async {
    final native = _native;
    if (_disposed || native == null || clearing) return;
    if (nextPage && (loading || !hasMore || _entries.isEmpty)) return;
    final revision = ++_revision;
    loading = true;
    loadFailed = false;
    notifyListeners();
    try {
      final entries = await native.listTransferHistory(
        beforeId: nextPage ? _entries.last['id'] as int : null,
        limit: _pageSize,
      );
      final count = nextPage ? _count : await native.transferHistoryCount();
      if (_disposed || revision != _revision) return;
      if (nextPage) {
        _entries = [..._entries, ...entries];
      } else if (entries.length == _pageSize &&
          _entries.isNotEmpty &&
          (entries.last['id'] as int) <= (_entries.first['id'] as int)) {
        // Preserve the older pages already loaded when a new record arrives.
        final oldest = entries.last['id'] as int;
        _entries = [
          ...entries,
          ..._entries.where((item) => (item['id'] as int) < oldest),
        ].take(count ?? 500).toList();
      } else {
        _entries = entries;
      }
      _hasMore = entries.length == _pageSize;
      _count = count;
    } on StateError {
      if (!_disposed && revision == _revision) loadFailed = true;
    } finally {
      if (!_disposed && revision == _revision) {
        loading = false;
        notifyListeners();
      }
    }
  }

  Future<bool> clear() async {
    final native = _native;
    if (_disposed || native == null || clearing) return false;
    clearing = true;
    loading = false;
    _revision++;
    notifyListeners();
    try {
      await native.clearTransferHistory();
      _entries = const [];
      _count = 0;
      _hasMore = false;
      return true;
    } on StateError {
      return false;
    } finally {
      clearing = false;
      if (!_disposed) unawaited(refresh());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _refreshTimer?.cancel();
    unawaited(_events?.cancel());
    super.dispose();
  }
}

enum _HistoryFilter {
  all('全部'),
  upload('上传'),
  download('下载'),
  errors('异常');

  const _HistoryFilter(this.label);
  final String label;
}

class TransferHistoryView extends StatefulWidget {
  const TransferHistoryView({super.key, required this.history});

  final TransferHistory history;

  @override
  State<TransferHistoryView> createState() => _TransferHistoryViewState();
}

class _TransferHistoryViewState extends State<TransferHistoryView> {
  final _search = TextEditingController();
  _HistoryFilter _filter = _HistoryFilter.all;
  TransferHistory get history => widget.history;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _clear(BuildContext context) async {
    final confirm = await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '清空传输记录？',
        width: NdModal.sm,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          NdButton(
            key: const ValueKey('file-history-confirm-clear'),
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空记录'),
          ),
        ],
        child: const Text('将删除本机保存的全部传输记录。'),
      ),
    );
    if (!context.mounted || confirm != true) return;
    final cleared = await history.clear();
    if (context.mounted) {
      NdToastOverlay.show(
        context,
        cleared ? '已清空传输记录。' : '无法清空传输记录。',
        tone: cleared ? NdBadgeTone.green : NdBadgeTone.danger,
      );
    }
  }

  Future<void> _openRecordDirectory(
    BuildContext context,
    String directory, {
    required bool download,
  }) async {
    if (download) {
      await openDownloadDirectory(context, directory);
    } else if (!await openLocalDirectory(directory) && context.mounted) {
      NdToastOverlay.show(context, '无法打开文件所在目录。', tone: NdBadgeTone.danger);
    }
  }

  Widget _row(BuildContext context, Map<String, Object?> entry) {
    final download = entry['direction'] == 'download';
    final name = entry['file_name'] as String;
    final label = entry['device_label'] as String;
    final device = formatDeviceId(
      label.isEmpty ? entry['device_id'] as String : label,
    );
    final (status, tone) = switch (entry['status']) {
      'complete' => ('传输成功', NdBadgeTone.green),
      'skipped' => ('已跳过', NdBadgeTone.neutral),
      'partial' => ('部分完成', NdBadgeTone.amber),
      'failed' => ('传输失败', NdBadgeTone.danger),
      'canceled' => ('已取消', NdBadgeTone.neutral),
      _ => ('状态未知', NdBadgeTone.neutral),
    };
    final directory = entry['local_path'] as String;
    final p = context.nd;
    final details = '$device · ${formatByteSize(entry['size_bytes'] as int)}';
    final direction = Tooltip(
      message: download ? '下载' : '上传',
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: download ? p.green.withValues(alpha: .09) : p.accentSoft,
        ),
        alignment: Alignment.center,
        child: NdIcon(
          download ? NdGlyph.download : NdGlyph.upload,
          size: NdSpace.lg,
          color: download ? p.greenText : p.accentText,
        ),
      ),
    );
    final info = Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 2,
        children: [
          Tooltip(
            message: name,
            child: Text(
              name,
              style: NdTextStyle.button,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            details,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyle.caption
                .merge(NdTextStyle.tnum)
                .copyWith(color: p.textSecondary),
          ),
        ],
      ),
    );
    final badge = NdBadge(status, tone: tone);
    final open = NdButton(
      size: NdButtonSize.sm,
      variant: NdButtonVariant.ghost,
      glyph: NdGlyph.folder,
      onPressed: directory.isEmpty || entry['status'] == 'skipped'
          ? null
          : () => _openRecordDirectory(context, directory, download: download),
      child: const Text('打开目录'),
    );
    return Padding(
      key: ValueKey(entry['id']),
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.lg,
        vertical: NdSpace.md,
      ),
      child: LayoutBuilder(
        builder: (context, size) => size.maxWidth >= 320
            ? Row(spacing: NdSpace.md, children: [direction, info, badge, open])
            : Column(
                spacing: NdSpace.sm,
                children: [
                  Row(spacing: NdSpace.sm, children: [direction, info]),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [badge, open],
                  ),
                ],
              ),
      ),
    );
  }

  Widget _toolbar(double width) {
    final filters = Wrap(
      spacing: NdSpace.xs,
      runSpacing: NdSpace.xs,
      children: [
        for (final filter in _HistoryFilter.values)
          NdFilterPill(
            label: filter.label,
            selected: _filter == filter,
            onPressed: () => setState(() => _filter = filter),
          ),
      ],
    );
    final search = NdInput(
      controller: _search,
      fieldKey: const ValueKey('file-history-search'),
      hint: '搜索已加载的记录',
      prefixGlyph: NdGlyph.search,
      onChanged: (_) => setState(() {}),
    );
    final actions = Row(
      spacing: NdSpace.sm,
      children: [
        Expanded(child: search),
        NdButton(
          key: const ValueKey('file-history-clear'),
          size: NdButtonSize.sm,
          variant: NdButtonVariant.ghost,
          glyph: NdGlyph.delete,
          onPressed: history.hasEntries && !history.clearing
              ? () => _clear(context)
              : null,
          child: const Text('清空记录'),
        ),
      ],
    );
    if (width < 540) {
      return Column(
        spacing: NdSpace.sm,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [filters, actions],
      );
    }
    return Row(
      spacing: NdSpace.sm,
      children: [
        Expanded(child: filters),
        SizedBox(width: width < 640 ? 264 : 296, child: actions),
      ],
    );
  }

  bool _matches(Map<String, Object?> entry, String query) {
    final matches = switch (_filter) {
      _HistoryFilter.all => true,
      _HistoryFilter.upload => entry['direction'] == 'upload',
      _HistoryFilter.download => entry['direction'] == 'download',
      _HistoryFilter.errors => const {
        'partial',
        'failed',
        'canceled',
      }.contains(entry['status']),
    };
    return matches &&
        (query.isEmpty ||
            [
              entry['file_name'] as String,
              entry['device_label'] as String,
              entry['device_id'] as String,
              formatDeviceId(entry['device_id'] as String),
            ].any((value) => value.toLowerCase().contains(query)));
  }

  Widget _records(List<Map<String, Object?>> entries) {
    if (entries.isNotEmpty) {
      return TransferList(
        itemCount: entries.length,
        itemBuilder: (context, index) => _row(context, entries[index]),
      );
    }
    if (history.loading) return const Center(child: Text('正在读取传输记录…'));
    if (history.loadFailed) return const SizedBox.shrink();
    final title = history.hasEntries
        ? '没有匹配的记录'
        : history.available
        ? '暂无传输记录'
        : '传输记录不可用';
    return Center(
      child: SingleChildScrollView(
        child: NdEmptyState(
          glyph: NdGlyph.transfer,
          title: title,
          description: !history.hasEntries && history.available
              ? '已完成的上传和下载将显示在这里。'
              : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: history,
    builder: (context, _) {
      final query = _search.text.trim().toLowerCase();
      final entries = history._entries
          .where((entry) => _matches(entry, query))
          .toList();
      return LayoutBuilder(
        builder: (context, size) {
          final inset = fileCenterInset(size.maxWidth);
          return Padding(
            padding: EdgeInsets.symmetric(
              horizontal: inset,
              vertical: NdSpace.lg,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: NdSpace.md,
              children: [
                _toolbar(size.maxWidth - 2 * inset),
                Expanded(child: _records(entries)),
                if (history.loadFailed || history.hasMore)
                  Center(
                    child: NdButton(
                      size: NdButtonSize.sm,
                      loading: history.loading,
                      onPressed: () =>
                          history.refresh(nextPage: !history.loadFailed),
                      child: Text(history.loadFailed ? '读取失败，重试' : '加载更多'),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    },
  );
}
