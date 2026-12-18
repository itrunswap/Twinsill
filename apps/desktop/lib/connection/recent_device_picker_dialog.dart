part of 'add_device_dialogs.dart';

class RecentDevicePickerDialog extends StatefulWidget {
  const RecentDevicePickerDialog({
    super.key,
    this.title = '从近期连接添加',
    this.submitLabelBuilder,
    required this.choices,
    this.multiSelect = true,
    this.showGroup = false,
    this.onSwitchToAddress,
  });

  final String title;
  final String Function(int count)? submitLabelBuilder;
  final List<RecentDeviceChoice> choices;
  final bool multiSelect, showGroup;
  final VoidCallback? onSwitchToAddress;

  @override
  State<RecentDevicePickerDialog> createState() =>
      _RecentDevicePickerDialogState();
}

class _RecentDevicePickerDialogState extends State<RecentDevicePickerDialog> {
  final _search = TextEditingController();
  final _group = TextEditingController();
  final _selected = <SessionTarget>{};

  Iterable<(RecentDeviceChoice, DeviceDisplayInfo)> get _visibleRows sync* {
    final query = _search.text.trim().toLowerCase();
    for (final choice in widget.choices) {
      final device = choice.device;
      final display = DeviceDisplayInfo.resolve(device);
      if (query.isEmpty ||
          [
            display.title,
            ?display.hostName,
            display.code,
            device.address,
            device.group,
          ].any((text) => text.toLowerCase().contains(query))) {
        yield (choice, display);
      }
    }
  }

  // Only the multi-picker can intentionally carry choices across searches.
  Map<SessionTarget, RecentDevice> get _availableByTarget => {
    for (final choice
        in widget.multiSelect
            ? widget.choices
            : _visibleRows.map((row) => row.$1))
      if (choice.disabledReason == null)
        recentTarget(choice.device): choice.device,
  };

  @override
  void didUpdateWidget(RecentDevicePickerDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    _selected.retainAll(_availableByTarget.keys);
    if (!widget.multiSelect && _selected.length > 1) _selected.clear();
  }

  @override
  void dispose() {
    _search.dispose();
    _group.dispose();
    super.dispose();
  }

  void _submit() {
    final available = _availableByTarget;
    final devices = [for (final key in _selected) ?available[key]];
    if (devices.isEmpty) return;
    Navigator.pop(
      context,
      AddDeviceSelection.recent(devices, group: _groupName(_group)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = _visibleRows.toList();
    final available = {
      for (final row in rows)
        if (row.$1.disabledReason == null) recentTarget(row.$1.device),
    };
    final count = _selected.length;
    // Keep the search, group and actions visible at the minimum wall size.
    // On even shorter viewports let the complete form scroll.
    final scrollForm = MediaQuery.sizeOf(context).height < 380;
    return NdModal(
      title: widget.title,
      width: 488,
      scrollable: scrollForm,
      actions: [
        _Actions(
          widget.submitLabelBuilder?.call(count) ?? '添加并连接',
          count == 0 ? null : _submit,
          '通过 ID / IP 添加 →',
          widget.onSwitchToAddress,
        ),
      ],
      child: Padding(
        padding: scrollForm
            ? EdgeInsets.zero
            : const EdgeInsets.all(NdSpace.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: NdSpace.sm,
          children: [
            NdSearchInput(
              controller: _search,
              autofocus: true,
              hint: '搜索设备名、ID 或 IP',
              onChanged: (_) => setState(() {
                if (!widget.multiSelect && _selected.isNotEmpty) {
                  _selected.retainAll(_availableByTarget.keys);
                }
              }),
              onSubmitted: (_) => _submit(),
            ),
            if (widget.multiSelect)
              Row(
                children: [
                  Expanded(
                    child: NdCheckbox(
                      label: '全选',
                      value:
                          available.isNotEmpty &&
                          _selected.containsAll(available),
                      onChanged: available.isEmpty
                          ? null
                          : (checked) => setState(() {
                              if (checked) {
                                _selected.addAll(available);
                              } else {
                                _selected.removeAll(available);
                              }
                            }),
                    ),
                  ),
                  Text(
                    '待添加 $count / ${_availableByTarget.length}',
                    style: NdTextStyle.caption
                        .merge(NdTextStyle.tnum)
                        .copyWith(color: context.nd.textSecondary),
                  ),
                ],
              ),
            Flexible(
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  border: Border.all(color: context.nd.border),
                  borderRadius: BorderRadius.circular(NdRadius.md),
                ),
                constraints: const BoxConstraints(maxHeight: 224),
                child: rows.isEmpty
                    ? SizedBox(
                        height: 96,
                        child: Center(
                          child: Text(
                            widget.choices.isEmpty ? '暂无近期连接' : '未找到匹配设备',
                            style: NdTextStyle.label.copyWith(
                              color: context.nd.textMuted,
                            ),
                          ),
                        ),
                      )
                    : ListView.separated(
                        shrinkWrap: true,
                        primary: false,
                        padding: EdgeInsets.zero,
                        itemCount: rows.length,
                        separatorBuilder: (context, _) =>
                            Divider(height: 1, color: context.nd.border),
                        itemBuilder: (_, index) {
                          final (choice, display) = rows[index];
                          final target = recentTarget(choice.device);
                          final selected = _selected.contains(target);
                          return _RecentRow(
                            key: ValueKey(('recent-device', target)),
                            choice: choice,
                            display: display,
                            selected: selected,
                            multi: widget.multiSelect,
                            toggle: choice.disabledReason != null
                                ? null
                                : () => setState(() {
                                    if (!widget.multiSelect) _selected.clear();
                                    if (selected && widget.multiSelect) {
                                      _selected.remove(target);
                                    } else {
                                      _selected.add(target);
                                    }
                                  }),
                          );
                        },
                      ),
              ),
            ),
            if (widget.showGroup) _GroupInput(_group, _submit),
          ],
        ),
      ),
    );
  }
}

class _RecentRow extends StatelessWidget {
  const _RecentRow({
    super.key,
    required this.choice,
    required this.display,
    required this.selected,
    required this.multi,
    required this.toggle,
  });

  final RecentDeviceChoice choice;
  final DeviceDisplayInfo display;
  final bool selected, multi;
  final VoidCallback? toggle;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final secondary = [
      ?display.subtitleCode,
      if (choice.device.group.isNotEmpty) choice.device.group,
    ].join(' · ');
    final status =
        choice.disabledReason ??
        (choice.inDeck
            ? '远控中'
            : switch (choice.online) {
                true => '在线',
                false => '离线',
                null => '状态未知',
              });
    return NdTappable(
      button: false,
      checked: selected,
      inMutuallyExclusiveGroup: !multi,
      onPressed: toggle,
      builder: (context, states) {
        final fill = selected
            ? p.bgActive
            : states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused)
            ? p.bgHover
            : p.bgElevated;
        return Container(
          padding: const EdgeInsets.symmetric(
            horizontal: NdSpace.md,
            vertical: NdSpace.sm,
          ),
          color: fill,
          child: Row(
            spacing: NdSpace.sm,
            children: [
              ExcludeFocus(
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    child: multi
                        ? NdCheckbox(
                            label: display.title,
                            iconOnly: true,
                            value: selected,
                            onChanged: toggle == null
                                ? null
                                : (_) => toggle?.call(),
                          )
                        : NdRadio<bool>(
                            value: true,
                            groupValue: selected,
                            label: '',
                            onChanged: toggle == null
                                ? null
                                : (_) => toggle?.call(),
                          ),
                  ),
                ),
              ),
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    height: 32,
                    width: 32,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: p.bgSubtle,
                      borderRadius: BorderRadius.circular(NdRadius.md),
                    ),
                    child: NdIcon(
                      deviceOsGlyph(display.os, lan: display.isLan),
                      size: 18,
                      color: p.textSecondary,
                    ),
                  ),
                  if (choice.online != null)
                    Positioned(
                      right: -1,
                      bottom: -1,
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            width: 2,
                            color: Color.alphaBlend(fill, p.bgElevated),
                          ),
                          color: choice.online == true ? p.green : p.textMuted,
                        ),
                      ),
                    ),
                ],
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      display.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyle.button.copyWith(
                        color: toggle == null ? p.textMuted : p.text,
                      ),
                    ),
                    if (secondary.isNotEmpty)
                      Text(
                        secondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyle.caption
                            .merge(NdTextStyle.tnum)
                            .copyWith(color: p.textSecondary),
                      ),
                  ],
                ),
              ),
              NdBadge(
                status,
                tone: choice.disabledReason != null || choice.inDeck
                    ? NdBadgeTone.blue
                    : choice.online == true
                    ? NdBadgeTone.green
                    : NdBadgeTone.neutral,
              ),
            ],
          ),
        );
      },
    );
  }
}
