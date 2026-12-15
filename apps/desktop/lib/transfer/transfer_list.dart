import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

double fileCenterInset(double width) => width >= 640
    ? NdSpace.xxl
    : width >= 420
    ? NdSpace.lg
    : NdSpace.sm;

/// A single surface shared by the device list and the loaded history rows.
class TransferList extends StatelessWidget {
  const TransferList({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.nested = false,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final bool nested;

  @override
  Widget build(BuildContext context) => NdDeviceCollection(
    listView: true,
    itemCount: itemCount,
    nested: nested,
    itemBuilder: (context, index, _) => itemBuilder(context, index),
  );
}
