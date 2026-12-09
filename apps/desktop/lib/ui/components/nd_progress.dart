import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';

class NdProgress extends StatelessWidget {
  const NdProgress({super.key, this.value, this.label, this.color});

  final double? value;
  final String? label;
  final Color? color;

  @override
  Widget build(BuildContext context) => LinearProgressIndicator(
    minHeight: 6,
    borderRadius: BorderRadius.circular(NdRadius.sm),
    color: color ?? context.nd.accent,
    backgroundColor: context.nd.bgSubtle,
    semanticsLabel: label,
    value: value,
  );
}
