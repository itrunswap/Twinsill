import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/session_permissions.dart';
import '../preview/native_preview.dart';
import '../transfer/transfer_center.dart' show formatByteSize;
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'host_controller.dart';
import 'native_collaboration.dart'
    show CollaborationCapability, canReadFiles, canWriteFiles;

class ConnectionApprovalDialog extends StatefulWidget {
  const ConnectionApprovalDialog({
    super.key,
    required this.request,
    required this.onDecision,
    this.onSaveTo,
    this.simple = false,
    this.allowFileChanges = false,
    this.onQuickFiles,
  });

  final HostRequest request;
  final bool simple, allowFileChanges;
  final ValueChanged<QuickFiles>? onQuickFiles;
  final ValueChanged<String>? onSaveTo;
  final void Function(String decision, int capabilities, bool remember)
  onDecision;

  @override
  State<ConnectionApprovalDialog> createState() =>
      _ConnectionApprovalDialogState();
}

class _ConnectionApprovalDialogState extends State<ConnectionApprovalDialog> {
  bool _remember = false;
  QuickFiles? _quick;
  bool _picking = false;
  String? _saveTo;

  @override
  void didUpdateWidget(ConnectionApprovalDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.request, widget.request)) {
      _quick = null;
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
      final bits = request.approvedCapabilities('view');
      final read = canReadFiles(bits);
      final write = canWriteFiles(bits);
      final remember = request.canRemember && _remember;
      final share = request.share;
      final identity = request.controller;
      return NdModal(
        title: '允许远程管理本机文件？',
        closable: false,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => decide('deny', 0, false),
            child: const Text('拒绝'),
          ),
          if (read)
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => decide(
                'view',
                CollaborationCapability.fileRead.bit,
                remember,
              ),
              child: const Text('仅浏览和下载'),
            ),
          if (write)
            NdButton(
              onPressed: () => decide('view', bits, remember),
              child: Text(read ? '允许读写' : '允许写入'),
            ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: NdSpace.sm,
          children: [
            Text('${request.peer} 请求访问本机文件。'),
            if (share == null || !read && !write)
              const Text('无法确认访问范围或操作权限，请检查文件管理设置及两端版本后重试。')
            else ...[
              Text(
                share.isEmpty ? '范围为本机当前账号和邻窗可访问的全部目录。' : '范围仅限「$share」及其子目录。',
                style: NdTextStyle.heading,
              ),
              if (read) const Text('只读可查看目录和下载文件。'),
              if (write)
                Text(
                  !widget.allowFileChanges
                      ? (read
                            ? '允许创建文件夹和上传新文件，不能覆盖、重命名或删除已有文件。'
                            : '只能浏览和上传新文件、新建文件夹，不能下载、覆盖、重命名或删除。')
                      : read
                      ? '读写还可新建、上传、覆盖、重命名和永久删除文件。'
                      : '写入可查看目录、新建、上传、覆盖、重命名和永久删除文件，不能下载。',
                  style: TextStyle(color: context.nd.dangerText),
                ),
              if (!remember) const Text('本次批准仅在当前文件会话中有效。'),
              if (request.canRemember && identity != null)
                NdCheckbox(
                  label: '记住此设备的文件权限 30 天',
                  subtitle:
                      '${request.directory ? '设备 ID' : 'IP 直连'} · ${identity.length <= 12 ? identity : identity.substring(0, 12)}\n'
                      '同一设备按相同接入方式、访问范围和已批准的操作可免确认。可在「可信设备」中撤销。',
                  value: _remember,
                  onChanged: (value) => setState(() => _remember = value),
                ),
            ],
          ],
        ),
      );
    }
    final audio = request.approvedCapabilities('view');
    final permissions = SessionPermissions(
      control: request.canControl,
      capabilities: request.approvedCapabilities('control'),
    );
    final quick = _quick ?? request.quickLimit;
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
              ? () {
                  widget.onQuickFiles?.call(quick);
                  decide(
                    'control',
                    permissions.effectiveCapabilities,
                    request.canRemember && _remember,
                  );
                }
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
          if (widget.simple && request.canControl)
            Text(
              quick == QuickFiles.off
                  ? '允许后可操作本机键鼠。'
                  : quick == QuickFiles.both
                  ? '允许后可控制本机、发送文件并取回本次复制的文件。'
                  : '允许后可控制本机并向本机发送文件。',
            )
          else if (request.canControl)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: NdSpace.xs,
              children: [
                Text('允许控制将授予以下权限', style: NdTextStyle.heading),
                Text(permissions.summary),
              ],
            ),
          if (!widget.simple &&
              request.canControl &&
              request.quickLimit != QuickFiles.off &&
              widget.onQuickFiles != null) ...[
            NdSelect<QuickFiles>(
              label: '本次远控中传文件',
              value: quick,
              options: {
                for (final mode in QuickFiles.values)
                  if (mode.index <= request.quickLimit.index) mode: mode.label,
              },
              onChanged: (mode) {
                if (mode != null) setState(() => _quick = mode);
              },
            ),
            Text(switch (quick) {
              QuickFiles.both => '对方可发送文件，也能取回本次连接中复制的文件。不会开放目录浏览或删除权限。',
              QuickFiles.receive => '对方可直接发到本机接收文件夹。同名保留两份。',
              QuickFiles.off => '本次远控不允许直接拖放或粘贴文件。',
            }, style: Theme.of(context).textTheme.bodySmall),
          ],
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
