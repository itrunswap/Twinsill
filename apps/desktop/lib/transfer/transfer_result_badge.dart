import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';
import 'transfer_center.dart';

class TransferResultBadge extends StatelessWidget {
  const TransferResultBadge({
    super.key,
    required this.task,
    this.showChecksum = false,
  });

  final TransferTask task;
  final bool showChecksum;

  @override
  Widget build(BuildContext context) {
    final label = task.completionLabel(showChecksum: showChecksum);
    final tone = task.verified
        ? NdBadgeTone.green
        : task.omitted > 0 || (task.phase == 'complete' && task.skipped > 0)
        ? NdBadgeTone.amber
        : NdBadgeTone.neutral;
    return Align(
      alignment: Alignment.centerLeft,
      child: Tooltip(
        message: label,
        child: NdBadge(label, tone: tone),
      ),
    );
  }
}
