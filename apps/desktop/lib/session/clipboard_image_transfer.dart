import 'dart:async';

import 'package:flutter/foundation.dart';

import '../lan/clipboard_transfer.dart';
import '../lan/local_clipboard_media.dart';
import '../lan/native_collaboration.dart';

/// A single operation per viewer. Staged data can be canceled. Once a remote
/// commit is sent, only the pending paste key can be retired.
final class ClipboardImageTransfer {
  final progress = ValueNotifier<String?>(null);
  Completer<void>? _current;
  VoidCallback? _cancelWrite;
  bool _disposed = false;
  bool _committing = false;
  bool get canCancel => _current != null && !_committing;

  void cancel() {
    if (canCancel) retire();
  }

  void retire() {
    final pending = _current;
    _current = null;
    _committing = false;
    _cancelWrite?.call();
    _cancelWrite = null;
    pending?.complete();
  }

  void dispose() {
    _disposed = true;
    retire();
    progress.dispose();
  }

  Future<ClipboardRevision> exchange(
    ClipboardTransfer transfer,
    ClipboardRevision remote,
    Object local,
    Future<Object> Function() stamp, {
    required bool send,
    bool silent = false,
  }) async {
    transfer.check();
    final board = LocalClipboardMedia.port;
    if (board == null || local is! int || !transfer.media) {
      throw const CollaborationIssue('image_unsupported');
    }
    if (_current != null) throw const CollaborationIssue('busy');
    final operation = _current = Completer<void>();
    final pipe = ClipboardTransfer(
      transfer.backend,
      transfer.viewer,
      () => !_disposed && _current == operation && transfer.active(),
      media: true,
    );
    final title = send ? '正在发送图片' : '正在取回图片';
    var commitSent = false;
    void update(int count, int total) {
      pipe.check();
      if (!silent) progress.value = '$title ${100 * count ~/ total}%';
    }

    Future<ClipboardRevision> run() async {
      if (!silent) progress.value = title;
      pipe.check();
      if (send) {
        final bytes = await board.readPng(local);
        pipe.check();
        final result = await pipe.pushPng(
          remote,
          bytes,
          unchanged: () async => await stamp() == local,
          progress: update,
          committing: () {
            pipe.check();
            commitSent = true;
            _committing = true;
            if (!silent) progress.value = '正在提交图片';
          },
        );
        if (await stamp() != local) throw const CollaborationIssue('changed');
        pipe.check();
        return result;
      }
      final bytes = await pipe.fetchPng(remote, progress: update);
      if (await stamp() != local) throw const CollaborationIssue('changed');
      pipe.check();
      await board.writePng(local, bytes, (cancel) {
        if (pipe.active()) {
          _cancelWrite = cancel;
        } else {
          cancel();
        }
      });
      pipe.check();
      return remote;
    }

    try {
      // A pending codec or RPC can outlive this paste. Free the key queue
      // immediately and let the operation guard discard any late result.
      return await Future.any<ClipboardRevision>([
        operation.future.then<ClipboardRevision>(
          (_) => throw const CollaborationIssue('canceled'),
        ),
        run(),
      ]);
    } on CollaborationIssue catch (e) {
      // Losing focus retires the paste without claiming that an in-flight
      // write was rolled back. A later exchange may already own the chip.
      if (commitSent &&
          const {
            'canceled',
            'timeout',
            'disconnected',
            'clipboard_invalid',
          }.contains(e.code)) {
        throw const CollaborationIssue('image_unconfirmed');
      }
      pipe.check();
      if (e.code == 'limit') throw const CollaborationIssue('image_limit');
      rethrow;
    } finally {
      if (!_disposed && (_current == operation || _current == null)) {
        _cancelWrite = null;
        _current = null;
        _committing = false;
        progress.value = null;
      }
    }
  }
}
