part of 'settings_page.dart';

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({
    required this.title,
    required this.description,
    required this.rows,
  });
  final String title, description;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: NdSpace.lg),
    child: NdSectionCard(
      title: title,
      description: description,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, row) in rows.indexed) ...[
            if (index != 0) Divider(height: 1, color: context.nd.border),
            row,
          ],
        ],
      ),
    ),
  );
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.title,
    required this.description,
    required this.control,
    this.tag,
  });
  final String title, description;
  final Widget control;
  final String? tag;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: NdSpace.md),
    child: LayoutBuilder(
      builder: (context, size) {
        final palette = context.nd;
        final label = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: NdSpace.sm,
              runSpacing: NdSpace.xs,
              children: [
                Text(
                  title,
                  style: NdTextStyle.label.copyWith(color: palette.text),
                ),
                if (tag case final value?) NdBadge(value),
              ],
            ),
            const SizedBox(height: NdSpace.xs),
            Text(
              description,
              style: NdTextStyle.caption
                  .merge(NdTextStyle.tnum)
                  .copyWith(color: palette.textSecondary),
            ),
          ],
        );
        return size.maxWidth < 440
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  label,
                  const SizedBox(height: NdSpace.sm),
                  control,
                ],
              )
            : Row(
                children: [
                  Expanded(child: label),
                  const SizedBox(width: NdSpace.lg),
                  control,
                ],
              );
      },
    ),
  );
}

class _SettingsDisclosure extends StatefulWidget {
  const _SettingsDisclosure({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  State<_SettingsDisclosure> createState() => _SettingsDisclosureState();
}

class _SettingsDisclosureState extends State<_SettingsDisclosure> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NdTappable(
          expanded: _expanded,
          onPressed: () => setState(() => _expanded = !_expanded),
          builder: (context, states) => Container(
            padding: const EdgeInsets.all(NdSpace.sm),
            decoration: BoxDecoration(
              color: states.contains(WidgetState.hovered)
                  ? p.bgHover
                  : p.bgSubtle,
              borderRadius: BorderRadius.circular(NdRadius.sm),
              border: Border.all(
                color: states.contains(WidgetState.focused)
                    ? p.borderFocus
                    : NexDeskPalette.clear,
              ),
            ),
            child: Row(
              spacing: NdSpace.sm,
              children: [
                Expanded(
                  child: Text(
                    widget.label,
                    style: NdTextStyle.label.copyWith(color: p.text),
                  ),
                ),
                NdIcon(
                  _expanded ? NdGlyph.chevronDown : NdGlyph.chevronRight,
                  size: 16,
                  color: p.textSecondary,
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(top: NdSpace.md),
            child: widget.child,
          ),
      ],
    );
  }
}

class _VerificationModes extends StatelessWidget {
  const _VerificationModes(this.host);
  final HostController? host;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final directory in [true, false])
        _SettingRow(
          title: directory ? '设备 ID' : '局域网直连',
          description: host?.hasSecurityPassword(directory) == true
              ? '已设置安全密码'
              : '尚未设置安全密码',
          control: ConnectionModeMenu(host: host, directory: directory),
        ),
    ],
  );
}

class _PercentSlider extends StatefulWidget {
  const _PercentSlider({
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });
  final int value, min, max;
  final ValueChanged<int>? onChanged;

  @override
  State<_PercentSlider> createState() => _PercentSliderState();
}

class _PercentSliderState extends State<_PercentSlider> {
  double? _value;

  @override
  Widget build(BuildContext context) {
    final value = _value ?? widget.value.toDouble();
    return SizedBox(
      width: 216,
      child: Row(
        children: [
          Expanded(
            child: NdSlider(
              min: widget.min.toDouble(),
              max: widget.max.toDouble(),
              divisions: (widget.max - widget.min) ~/ 10,
              value: value,
              onChanged: widget.onChanged == null
                  ? null
                  : (next) => setState(() => _value = next),
              onChangeEnd: widget.onChanged == null
                  ? null
                  : (next) {
                      setState(() => _value = null);
                      widget.onChanged!(next.round());
                    },
            ),
          ),
          Text(
            '${value.round()}%',
            style: NdTextStyle.caption
                .merge(NdTextStyle.mono)
                .copyWith(color: context.nd.textSecondary),
          ),
        ],
      ),
    );
  }
}
