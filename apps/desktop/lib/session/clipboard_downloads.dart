import 'package:flutter/widgets.dart';

import '../lan/clipboard_transfer.dart';
import '../lan/native_collaboration.dart';
import '../transfer/local_directories.dart';
import '../transfer/transfer_center.dart';
import 'session_file_overlay.dart';

/// A download belongs to the desktop connection that authorized the shared
/// root. Never hand the reported relative names to a different file session.
final class ClipboardDownloads extends ValueNotifier<TransferCenter?> {
  ClipboardDownloads() : super(null);
  int? _viewer;
  bool _disposed = false;

  void attach(TransferCenter center, TransferTarget target) {
    if (_disposed || !center.available) {
      throw const CollaborationIssue('unavailable');
    }
    if (value != null && (value != center || _viewer != target.viewer)) {
      dismiss();
    }
    center.setSessions(this, [target]);
    _viewer = target.viewer;
    value = center;
  }

  void upload(
    BuildContext context,
    int viewer,
    String label,
    List<String> paths, {
    required bool Function() authorized,
  }) {
    final center = TransferScope.of(context);
    if (center == null || !center.available) {
      throw const CollaborationIssue('unavailable');
    }
    final target = (viewer: viewer, label: label);
    attach(center, target);
    center.uploadPaths(paths, [target], authorized: authorized);
  }

  void dismiss() {
    value?.setSessions(this, []);
    _viewer = null;
    value = null;
  }

  @override
  void dispose() {
    _disposed = true;
    value?.setSessions(this, []);
    super.dispose();
  }

  Future<void> download(
    BuildContext context,
    ClipboardTransfer pipe,
    String label, {
    bool Function()? authorized,
  }) async {
    final center = TransferScope.of(context);
    if (center == null || !center.available) {
      throw const CollaborationIssue('unavailable');
    }
    final target = (viewer: pipe.viewer, label: label);
    final revision = await pipe.probe();
    final selection = await pipe.files(revision);
    await center.refreshDownloadRoot();
    final configured = center.downloadRoot.value;
    final defaultInbox = configured == null || configured.isEmpty;
    final root = defaultInbox ? await defaultDownloadDirectory() : configured;
    pipe.check();
    if (root == null || root.isEmpty) {
      throw const CollaborationIssue('unavailable');
    }
    if (!context.mounted) return;
    final accepted =
        authorized != null ||
        await confirmClipboardFiles(
              context,
              selection.items,
              '从「$label」的共享目录 /${selection.source.join('/')} 下载到本机 $root。',
              upload: false,
            ) ==
            true;
    if (!accepted) return;
    pipe.check();
    if ((await pipe.probe()).version != revision.version ||
        configured != center.downloadRoot.value) {
      throw const CollaborationIssue('changed');
    }
    // Pin the controller's own configured directory. The sender has no
    // influence over this path, conflict mode, or destination components.
    final pinned = await pipe.backend.request(pipe.viewer, {
      'operation': 'local_root',
      'path': root,
      if (defaultInbox) 'default_inbox': true,
    });
    pipe.check();
    if (!pinned.containsKey('ok') || configured != center.downloadRoot.value) {
      throw const CollaborationIssue('changed');
    }
    attach(center, target);
    try {
      await center.downloadSelection(
        target,
        source: selection.source,
        destination: const [],
        items: selection.items,
        conflict: 'keep_both',
        authorized: authorized,
      );
    } on CollaborationIssue {
      if (!_disposed &&
          _viewer == pipe.viewer &&
          center.tasksFor(pipe.viewer).isEmpty) {
        dismiss();
      }
      rethrow;
    }
  }
}
