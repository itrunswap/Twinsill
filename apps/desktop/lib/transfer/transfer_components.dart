part of 'transfer_page.dart';

class _StagingBand extends StatelessWidget {
  const _StagingBand({
    required this.hovering,
    required this.busy,
    required this.paths,
    required this.pick,
    required this.remove,
    required this.clear,
  });
  final bool hovering, busy;
  final Map<String, bool> paths;
  final Future<void> Function({required bool directory}) pick;
  final ValueChanged<String> remove;
  final VoidCallback clear;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final staged = paths.isNotEmpty;
    final intro = Row(
      spacing: NdSpace.md,
      children: [
        Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: p.accentSoft,
            borderRadius: BorderRadius.circular(NdRadius.filled),
          ),
          child: NdIcon(NdGlyph.uploadCloud, size: 21, color: p.accentText),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2,
            children: [
              Text(
                staged ? '已准备 ${paths.length} 个待发项目' : '将文件或文件夹拖到这里',
                style: NdTextStyle.heading,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                staged ? '支持断点续传与 SHA-256 校验' : '点选下方设备发送，或打开双栏窗口浏览文件',
                style: NdTextStyle.caption.copyWith(color: p.textSecondary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ],
    );
    final variant = staged ? NdButtonVariant.subtle : NdButtonVariant.secondary;
    final buttons = Wrap(
      spacing: 6,
      runSpacing: NdSpace.xs,
      children: [
        NdButton(
          size: NdButtonSize.sm,
          variant: variant,
          glyph: NdGlyph.add,
          onPressed: busy ? null : () => pick(directory: false),
          child: const Text('添加文件'),
        ),
        NdButton(
          size: NdButtonSize.sm,
          variant: variant,
          glyph: NdGlyph.folderPlus,
          onPressed: busy ? null : () => pick(directory: true),
          child: const Text('添加文件夹'),
        ),
        if (staged)
          NdButton(
            size: NdButtonSize.sm,
            variant: NdButtonVariant.ghost,
            onPressed: busy ? null : clear,
            child: const Text('清空'),
          ),
      ],
    );
    return Container(
      key: const ValueKey('file-center-drop-surface'),
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.lg,
        vertical: NdSpace.md,
      ),
      decoration: BoxDecoration(
        color: hovering
            ? p.accentSoft
            : staged
            ? p.bgCard
            : p.workspaceHighlight,
        border: Border.all(
          color: hovering ? p.accent : p.border,
          width: hovering ? 1.5 : 1,
        ),
        borderRadius: BorderRadius.circular(NdRadius.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          LayoutBuilder(
            builder: (context, size) => size.maxWidth < (staged ? 490 : 440)
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: NdSpace.sm,
                    children: [intro, buttons],
                  )
                : Row(
                    spacing: NdSpace.sm,
                    children: [
                      Expanded(child: intro),
                      buttons,
                    ],
                  ),
          ),
          if (staged)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 72),
              child: SingleChildScrollView(
                primary: false,
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final MapEntry(key: path, value: directory)
                        in paths.entries)
                      NdButton(
                        key: ValueKey(('file-center-path', path)),
                        size: NdButtonSize.sm,
                        variant: NdButtonVariant.subtle,
                        glyph: directory ? NdGlyph.folder : NdGlyph.file,
                        trailing: const NdIcon(NdGlyph.close, size: NdSpace.md),
                        onPressed: busy ? null : () => remove(path),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 160),
                          child: Tooltip(
                            message: '移除 ${fileName(path)}',
                            child: Text(
                              fileName(path),
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _RecipientTile extends StatelessWidget {
  const _RecipientTile({
    super.key,
    required this.item,
    required this.list,
    required this.selected,
    required this.toggle,
    required this.open,
    required this.disconnect,
  });

  final FileCenterDevice item;
  final bool list, selected;
  final VoidCallback? toggle, open, disconnect;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final online = item.connected || item.online == true;
    final display = item.display;
    final disconnectButton = NdIconButton(
      glyph: NdGlyph.linkOff,
      size: NdButtonSize.sm,
      tooltip: '断开 ${item.label} 的文件连接',
      onPressed: disconnect,
    );
    final openButton = NdButton(
      key: ValueKey(('file-center-open', item.target)),
      variant: item.connected
          ? NdButtonVariant.navigation
          : NdButtonVariant.subtle,
      size: NdButtonSize.sm,
      active: item.connected,
      padding: const EdgeInsets.symmetric(horizontal: 7),
      trailing: const NdIcon(NdGlyph.external, size: 14),
      onPressed: open,
      child: Text(
        list
            ? (item.connected ? '聚焦双栏' : '双栏窗口')
            : (item.connected ? '聚焦' : '双栏'),
      ),
    );
    return Semantics(
      key: ValueKey(('file-center-select', item.target)),
      selected: selected,
      enabled: toggle != null,
      child: list
          ? NdDeviceListRow(
              display: display,
              online: online,
              subtitle: item.detail,
              selected: selected,
              muted: !item.canSelect,
              onPressed: toggle,
              leading: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  color: selected ? p.accent : p.bgCard,
                  border: Border.all(
                    color: selected ? p.accent : p.borderStrong,
                  ),
                  borderRadius: BorderRadius.circular(NdRadius.xs),
                ),
                child: selected
                    ? NdIcon(NdGlyph.check, size: 13, color: p.accentFg)
                    : null,
              ),
              actions: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [if (item.connected) disconnectButton, openButton],
              ),
            )
          : NdTappable(
              onPressed: toggle,
              builder: (context, states) {
                final focused = states.contains(WidgetState.focused);
                final hover = states.contains(WidgetState.hovered);
                return NdDeviceCard(
                  display: display,
                  hovered: hover,
                  selected: selected,
                  focused: focused,
                  muted: !item.canSelect,
                  actions: openButton,
                  cover: NdDeviceCover(
                    os: display.os,
                    isLan: display.isLan,
                    online: item.connected ? true : item.online,
                    height: 74,
                    statusLabel: item.status,
                    statusTone: switch ((
                      item.writable,
                      item.connected,
                      online,
                    )) {
                      (false, _, _) => NdBadgeTone.neutral,
                      (_, true, _) => NdBadgeTone.blue,
                      (_, _, true) => NdBadgeTone.green,
                      _ => NdBadgeTone.neutral,
                    },
                    topTrailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: NdSpace.xs,
                      children: [
                        if (item.connected)
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: p.bgCard.withValues(alpha: .72),
                              borderRadius: BorderRadius.circular(NdRadius.sm),
                            ),
                            child: disconnectButton,
                          ),
                        if (selected)
                          const NdDeviceTag('已选', selected: true)
                        else if (item.canSelect)
                          Container(
                            width: 17,
                            height: 17,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: p.bgCard.withValues(alpha: .65),
                              border: Border.all(
                                color: p.textSecondary.withValues(alpha: .35),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}

class _LiveTransfers extends StatelessWidget {
  const _LiveTransfers({
    required this.tasks,
    required this.count,
    required this.progress,
    required this.expanded,
    required this.onPressed,
  });

  final Iterable<TransferTask> tasks;
  final int count;
  final double progress;
  final bool expanded;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final clean = tasks.every(
      (task) =>
          task.phase == 'complete' && task.skipped == 0 && task.omitted == 0,
    );
    final color = count > 0
        ? p.accent
        : clean
        ? p.green
        : p.amber;
    final text = count > 0
        ? '传输中 $count 项 · ${(progress * 100).floor()}%'
        : clean
        ? '本次已完成 ${tasks.length} 项'
        : '本次已结束 ${tasks.length} 项';
    return NdTappable(
      key: const ValueKey('file-center-live-chip'),
      expanded: expanded,
      onPressed: onPressed,
      builder: (_, states) => Container(
        padding: const EdgeInsets.symmetric(
          horizontal: NdSpace.sm,
          vertical: 5,
        ),
        decoration: BoxDecoration(
          color: color.withValues(
            alpha: expanded || states.contains(WidgetState.hovered)
                ? .14
                : .075,
          ),
          borderRadius: BorderRadius.circular(NdRadius.pill),
          boxShadow: [
            p.keyboardFocusShadow(states.contains(WidgetState.focused)),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(shape: BoxShape.circle, color: color),
            ),
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.caption
                    .merge(NdTextStyle.tnum)
                    .copyWith(color: p.text),
              ),
            ),
            RotatedBox(
              quarterTurns: expanded ? 0 : 2,
              child: NdIcon(
                NdGlyph.chevronDown,
                color: p.textSecondary,
                size: 14,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
