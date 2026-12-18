import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';

/// Single source for the settings and in-session previews. These are
/// informational, never toggles or a claim of protection on this connection.
enum PlannedFeature {
  virtualDisplay('虚拟屏幕', '为被控电脑增加一块独立的显示区域。'),
  displayOff('关闭被控显示器', '在支持的设备上关闭实体显示器并继续远控。');

  const PlannedFeature(this.label, this.description);
  final String label, description;
  String get status => '计划支持';
  String get hint => '$label · $status\n$description';
}

class PlannedFeatureInfo extends StatefulWidget {
  const PlannedFeatureInfo(this.feature, {super.key});
  final PlannedFeature feature;

  @override
  State<PlannedFeatureInfo> createState() => _PlannedFeatureInfoState();
}

class _PlannedFeatureInfoState extends State<PlannedFeatureInfo> {
  final _tooltip = GlobalKey<TooltipState>();

  @override
  Widget build(BuildContext context) => Tooltip(
    key: _tooltip,
    message: widget.feature.hint,
    child: IconButton(
      icon: const NdIcon(NdGlyph.info, size: 16),
      iconSize: 16,
      visualDensity: VisualDensity.compact,
      onPressed: () => _tooltip.currentState?.ensureTooltipVisible(),
    ),
  );
}
