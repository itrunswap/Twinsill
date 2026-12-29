part of 'devices_page.dart';

class _DeviceGroupHeader extends StatelessWidget {
  const _DeviceGroupHeader(this.label, {this.count});

  final String label;
  final String? count;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      NdSpace.sm,
      NdSpace.sm,
      NdSpace.sm,
      NdSpace.xs,
    ),
    child: Row(
      spacing: NdSpace.sm,
      children: [
        Expanded(
          child: Text(
            label,
            style: NdTextStyle.caption.copyWith(
              color: context.nd.textMuted,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        if (count case final total?) NdBadge(total),
      ],
    ),
  );
}

class _DeviceAvatar extends StatelessWidget {
  const _DeviceAvatar({
    required this.icon,
    required this.online,
    required this.background,
    this.large = false,
  });

  final NdGlyph icon;
  final bool online, large;
  final Color background;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final size = large ? 42.0 : 30.0;
    final dot = large ? 10.0 : 8.0;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: online ? p.accentSoft : p.bgSubtle,
        borderRadius: BorderRadius.circular(large ? NdRadius.lg : NdRadius.md),
      ),
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          NdIcon(
            icon,
            size: size / 2,
            color: online ? p.accentText : p.iconMuted,
          ),
          PositionedDirectional(
            bottom: -1,
            end: -1,
            child: Container(
              width: dot,
              height: dot,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: online ? p.green : p.iconMuted,
                border: Border.all(width: 1.5, color: background),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DeviceListItem extends StatefulWidget {
  const _DeviceListItem({
    super.key,
    this.cloud,
    required this.name,
    required this.icon,
    required this.subtitle,
    required this.online,
    required this.selected,
    required this.onSelect,
    this.onQuickConnect,
    this.local = false,
    this.sessionBadge,
    this.fileConnected = false,
  });

  final String name;
  final NdGlyph icon;
  final String? subtitle;
  final bool online, selected, local, fileConnected;
  final CloudDevice? cloud;
  final Widget? sessionBadge;
  final VoidCallback onSelect;
  final VoidCallback? onQuickConnect;

  @override
  State<_DeviceListItem> createState() => _DeviceListItemState();
}

class _DeviceListItemState extends State<_DeviceListItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final quick = _hovered ? widget.onQuickConnect : null;
    final fill = widget.selected
        ? p.bgActive
        : _hovered
        ? p.bgHover
        : p.bgSurface;
    final row = Row(
      spacing: NdSpace.sm,
      children: [
        _DeviceAvatar(
          icon: widget.icon,
          online: widget.online,
          background: fill,
        ),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.label,
              ),
              if (widget.subtitle case final detail? when detail.isNotEmpty)
                Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyle.caption
                      .merge(NdTextStyle.tnum)
                      .copyWith(color: p.textSecondary),
                ),
            ],
          ),
        ),
        if (widget.cloud case final cloud?) CloudTags(cloud, compact: true),
        if (quick != null)
          SizedBox(width: NdButtonSize.sm.height)
        else if (widget.local)
          const NdBadge('本设备', tone: NdBadgeTone.blue)
        else if (widget.sessionBadge != null || widget.fileConnected)
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ?widget.sessionBadge,
              if (widget.fileConnected)
                const NdBadge('文件已连', tone: NdBadgeTone.blue),
            ],
          ),
      ],
    );
    // Keep the shortcut separate from row selection, including its focus and hit area.
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Stack(
        alignment: AlignmentDirectional.centerEnd,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: NdDeviceActivation(
              onActivate: widget.onQuickConnect,
              child: NdTappable(
                selected: widget.selected,
                onPressed: widget.onSelect,
                builder: (context, states) => DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(NdRadius.md),
                    color: fill,
                    border: Border.all(
                      color: states.contains(WidgetState.focused)
                          ? p.borderFocus
                          : NexDeskPalette.clear,
                      strokeAlign: BorderSide.strokeAlignOutside,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: NdSpace.sm,
                      vertical: NdSpace.xs,
                    ),
                    child: row,
                  ),
                ),
              ),
            ),
          ),
          if (quick != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: NdSpace.sm),
              child: NdIconButton(
                glyph: NdGlyph.mouse,
                size: NdButtonSize.sm,
                tooltip: widget.sessionBadge == null ? '快速远控' : '返回会话',
                onPressed: quick,
              ),
            ),
        ],
      ),
    );
  }
}

class _LocalDeviceBanner extends StatelessWidget {
  const _LocalDeviceBanner({
    required this.name,
    required this.code,
    required this.modeLabel,
    required this.online,
    required this.copyCode,
    required this.copyInvitation,
    required this.incoming,
  });

  final String name, code, modeLabel;
  final bool online;
  final Widget copyCode, copyInvitation;
  final Widget? incoming;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final fill = p.workspaceHighlight;
    final identity = Row(
      spacing: NdSpace.md,
      children: [
        _DeviceAvatar(
          icon: deviceOsGlyph(Platform.operatingSystem),
          online: online,
          background: fill,
        ),
        Expanded(
          child: Wrap(
            spacing: NdSpace.sm,
            runSpacing: NdSpace.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Tooltip(
                message: name,
                child: Text(
                  name,
                  style: NdTextStyle.heading,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const NdBadge('本设备', tone: NdBadgeTone.blue),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Tooltip(
                      message: code,
                      child: Text(
                        code,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyle.body
                            .merge(NdTextStyle.tnum)
                            .copyWith(color: p.textSecondary),
                      ),
                    ),
                  ),
                  copyCode,
                ],
              ),
              NdBadge(modeLabel),
            ],
          ),
        ),
      ],
    );
    return Container(
      key: const ValueKey('devices-local-banner'),
      padding: const EdgeInsets.symmetric(
        horizontal: NdSpace.md,
        vertical: NdSpace.sm,
      ),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(NdRadius.filled),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.sm,
        children: [
          LayoutBuilder(
            builder: (context, bounds) =>
                bounds.maxWidth < 370 * _buttonScale(context)
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: NdSpace.sm,
                    children: [identity, copyInvitation],
                  )
                : Row(
                    spacing: NdSpace.md,
                    children: [
                      Expanded(child: identity),
                      copyInvitation,
                    ],
                  ),
          ),
          if (incoming case final controls?) ...[
            Divider(height: 1, thickness: 1, color: p.border),
            controls,
          ],
        ],
      ),
    );
  }
}

class _WorkbenchDevice extends StatelessWidget {
  const _WorkbenchDevice({
    super.key,
    required this.entry,
    required this.listView,
    required this.selected,
    required this.status,
    required this.sessionBadge,
    required this.fileConnected,
    required this.open,
    required this.control,
    required this.view,
    required this.files,
  });

  final _DeviceEntry entry;
  final bool listView, selected, fileConnected;
  final String status;
  final NdBadge? sessionBadge;
  final VoidCallback open;
  final VoidCallback? control, view, files;

  // A disabled shortcut must not pass a tap to the surrounding card or row.
  Widget _shortcuts(Widget child) => NdDeviceActivation.shortcut(
    GestureDetector(excludeFromSemantics: true, onTap: () {}, child: child),
  );

  Widget _more() => NdMenu(
    width: 190,
    anchor: (menu) => NdIconButton(
      glyph: NdGlyph.more,
      size: NdButtonSize.sm,
      tooltip: '设备详情与更多操作',
      onPressed: menu.toggle,
    ),
    items: [
      NdMenuItem('设备详情', glyph: NdGlyph.info, onPressed: open),
      if (view != null)
        _viewOnlyItem(onPressed: view!, onWall: sessionBadge != null),
    ],
  );

  @override
  Widget build(BuildContext context) =>
      NdDeviceActivation(onActivate: control, child: _body(context));

  Widget _body(BuildContext context) {
    final p = context.nd;
    final display = entry.display;
    final online = status == '在线';
    final tone = online ? NdBadgeTone.green : NdBadgeTone.neutral;
    if (listView) {
      return NdDeviceListRow(
        display: display,
        online: online,
        selected: selected,
        subtitle: [
          display.subtitleCode ?? display.channel,
          ?entry.system,
        ].join(' · '),
        badges: [
          NdBadge(status, tone: tone),
          if (entry.cloud case final cloud?) CloudTags(cloud),
          if (entry.device.group.isNotEmpty) NdBadge(entry.device.group),
          if (entry.trusted) const NdBadge('已信任', tone: NdBadgeTone.green),
          ?sessionBadge,
          if (fileConnected) const NdBadge('文件已连', tone: NdBadgeTone.blue),
        ],
        onPressed: open,
        actions: _shortcuts(
          Wrap(
            spacing: NdSpace.xs,
            runSpacing: NdSpace.xs,
            alignment: WrapAlignment.end,
            children: [
              NdButton(
                variant: NdButtonVariant.accent,
                size: NdButtonSize.sm,
                glyph: NdGlyph.play,
                onPressed: control,
                child: Text(sessionBadge == null ? '远控' : '返回会话'),
              ),
              NdButton(
                size: NdButtonSize.sm,
                onPressed: files,
                child: const Text('文件'),
              ),
              _more(),
            ],
          ),
        ),
      );
    }
    return NdTappable(
      onPressed: open,
      selected: selected,
      builder: (context, states) => NdDeviceCard(
        display: display,
        selected: selected,
        focused: states.contains(WidgetState.focused),
        hovered: states.contains(WidgetState.hovered),
        cover: NdDeviceCover(
          height: 70,
          os: display.os,
          isLan: display.isLan,
          online: status == '未知' ? null : online,
          statusLabel: sessionBadge?.label ?? status,
          statusTone: sessionBadge?.tone ?? tone,
          topTrailing: DecoratedBox(
            decoration: BoxDecoration(
              color: p.bgCard.withValues(alpha: .84),
              borderRadius: BorderRadius.circular(NdRadius.sm),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (entry.cloud case final cloud?)
                  CloudTags(cloud, compact: true),
                NdDeviceActivation.shortcut(_more()),
              ],
            ),
          ),
        ),
        actions: _shortcuts(
          NdQuickConnectCapsule(
            compact: MediaQuery.sizeOf(context).height < 640,
            returnToSession: sessionBadge != null,
            onControl: control,
            onFiles: files,
          ),
        ),
      ),
    );
  }
}

class _DeviceHero extends StatelessWidget {
  const _DeviceHero({
    required this.name,
    required this.icon,
    required this.online,
    required this.status,
    required this.child,
    this.subtitle,
    this.trailing,
  });

  final String name;
  final NdGlyph icon;
  final bool online;
  final Widget status, child;
  final Widget? subtitle, trailing;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final fill = p.workspaceHighlight;
    return Container(
      decoration: BoxDecoration(
        color: fill,
        border: Border.all(color: p.border),
        borderRadius: BorderRadius.circular(NdRadius.lg),
      ),
      padding: const EdgeInsets.all(NdSpace.lg),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final inline = bounds.maxWidth >= 320 * _buttonScale(context);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: NdSpace.md,
            children: [
              Row(
                spacing: NdSpace.md,
                children: [
                  _DeviceAvatar(
                    icon: icon,
                    online: online,
                    background: fill,
                    large: true,
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: NdSpace.sm,
                          runSpacing: NdSpace.xs,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: NdTextStyle.title.merge(NdTextStyle.tnum),
                            ),
                            status,
                          ],
                        ),
                        ?subtitle,
                      ],
                    ),
                  ),
                  if (trailing case final action? when inline) action,
                ],
              ),
              if (trailing case final action? when !inline) action,
              child,
            ],
          );
        },
      ),
    );
  }
}

class _DeviceAddress extends StatelessWidget {
  const _DeviceAddress({
    required this.address,
    required this.system,
    required this.onCopy,
  });

  final String? address;
  final String? system;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: NdSpace.xs,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.xs,
          children: [
            if (address case final address?)
              Flexible(
                child: Tooltip(
                  message: address,
                  child: Text(
                    address,
                    style: NdTextStyle.body
                        .merge(NdTextStyle.tnum)
                        .copyWith(color: p.textSecondary),
                  ),
                ),
              ),
            NdIconButton(
              glyph: NdGlyph.copy,
              size: NdButtonSize.sm,
              tooltip: '复制设备地址',
              onPressed: onCopy,
            ),
          ],
        ),
        if (system case final label?)
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: NdSpace.sm,
            children: [
              SizedBox(
                width: 1,
                height: 12,
                child: ColoredBox(color: p.borderStrong),
              ),
              Flexible(
                child: Text(
                  label,
                  style: NdTextStyle.caption.copyWith(color: p.textSecondary),
                ),
              ),
            ],
          ),
      ],
    );
  }
}

class _DeviceProperties extends StatelessWidget {
  const _DeviceProperties(this.rows);

  final List<_PropertyRow> rows;

  @override
  Widget build(BuildContext context) => NdCard(
    padding: const EdgeInsets.symmetric(
      horizontal: NdSpace.md,
      vertical: NdSpace.xs,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, row) in rows.indexed) ...[
          if (i > 0) Divider(height: 1, thickness: 1, color: context.nd.border),
          row,
        ],
      ],
    ),
  );
}

class _PropertyRow extends StatelessWidget {
  const _PropertyRow(this.label, this.value, {this.action});

  final String label, value;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final caption = Text(
      label,
      style: NdTextStyle.body.copyWith(color: p.textMuted),
    );
    final content = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: NdSpace.sm,
      children: [
        Text(
          value,
          style: NdTextStyle.body
              .merge(NdTextStyle.tnum)
              .copyWith(color: p.text),
        ),
        ?action,
      ],
    );
    return Container(
      constraints: const BoxConstraints(minHeight: 40),
      padding: const EdgeInsets.symmetric(vertical: NdSpace.xs),
      child: LayoutBuilder(
        builder: (context, bounds) =>
            bounds.maxWidth >= 224 * _buttonScale(context)
            ? Row(
                spacing: NdSpace.sm,
                children: [
                  caption,
                  Expanded(
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: content,
                    ),
                  ),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: NdSpace.xs,
                children: [caption, content],
              ),
      ),
    );
  }
}

double _buttonScale(BuildContext context) {
  final size = NdTextStyle.button.fontSize!;
  return math.max(1, MediaQuery.textScalerOf(context).scale(size) / size);
}

NdMenuItem _viewOnlyItem({
  required VoidCallback? onPressed,
  required bool onWall,
}) => NdMenuItem(
  '仅观看',
  glyph: NdGlyph.eye,
  hint: onWall ? '打开现有画面并暂停本机操作' : '只申请观看画面，不请求键鼠控制',
  onPressed: onPressed,
);

class _DeviceConnections extends StatelessWidget {
  const _DeviceConnections({
    required this.inDeck,
    required this.onWall,
    required this.idle,
    required this.canRequestFiles,
    required this.onConnect,
  });

  final bool inDeck, onWall, idle, canRequestFiles;
  final ValueChanged<DeviceConnectionMode> onConnect;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: NdSpace.sm,
    children: [
      Text(
        inDeck || onWall ? '会话操作' : '发起连接',
        style: NdTextStyle.caption.copyWith(color: context.nd.textSecondary),
      ),
      LayoutBuilder(builder: _actions),
    ],
  );

  Widget _actions(BuildContext context, BoxConstraints bounds) {
    final p = context.nd;
    final scale = _buttonScale(context);
    final width = bounds.maxWidth / scale;
    final compact = width >= 360 && width < 430;
    Widget button(
      NdGlyph icon,
      String label,
      VoidCallback? onPressed, {
      bool primary = false,
    }) {
      return NdButton(
        variant: primary ? NdButtonVariant.accent : NdButtonVariant.secondary,
        height: 40,
        padding: EdgeInsets.symmetric(horizontal: compact ? 0 : NdSpace.xs),
        onPressed: onPressed,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: compact ? NdSpace.xs : 6,
            children: [
              NdIcon(
                icon,
                size: compact ? 14 : 16,
                color: primary ? p.accentFg : p.textSecondary,
              ),
              Text(
                label,
                style: compact
                    ? NdTextStyle.button.copyWith(fontSize: 12)
                    : NdTextStyle.button,
              ),
            ],
          ),
        ),
      );
    }

    final actions = [
      (
        14,
        button(
          NdGlyph.mouse,
          inDeck ? '返回会话' : '远程控制',
          idle ? () => onConnect(DeviceConnectionMode.control) : null,
          primary: true,
        ),
      ),
      (
        10,
        button(
          NdGlyph.folder,
          '文件传输',
          canRequestFiles ? () => onConnect(DeviceConnectionMode.files) : null,
        ),
      ),
      ...[
        (
          10,
          button(
            NdGlyph.wall,
            onWall ? '查看屏幕墙' : '加入屏幕墙',
            idle ? () => onConnect(DeviceConnectionMode.wall) : null,
          ),
        ),
        if (!inDeck)
          (
            9,
            NdMenu(
              width: 190,
              anchor: (menu) =>
                  button(NdGlyph.more, '更多', idle ? menu.toggle : null),
              items: [
                _viewOnlyItem(
                  onPressed: idle
                      ? () => onConnect(DeviceConnectionMode.view)
                      : null,
                  onWall: onWall,
                ),
              ],
            ),
          ),
      ],
    ];
    if (width >= 360) {
      return Row(
        spacing: NdSpace.sm,
        children: [
          for (final (flex, action) in actions)
            Expanded(flex: flex, child: action),
        ],
      );
    }
    // Allow for the longest label (加入屏幕墙), icon, gap, padding and border.
    final minimum =
        5 * NdTextStyle.button.fontSize! * scale +
        16 +
        6 +
        2 * (NdSpace.xs + 1);
    final pair = bounds.maxWidth >= minimum * 2 + NdSpace.sm;
    return Wrap(
      spacing: NdSpace.sm,
      runSpacing: NdSpace.sm,
      children: [
        for (final (i, (_, action)) in actions.indexed)
          SizedBox(
            width: pair && !(actions.length.isOdd && i == actions.length - 1)
                ? (bounds.maxWidth - NdSpace.sm) / 2
                : bounds.maxWidth,
            child: action,
          ),
      ],
    );
  }
}
