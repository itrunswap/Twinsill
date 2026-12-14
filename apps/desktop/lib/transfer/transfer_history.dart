import 'dart:async';

import 'package:flutter/material.dart';

import '../connection/device_id.dart';
import '../lan/native_desktop.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'local_directories.dart';
import 'transfer_center.dart';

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

class TransferHistoryView extends StatelessWidget {
  const TransferHistoryView({
    super.key,
    required this.history,
    required this.transfers,
  });

  final TransferHistory history;
  final TransferCenter transfers;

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

  Future<void> _openDownloads(BuildContext context) async {
    await transfers.refreshDownloadRoot();
    if (context.mounted) {
      await openDownloadDirectory(context, transfers.downloadRoot.value ?? '');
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

  NdTableRow _row(BuildContext context, Map<String, Object?> entry) {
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
    return NdTableRow(
      key: ValueKey(entry['id']),
      cells: [
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.xs,
          children: [
            Tooltip(
              message: download ? '下载' : '上传',
              child: NdIcon(
                download ? NdGlyph.download : NdGlyph.upload,
                size: NdSpace.lg,
                color: context.nd.accentText,
              ),
            ),
            _historyText(name, 164),
          ],
        ),
        _historyText(device, 138),
        Text(formatByteSize(entry['size_bytes'] as int)),
        NdBadge(status, tone: tone),
        NdButton(
          size: NdButtonSize.sm,
          variant: NdButtonVariant.ghost,
          glyph: NdGlyph.folder,
          onPressed: directory.isEmpty || entry['status'] == 'skipped'
              ? null
              : () => _openRecordDirectory(
                  context,
                  directory,
                  download: download,
                ),
          child: const Text('打开目录'),
        ),
      ],
    );
  }

  Widget _historyText(String value, double width) => ConstrainedBox(
    constraints: BoxConstraints(maxWidth: width),
    child: Tooltip(
      message: value,
      child: Text(value, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: history,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: NdSpace.lg,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: NdSpace.sm,
          runSpacing: NdSpace.sm,
          children: [
            const Text('传输记录', style: NdTextStyle.title),
            Wrap(
              spacing: NdSpace.sm,
              runSpacing: NdSpace.xs,
              children: [
                NdButton(
                  size: NdButtonSize.sm,
                  glyph: NdGlyph.folder,
                  onPressed: () => _openDownloads(context),
                  child: const Text('打开本地下载目录'),
                ),
                NdButton(
                  key: const ValueKey('file-history-clear'),
                  size: NdButtonSize.sm,
                  variant: NdButtonVariant.danger,
                  glyph: NdGlyph.delete,
                  onPressed: history.hasEntries && !history.clearing
                      ? () => _clear(context)
                      : null,
                  child: const Text('清空记录'),
                ),
              ],
            ),
          ],
        ),
        if (history.hasEntries)
          NdDataTable(
            headings: const ['文件名', '设备', '大小', '状态', '操作'],
            numericColumns: const {2},
            rows: history._entries
                .map((entry) => _row(context, entry))
                .toList(),
          )
        else if (history.loading)
          const Center(child: Text('正在读取传输记录…'))
        else if (!history.loadFailed)
          NdEmptyState(
            glyph: NdGlyph.transfer,
            title: history.available ? '暂无传输记录' : '传输记录不可用',
            description: history.available ? '已完成的上传和下载将显示在这里。' : null,
          ),
        if (history.loadFailed || history.hasMore)
          Center(
            child: NdButton(
              size: NdButtonSize.sm,
              loading: history.loading,
              onPressed: () => history.refresh(nextPage: !history.loadFailed),
              child: Text(history.loadFailed ? '读取失败，重试' : '加载更多'),
            ),
          ),
      ],
    ),
  );
}
