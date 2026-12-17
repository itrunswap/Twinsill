import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/local_clipboard_media.dart';
import '../lan/native_collaboration.dart';
import '../lan/session_status.dart';
import '../preview/native_preview.dart';
import '../transfer/file_transfer_window.dart';
import '../transfer/transfer_center.dart';
import '../transfer/window_file_drop.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'session_display_controller.dart';
import 'transfer_mini_pill.dart';

class RemoteFileTransferScope extends InheritedWidget {
  const RemoteFileTransferScope({
    super.key,
    required this.request,
    this.openSender,
    required super.child,
  });

  final RemoteFileTransfer request;
  final Future<bool> Function(int viewer)? openSender;

  @override
  bool updateShouldNotify(RemoteFileTransferScope oldWidget) =>
      oldWidget.request != request || oldWidget.openSender != openSender;
}

/// Keep a send on the same approved video session. An unapproved or legacy
/// connection can still explicitly start a separate delivery in File Center.
void sendSessionPaths(
  BuildContext context,
  SessionDisplayController session,
  List<String> paths,
) {
  if (!context.mounted || paths.isEmpty || !session.canSendQuickFiles) return;
  try {
    session.clipboard.transfers.upload(
      context,
      session.viewer,
      session.launch.label,
      paths,
      authorized: session.clipboard.quickAuthorization(session),
    );
  } on CollaborationIssue catch (error) {
    NdToastOverlay.show(
      context,
      error.code == 'limit' ? '一次最多发送 32 项，或等待当前队列完成后再试。' : error.message,
    );
  }
}

Future<void> openSessionSender(
  BuildContext context,
  SessionDisplayController session, {
  bool folder = false,
}) async {
  if (!context.mounted || !session.canOpenFileManager) return;
  session.release();
  if (session.canSendQuickFiles) {
    final viewer = session.viewer, generation = session.info.generation;
    try {
      final paths = folder
          ? <String>[?await NativePreview.selectDirectory()]
          : await NativePreview.selectFiles();
      if (!context.mounted || paths.isEmpty) return;
      if (session.viewer != viewer ||
          session.info.generation != generation ||
          !session.canSendQuickFiles) {
        NdToastOverlay.show(context, '会话已变化，未发送所选文件。');
        return;
      }
      sendSessionPaths(context, session, paths);
    } on PlatformException {
      if (context.mounted) NdToastOverlay.show(context, '无法打开文件选择器，请尝试拖入文件。');
    } on MissingPluginException {
      if (context.mounted) NdToastOverlay.show(context, '当前窗口不支持文件选择，请尝试拖入文件。');
    }
    return;
  }
  final local = context
      .getInheritedWidgetOfExactType<RemoteFileTransferScope>();
  final opened =
      await (local?.openSender?.call(session.viewer) ??
          FileTransferWindow.openSender(session.launch.viewer, session.viewer));
  if (!opened && context.mounted) {
    NdToastOverlay.show(context, '无法打开文件中心，请从主窗口选择接收设备。');
  }
}

const fileConnectionFailure = '未能建立独立文件连接，请检查被控权限或尝试从文件中心连接。';

/// Treat a file paste as a copy, never as text or a second V key.
Future<void> pasteSessionFiles(
  BuildContext context,
  SessionDisplayController session,
  int stamp,
  bool Function() focused,
) async {
  final viewer = session.viewer;
  final generation = session.info.generation;
  final board = LocalClipboardMedia.port;
  bool active() =>
      context.mounted &&
      session.viewer == viewer &&
      session.info.generation == generation &&
      session.displayAvailable &&
      session.canControl &&
      session.clipboard.enabled &&
      session.preferences.syncClipboard &&
      session.allows(CollaborationCapability.clipboard) &&
      (session.canSendQuickFiles ||
          session.allows(CollaborationCapability.fileWrite));
  if (!active() || board == null) {
    if (context.mounted) NdToastOverlay.show(context, '本次会话未授权上传，请使用文件中心。');
    return;
  }
  final paths = await board.files(stamp);
  if (!context.mounted ||
      !active() ||
      !focused() ||
      paths.isEmpty ||
      board.sequence() != stamp) {
    return;
  }
  if (paths.length > TransferCenter.maxFiles) {
    NdToastOverlay.show(context, '一次最多发送 32 项，请分批复制。');
    return;
  }
  session.release();
  if (session.canSendQuickFiles) {
    sendSessionPaths(context, session, paths);
    return;
  }
  final label = session.launch.label;
  final accepted = await confirmClipboardFiles(
    context,
    paths,
    '目标为「$label」的共享目录。',
    upload: true,
  );
  if (!context.mounted || !active() || accepted != true) return;
  if (board.sequence() != stamp) {
    NdToastOverlay.show(context, '剪贴板已变化，请重新粘贴。');
    return;
  }
  final area = context.findAncestorStateOfType<_SessionFileAreaState>();
  if (area != null && identical(area.widget.session, session)) {
    await area._upload(paths);
  } else {
    await requestSessionFiles(context, session, paths: paths);
  }
}

Future<bool?> confirmClipboardFiles(
  BuildContext context,
  List<String> paths,
  String location, {
  required bool upload,
}) {
  final action = upload ? '上传' : '下载';
  return NdModal.show<bool>(
    context,
    builder: (dialog) => NdModal(
      title: '$action剪贴板中的 ${paths.length} 项？',
      actions: [
        NdButton(
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.pop(dialog),
          child: const Text('取消'),
        ),
        NdButton(
          variant: NdButtonVariant.accent,
          onPressed: () => Navigator.pop(dialog, true),
          child: Text('开始$action'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$location与已有文件重名时保留两份。'),
          for (final path in paths)
            Text(path, maxLines: 2, overflow: TextOverflow.ellipsis),
        ],
      ),
    ),
  );
}

Future<int?> requestSessionFiles(
  BuildContext context,
  SessionDisplayController session, {
  List<String> paths = const [],
  RemoteFileTransfer? request,
}) async {
  if (paths.isEmpty) session.release();
  final local =
      request ??
      context.getInheritedWidgetOfExactType<RemoteFileTransferScope>()?.request;
  final source = session.viewer;
  // Existing file windows open immediately. Only surface a wait notice if
  // the independent request is still pending on the same desktop.
  final pending = paths.isEmpty && !session.hasFileGrant
      ? Timer(const Duration(milliseconds: 450), () {
          if (context.mounted &&
              session.displayAvailable &&
              session.viewer == source) {
            NdToastOverlay.show(context, '正在申请文件传输，请等待对方授权。');
          }
        })
      : null;
  try {
    final result = await (local != null
        ? local(source, paths)
        : FileTransferWindow.fromRemote(session.launch.viewer, source, paths));
    if (result == null && context.mounted) {
      NdToastOverlay.show(context, fileConnectionFailure);
    }
    return result;
  } on PlatformException catch (error) {
    if (context.mounted) {
      NdToastOverlay.show(context, error.message ?? '文件连接失败。');
    }
    return null;
  } finally {
    pending?.cancel();
  }
}

/// A remote viewport accepts drops, while the independent file viewer retains
/// the actual upload even when this route or its window is closed.
class SessionFileArea extends StatefulWidget {
  const SessionFileArea({
    super.key,
    required this.session,
    required this.preview,
    required this.child,
    this.active = true,
    this.acceptLegacyDrop = true,
  });

  final SessionDisplayController session;
  final NativePreview preview;
  final Widget child;
  final bool active;
  final bool acceptLegacyDrop;

  @override
  State<SessionFileArea> createState() => _SessionFileAreaState();
}

class _SessionFileAreaState extends State<SessionFileArea> {
  TransferCenter? _center;
  int? _fileViewer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final center = TransferScope.of(context);
    if (_center != center) {
      _releaseFileViewer();
      _center = center;
    }
  }

  @override
  void dispose() {
    _releaseFileViewer();
    super.dispose();
  }

  bool _isLive(int viewer) =>
      sessionError(
        widget.preview.inspect(viewer).status,
        byId: widget.session.launch.origin != null,
      ) ==
      null;

  void _releaseFileViewer() {
    if (_fileViewer == null) return;
    _fileViewer = null;
    _center
      ?..removeListener(_checkFileViewer)
      ..setSessions(this, []);
  }

  void _checkFileViewer() {
    final center = _center;
    final viewer = _fileViewer;
    if (center != null &&
        viewer != null &&
        (!center.tracks(viewer) || !_isLive(viewer))) {
      setState(_releaseFileViewer);
    }
  }

  Future<void> _upload(List<String> paths) async {
    final session = widget.session;
    final source = session.viewer;
    if (widget.active &&
        session.info.canRequestQuickFiles &&
        session.canControl) {
      NdToastOverlay.show(context, '对方尚未允许传文件。请在会话菜单中点「申请本次传文件」。');
      return;
    }
    if (!widget.active ||
        !session.displayAvailable ||
        (!session.canSendQuickFiles &&
            !session.allows(CollaborationCapability.fileWrite))) {
      return;
    }
    if (session.canSendQuickFiles) {
      sendSessionPaths(context, session, paths);
      return;
    }
    final viewer = await requestSessionFiles(context, session, paths: paths);
    if (!mounted || viewer == null || widget.session.viewer != source) return;
    final center = _center;
    if (center == null || !center.available || !_isLive(viewer)) return;
    if (_fileViewer == null) center.addListener(_checkFileViewer);
    setState(() => _fileViewer = viewer);
    center.setSessions(this, [(viewer: viewer, label: session.launch.label)]);
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    return Stack(
      fit: StackFit.expand,
      children: [
        WindowFileDrop(
          acceptLegacyDrop: widget.acceptLegacyDrop,
          requireHover: session.canSendQuickFiles,
          onRejectedDrop: () =>
              NdToastOverlay.show(context, '无法确认拖放目标，未发送。请重新拖入或从会话菜单发送。'),
          identity: (
            session.viewer,
            session.info.generation,
            session.info.quickFiles,
          ),
          enabled:
              widget.active &&
              session.displayAvailable &&
              (session.canSendQuickFiles ||
                  session.info.canRequestQuickFiles && session.canControl ||
                  session.allows(CollaborationCapability.fileWrite)),
          onDrop: _upload,
          builder: (context, hovering) => Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              if (hovering)
                NdDropZone.overlay(
                  label: session.canSendQuickFiles
                      ? '松开发送到「${session.launch.label}」的收件目录 · 同名保留两份'
                      : session.info.canRequestQuickFiles
                      ? '尚未授权，请在会话菜单中申请本次传文件'
                      : '松开上传到当前设备',
                ),
            ],
          ),
        ),
        if (_center case final center? when _fileViewer != null)
          Positioned(
            right: NdSpace.md,
            bottom: NdSpace.md,
            left: NdSpace.md,
            child: TransferMiniPill(
              transfers: center,
              viewer: _fileViewer!,
              onExpand: () => requestSessionFiles(context, session),
              onDismiss: () => setState(_releaseFileViewer),
            ),
          ),
      ],
    );
  }
}
