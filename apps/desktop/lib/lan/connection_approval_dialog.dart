import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/session_permissions.dart';
import '../preview/native_preview.dart';
import '../transfer/transfer_center.dart' show formatByteSize;
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'host_controller.dart';
import 'native_collaboration.dart' show CollaborationCapability;

class ConnectionApprovalDialog extends StatefulWidget {
  const ConnectionApprovalDialog({
    super.key,
    required this.request,
    required this.onDecision,
    this.onSaveTo,
  });

  final HostRequest request;
  final ValueChanged<String>? onSaveTo;
  final void Function(String decision, int capabilities, bool remember)
  onDecision;

  @override
  State<ConnectionApprovalDialog> createState() =>
      _ConnectionApprovalDialogState();
}

class _ConnectionApprovalDialogState extends State<ConnectionApprovalDialog> {
  bool _remember = false;
  bool _picking = false;
  String? _saveTo;

  @override
  void didUpdateWidget(ConnectionApprovalDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.request, widget.request)) {
      _remember = false;
      _picking = false;
      _saveTo = null;
    }
  }

  Future<void> _chooseDestination() async {
    final request = widget.request;
    bool sameRequest() => identical(request, widget.request);
    setState(() => _picking = true);
    try {
      final path = await NativePreview.selectDirectory();
      if (mounted && sameRequest() && path != null && path.isNotEmpty) {
        _saveTo = path;
        widget.onSaveTo?.call(path);
      }
    } on PlatformException {
      if (mounted && sameRequest()) NdToastOverlay.show(context, '无法打开目录选择器。');
    } on MissingPluginException {
      if (mounted && sameRequest()) NdToastOverlay.show(context, '当前平台无法选择目录。');
    } finally {
      if (mounted && sameRequest()) setState(() => _picking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final request = widget.request;
    final decide = widget.onDecision;
    if (!request.videoEnabled &&
        request.capabilities == CollaborationCapability.fileDrop.bit) {
      final rows = request.delivery;
      final inbox =
          _saveTo ??
          (request.inbox.isEmpty ? '系统下载目录中的 Twinsill 文件夹' : request.inbox);
      return NdModal(
        title: '接收 ${rows.length} 项文件或文件夹？',
        closable: false,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => decide('deny', 0, false),
            child: const Text('拒绝'),
          ),
          if (widget.onSaveTo != null)
            NdButton(
              onPressed: _picking ? null : _chooseDestination,
              child: const Text('另存到…'),
            ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: rows.isEmpty || _picking
                ? null
                : () => decide('view', request.capabilities, false),
            child: const Text('接收'),
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${request.peer} 想向你发送以下项目。'),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 150),
              child: SingleChildScrollView(
                child: Text(
                  rows
                      .map(
                        (item) =>
                            '${item.$1}  ·  ${item.$2 == null ? "文件夹（含子项）" : formatByteSize(item.$2!)}',
                      )
                      .join('\n'),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text('本次保存到 $inbox\n对方不能浏览目录，也不能覆盖或删除已有文件。'),
          ],
        ),
      );
    }
    if (request.requestsShell) {
      return NdModal(
        title: '允许远程 Shell？',
        closable: false,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => decide('deny', 0, false),
            child: const Text('拒绝'),
          ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () => decide('view', HostRequest.shell, false),
            child: const Text('允许 Shell'),
          ),
        ],
        child: Text('${request.peer} 请求以当前系统账号运行命令。此授权仅用于本次连接。'),
      );
    }
    if (!request.videoEnabled) {
      final permissions = SessionPermissions(
        control: false,
        capabilities: request.approvedCapabilities('view'),
      );
      return NdModal(
        title: '允许文件传输？',
        closable: false,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => decide('deny', 0, false),
            child: const Text('拒绝'),
          ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () =>
                decide('view', permissions.effectiveCapabilities, false),
            child: const Text('允许文件传输'),
          ),
        ],
        child: Text(
          [
            '${request.peer} 请求访问本机的文件。',
            if (request.share case final scope?)
              scope.isEmpty ? '访问范围为当前账号可访问的全部目录。' : '共享文件夹为 $scope',
            permissions.summary,
          ].join('\n'),
        ),
      );
    }
    final audio = request.approvedCapabilities('view');
    final permissions = SessionPermissions(
      control: request.canControl,
      capabilities: request.approvedCapabilities('control'),
    );
    final scope = request.displays ? '本机显示器' : '当前共享画面';
    final viewing = audio == 0 ? '只能看到画面' : '可以看到画面并听到系统声音';
    void allowView() => decide('view', audio, request.canRemember && _remember);
    return NdModal(
      title: request.canControl ? '允许远程控制？' : '允许远程观看？',
      closable: false,
      actions: [
        NdButton(
          variant: NdButtonVariant.ghost,
          onPressed: () => decide('deny', 0, false),
          child: const Text('拒绝'),
        ),
        if (request.canControl)
          NdButton(onPressed: allowView, child: const Text('仅允许观看')),
        NdButton(
          variant: NdButtonVariant.accent,
          onPressed: request.canControl
              ? () => decide(
                  'control',
                  permissions.effectiveCapabilities,
                  request.canRemember && _remember,
                )
              : allowView,
          child: Text(request.canControl ? '允许控制' : '允许观看'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          Text('${request.peer} 请求连接$scope。'),
          if (request.canControl)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: NdSpace.xs,
              children: [
                Text('允许控制将授予以下权限', style: NdTextStyle.heading),
                Text(permissions.summary),
              ],
            ),
          if (request.controlNotice case final notice?) Text(notice),
          Text(
            request.canControl
                ? '选择「仅允许观看」后，对方$viewing，无法操作本机。'
                : '对方$viewing，无法操作本机。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (request.canRemember)
            NdCheckbox(
              label: '信任此设备 30 天',
              subtitle: '仅在本次批准的权限范围内免确认。',
              value: _remember,
              onChanged: (value) => setState(() => _remember = value),
            ),
        ],
      ),
    );
  }
}
