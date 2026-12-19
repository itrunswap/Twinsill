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
    const surfaceKey = ValueKey('file-center-drop-surface');
    const minHeight = 164.0;
    final p = context.nd;
    final staged = paths.isNotEmpty;
    final addFile = busy ? null : () => pick(directory: false);
    final addFolder = busy ? null : () => pick(directory: true);
    if (!staged) {
      return NdDropZone.inline(
        key: surfaceKey,
        label: '将文件或文件夹拖放到此处',
        subtitle: '点击选择文件，或一次拖入多个项目',
        minHeight: minHeight,
        highlighted: hovering,
        onPressed: addFile,
        actions: [
          NdButton(
            variant: NdButtonVariant.secondary,
            glyph: NdGlyph.add,
            onPressed: addFile,
            child: const Text('添加文件'),
          ),
          NdButton(
            variant: NdButtonVariant.subtle,
            glyph: NdGlyph.folderPlus,
            onPressed: addFolder,
            child: const Text('添加文件夹'),
          ),
        ],
      );
    }
    final hintStyle = NdTextStyle.caption.copyWith(color: p.textMuted);
    return Container(
      key: surfaceKey,
      constraints: const BoxConstraints(minHeight: minHeight),
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.lg,
        vertical: NdSpace.md,
      ),
      decoration: BoxDecoration(
        color: hovering ? p.accentSoft : p.bgCard,
        border: Border.all(
          color: hovering ? p.accent : p.border,
          width: hovering ? 1.5 : 1,
        ),
        borderRadius: BorderRadius.circular(NdRadius.lg),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.sm,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: NdSpace.sm,
            runSpacing: NdSpace.xs,
            children: [
              _CardTitle(
                glyph: NdGlyph.uploadCloud,
                iconSize: 24,
                title: '待发送 · ${paths.length} 项',
              ),
              Wrap(
                spacing: NdSpace.xs,
                runSpacing: NdSpace.xs,
                children: [
                  NdButton(
                    size: NdButtonSize.sm,
                    variant: NdButtonVariant.subtle,
                    glyph: NdGlyph.add,
                    onPressed: addFile,
                    child: const Text('文件'),
                  ),
                  NdButton(
                    size: NdButtonSize.sm,
                    variant: NdButtonVariant.subtle,
                    glyph: NdGlyph.add,
                    onPressed: addFolder,
                    child: const Text('文件夹'),
                  ),
                  NdButton(
                    size: NdButtonSize.sm,
                    variant: NdButtonVariant.ghost,
                    onPressed: busy ? null : clear,
                    child: const Text('清空'),
                  ),
                ],
              ),
            ],
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 92),
            child: SingleChildScrollView(
              primary: false,
              child: Wrap(
                spacing: NdSpace.sm,
                runSpacing: NdSpace.xs,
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
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: NdSpace.sm,
            children: [
              Text('继续拖入文件可追加', style: hintStyle),
              Text('SHA-256 校验', style: hintStyle),
            ],
          ),
        ],
      ),
    );
  }
}

class _CardTitle extends StatelessWidget {
  const _CardTitle({
    required this.glyph,
    required this.iconSize,
    required this.title,
  });

  final NdGlyph glyph;
  final double iconSize;
  final String title;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: NdSpace.sm,
      children: [
        Container(
          width: iconSize,
          height: iconSize,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: p.accentSoft,
            borderRadius: BorderRadius.circular(NdRadius.md),
          ),
          child: NdIcon(glyph, size: 14, color: p.accentText),
        ),
        Flexible(
          child: Text(
            title,
            style: NdTextStyle.heading.copyWith(color: p.text),
          ),
        ),
      ],
    );
  }
}

class _QuickAddressCard extends StatelessWidget {
  const _QuickAddressCard({
    required this.controller,
    required this.busy,
    required this.duplicate,
    required this.issue,
    required this.onChanged,
    required this.onSubmitted,
    required this.onPaste,
  });

  final TextEditingController controller;
  final bool busy, duplicate;
  final String? issue;
  final VoidCallback onChanged, onSubmitted, onPaste;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final empty = controller.text.isEmpty;
    return NdCard(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          const _CardTitle(glyph: NdGlyph.link, iconSize: 28, title: '发送给指定设备'),
          Text(
            '直接输入对方的 9 位设备代码或局域网 IP，无需先添加设备。',
            style: NdTextStyle.caption.copyWith(color: p.textSecondary),
          ),
          NdInput(
            controller: controller,
            fieldKey: const ValueKey('file-center-target'),
            hint: '例如 884 201 936 或 192.168.1.8',
            enabled: !busy,
            autocorrect: false,
            onChanged: (_) => onChanged(),
            onSubmitted: (_) => onSubmitted(),
            suffix: NdIconButton(
              glyph: empty ? NdGlyph.paste : NdGlyph.close,
              size: NdButtonSize.sm,
              tooltip: empty ? '粘贴' : '清空输入',
              onPressed: busy
                  ? null
                  : empty
                  ? onPaste
                  : () {
                      controller.clear();
                      onChanged();
                    },
            ),
          ),
          Text(
            issue ?? (duplicate ? '已匹配下方勾选设备，发送时自动去重' : '支持与下方勾选的设备同时发送'),
            style: NdTextStyle.caption.copyWith(
              color: issue != null
                  ? p.dangerText
                  : duplicate
                  ? p.accentText
                  : p.textMuted,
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
