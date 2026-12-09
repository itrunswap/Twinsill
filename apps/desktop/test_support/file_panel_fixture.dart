import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/transfer/dual_pane_file_browser.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';
import 'package:twinsill_desktop/transfer/transfer_queue_drawer.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/theme/nd_theme.dart';

/// Test harness for the native browser and queue acceptance checks.
class FilePanel extends StatefulWidget {
  const FilePanel({
    super.key,
    required this.native,
    required this.viewer,
    required this.capabilities,
    this.transfers,
    this.deviceLabel = '被控端',
    this.initialDirectory = '',
    this.embedded = false,
  });

  final NativeCollaboration native;
  final int viewer, capabilities;
  final TransferCenter? transfers;
  final String deviceLabel, initialDirectory;
  final bool embedded;

  @override
  State<FilePanel> createState() => _FilePanelState();
}

class _FilePanelState extends State<FilePanel> {
  late final _center =
      widget.transfers ??
      TransferCenter.withTransport(
        widget.native.request,
        widget.native.inspect,
      );

  TransferTarget get _target =>
      (viewer: widget.viewer, label: widget.deviceLabel);

  @override
  void initState() {
    super.initState();
    if (widget.transfers == null &&
        (canReadFiles(widget.capabilities) ||
            canWriteFiles(widget.capabilities))) {
      _center.setSessions(this, [_target]);
    }
  }

  @override
  void dispose() {
    if (widget.transfers == null) _center.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final height = math.max(
      0.0,
      math.min(592.0, MediaQuery.sizeOf(context).height - 160),
    );
    final browser = DualPaneFileBrowser(
      native: widget.native,
      transfers: _center,
      target: _target,
      capabilities: widget.capabilities,
      initialDirectory: widget.initialDirectory,
    );
    if (widget.embedded) return SizedBox(height: height, child: browser);
    return NdModal(
      title: '文件传输',
      width: 1040,
      scrollable: false,
      closable: false,
      actions: [
        NdButton(
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭文件面板'),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.all(NdSpace.md),
        child: SizedBox(
          height: height,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: NdSpace.sm,
            children: [
              Expanded(child: browser),
              TransferQueueDrawer(
                transfers: _center,
                viewer: widget.viewer,
                initiallyExpanded: _center.tasksFor(widget.viewer).isNotEmpty,
                maxBodyHeight: (height * .34).clamp(64.0, 168.0),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
