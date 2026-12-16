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

/// Only select a recipient. The user reviews the batch in the file center
/// before the receiver is asked to approve delivery.
Future<void> openSessionSender(
  BuildContext context,
  SessionDisplayController session,
) async {
  if (!context.mounted || !session.canOpenFileManager) return;
  session.release();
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

/// Explorer/Finder copies go through the exact same companion viewer as a
/// drop. Never send an OS path through the peer clipboard or replay a V key.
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
      session.allows(CollaborationCapability.fileWrite);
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
    throw const CollaborationIssue('limit');
  }
  session.release();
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
    if (!widget.active ||
        !session.displayAvailable ||
        !session.allows(CollaborationCapability.fileWrite)) {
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
          enabled:
              widget.active &&
              session.displayAvailable &&
              session.allows(CollaborationCapability.fileWrite),
          onDrop: _upload,
          builder: (context, hovering) => Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              if (hovering) const NdDropZone.overlay(label: '松开上传到当前设备'),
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
