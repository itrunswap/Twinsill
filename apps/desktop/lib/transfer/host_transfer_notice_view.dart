import 'package:flutter/material.dart';

import '../connection/device_id.dart';
import '../ui/brand.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'host_transfer_notice.dart';

typedef HostNoticeAction = void Function(
  HostTransferNoticeAction action,
  String id,
);

class HostTransferNoticeView extends StatelessWidget {
  const HostTransferNoticeView({
    super.key,
    required this.notices,
    required this.onAction,
  });

  static const width = 356.0;
  final HostTransferNotices notices;
  final HostNoticeAction onAction;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: NdSpace.sm,
      children: [
        if (notices.progress case final file?) _progress(context, file),
        if (notices.outgoing case final file?) _sent(context, file),
        if (notices.received case final file?) _received(context, file),
      ],
    ),
  );

  Widget _progress(BuildContext context, HostTransferActivity file) {
    final p = context.nd;
    final verb = file.incoming ? '正在传入' : '正在传出';
    final title = '${file.peer} $verb：${file.fileName}';
    return _NoticeCard(
      key: const ValueKey('host-file-progress'),
      children: [
        Row(
          children: [
            Expanded(child: _Brand(showHostLabel: true)),
            NdButton(
              variant: NdButtonVariant.danger,
              size: NdButtonSize.sm,
              onPressed: () =>
                  onAction(HostTransferNoticeAction.abort, file.id),
              child: const Text('中止'),
            ),
            _close('隐藏传输进度', HostTransferNoticeAction.hideProgress, file),
          ],
        ),
        Row(
          spacing: NdSpace.sm,
          children: [
            _icon(
              p.bgSubtle,
              NdFileIcon(NdFileKind.forFile(file.fileName), size: 24),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: NdSpace.xs,
                children: [
                  Row(
                    spacing: NdSpace.sm,
                    children: [
                      Expanded(
                        child: Tooltip(
                          message: title,
                          child: Text(
                            title,
                            style: NdTextStyle.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      Text(
                        '${(file.progress * 100).round()}%',
                        style: NdTextStyle.caption.merge(NdTextStyle.tnum),
                      ),
                    ],
                  ),
                  NdProgress(
                    label: '文件传输进度',
                    value: file.progress,
                    color: file.incoming ? p.accent : p.amber,
                  ),
                  _detail(context, '路径：${file.hostPath}'),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _received(BuildContext context, HostTransferActivity file) {
    final p = context.nd;
    final directory = notices.receivedDirectory;
    final locationLabel = notices.receivedAcrossDirectories ? '最近存放路径' : '存放路径';
    return _NoticeCard(
      key: const ValueKey('host-file-received'),
      children: [
        Row(
          children: [
            const Expanded(child: _Brand()),
            _close('关闭接收通知', HostTransferNoticeAction.dismissReceived, file),
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: NdSpace.md,
          children: [
            _icon(
              p.green.withValues(alpha: 0.15),
              NdIcon(NdGlyph.download, color: p.greenText, size: 24),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: NdSpace.xs,
                children: [
                  Text(
                    '已接收 ${notices.receivedCount} 个文件',
                    style: NdTextStyle.heading,
                  ),
                  _detail(context, '文件来源：${file.peer}'),
                  if (file.peerCode.isNotEmpty)
                    _detail(context, '设备代码：${formatDeviceId(file.peerCode)}'),
                  _detail(context, '$locationLabel：$directory'),
                ],
              ),
            ),
          ],
        ),
        Row(
          spacing: NdSpace.sm,
          children: [
            Expanded(
              child: NdButton(
                variant: NdButtonVariant.secondary,
                onPressed: directory.isEmpty
                    ? null
                    : () => onAction(
                        HostTransferNoticeAction.openDirectory,
                        file.id,
                      ),
                child: const Text('打开文件夹'),
              ),
            ),
            Expanded(
              child: NdButton(
                variant: NdButtonVariant.accent,
                onPressed: () =>
                    onAction(HostTransferNoticeAction.dismissReceived, file.id),
                child: const Text('好的'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _sent(BuildContext context, HostTransferActivity file) {
    final p = context.nd;
    final message = '已向 ${file.peer} 传出「${file.fileName}」';
    return AnimatedOpacity(
      key: ValueKey(('host-file-outgoing', file.id)),
      opacity: notices.outgoingFading ? 0 : 1,
      duration: NdMotion.feedback,
      curve: NdMotion.ease,
      child: IgnorePointer(
        ignoring: notices.outgoingFading,
        child: _NoticeCard(
          children: [
            Row(
              spacing: NdSpace.sm,
              children: [
                NdIcon(NdGlyph.success, color: p.greenText, size: 16),
                Expanded(
                  child: Tooltip(
                    message: message,
                    child: Text(
                      message,
                      style: NdTextStyle.body,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                _close(
                  '关闭传出通知',
                  HostTransferNoticeAction.dismissOutgoing,
                  file,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _close(
    String label,
    HostTransferNoticeAction action,
    HostTransferActivity file,
  ) => NdIconButton(
    glyph: NdGlyph.close,
    tooltip: label,
    size: NdButtonSize.sm,
    onPressed: () => onAction(action, file.id),
  );

  Widget _detail(BuildContext context, String text) => Tooltip(
    message: text,
    child: Text(
      text,
      style: NdTextStyle.caption
          .merge(NdTextStyle.tnum)
          .copyWith(color: context.nd.textSecondary),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
  );

  static Widget _icon(Color background, Widget child) => Container(
    width: 40,
    height: 40,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(NdRadius.md),
    ),
    child: child,
  );
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(NdRadius.lg),
      boxShadow: context.nd.elevation,
    ),
    child: NdCard(
      padding: const EdgeInsets.all(NdSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: NdSpace.sm,
        children: children,
      ),
    ),
  );
}

class _Brand extends StatelessWidget {
  const _Brand({this.showHostLabel = false});
  final bool showHostLabel;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      spacing: NdSpace.xs,
      children: [
        const TwinsillMark(size: NdSpace.lg),
        Flexible(
          child: Text(
            '邻窗 NexDesk',
            style: NdTextStyle.heading.copyWith(color: p.accentText),
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
          ),
        ),
        if (showHostLabel) const NdBadge('被控端提示'),
      ],
    );
  }
}
