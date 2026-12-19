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
      description: description.isEmpty ? null : description,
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

class _CoverPreview extends StatelessWidget {
  const _CoverPreview({
    required this.style,
    required this.selected,
    required this.onPressed,
  });

  final DeviceCoverStyle style;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final radius = BorderRadius.circular(NdRadius.md);
    final label = style == DeviceCoverStyle.soft ? '柔光微景（推荐）' : '深邃石板（高对比）';
    return NdTappable(
      key: ValueKey('settings-cover-preview-${style.name}'),
      selected: selected,
      onPressed: onPressed,
      builder: (context, states) {
        final focused = states.contains(WidgetState.focused);
        final hovered = states.contains(WidgetState.hovered);
        return Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: selected ? p.accentSoft : p.bgCard,
            borderRadius: radius,
            boxShadow: [p.keyboardFocusShadow(focused)],
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(
              color: selected || focused
                  ? p.accent
                  : hovered
                  ? p.borderStrong
                  : p.border,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NdDeviceCover(
                style: style,
                height: 52,
                os: 'windows',
                isLan: false,
                online: true,
                statusLabel: '在线',
                statusTone: NdBadgeTone.green,
              ),
              Padding(
                padding: const EdgeInsets.all(NdSpace.sm),
                child: Row(
                  spacing: NdSpace.xs,
                  children: [
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyle.caption.copyWith(
                          color: selected ? p.accentText : p.textSecondary,
                        ),
                      ),
                    ),
                    if (selected)
                      NdIcon(NdGlyph.check, size: 14, color: p.accentText),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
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
            if (description.isNotEmpty) ...[
              const SizedBox(height: NdSpace.xs),
              Text(
                description,
                style: NdTextStyle.caption
                    .merge(NdTextStyle.tnum)
                    .copyWith(color: palette.textSecondary),
              ),
            ],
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

class _VerificationModes extends StatelessWidget {
  const _VerificationModes(this.host);
  final HostController? host;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final directory in [true, false])
        _SettingRow(
          title: directory ? '设备 ID 验证方式' : '局域网验证方式',
          description: host?.hasSecurityPassword(directory) == true
              ? '已设置安全密码'
              : '尚未设置安全密码',
          control: ConnectionModeMenu(
            host: host,
            directory: directory,
            compactLabels: true,
          ),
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
