import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../lan/clipboard_transfer.dart';
import '../lan/local_clipboard_media.dart';
import '../transfer/transfer_center.dart';
import 'clipboard_downloads.dart';

/// A shell clipboard promise. Publishing names must never open the selected
/// files. Only the owning window may fulfill the current, short-lived promise.
final class NativeFileOffer {
  static const channel = MethodChannel('dev.nexdesk/paste');
  static NativeFileOffer? _owner;
  static int _epoch = 0;
  _Offer? _offer;
  int _lifetime = 0;

  bool owns(Object stamp) => identical(_owner, this) && _offer?.stamp == stamp;

  // The watch stops on focus loss, but an Explorer/Finder offer can outlive
  // it. Re-check the original viewer and connection generation independently.
  void revokeIfInactive() {
    final current = _offer;
    if (current != null && !current.pipe.active()) revoke();
  }

  /// Invalidate the old selection immediately, but let the replacement use
  /// the same sequence number. Clearing the OLE clipboard first would count
  /// as a local edit and discard the next copy. The native side checks the
  /// original token before clearing anything.
  VoidCallback? retireForReplacement(Object stamp) {
    if (!owns(stamp)) return null;
    final old = _offer!;
    _forget();
    return () => unawaited(_revoke(old.id));
  }

  Future<bool> install({
    required ClipboardTransfer pipe,
    required ClipboardRevision revision,
    required int stamp,
    required String label,
    required ClipboardDownloads transfers,
    required TransferCenter center,
    bool explicitCopy = false,
  }) async {
    if (!pipe.media ||
        !center.available ||
        revision.format != ClipboardFormat.files) {
      return false;
    }
    final epoch = ++_epoch, lifetime = _lifetime;
    final names = await pipe.files(revision);
    pipe.check();
    if (_epoch != epoch ||
        lifetime != _lifetime ||
        LocalClipboardMedia.port?.sequence() != stamp ||
        names.source.length != 1 ||
        names.source.single != 'copy-${revision.version}' ||
        names.items.length > TransferCenter.maxFiles) {
      return false;
    }
    final id = List.generate(
      16,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final offer = _Offer(id, pipe, revision, label, names, transfers, center);
    channel.setMethodCallHandler((call) async {
      final active = _owner?._offer;
      if (call.method == 'saveOffer') {
        if (defaultTargetPlatform != TargetPlatform.macOS ||
            active == null ||
            !active.valid) {
          return false;
        }
        if (call.arguments
            case {'id': final String key, 'directory': final String dir}
            when active.id == key &&
                dir.startsWith('/') &&
                !dir.contains('\u0000')) {
          try {
            if ((active.directory ??= dir) != dir) return false;
            return await (active.saved ??= active.save(dir));
          } on Exception {
            return false;
          }
        }
        return false;
      }
      if (call.method != 'materialize') throw MissingPluginException();
      if (defaultTargetPlatform != TargetPlatform.windows ||
          active == null ||
          active.id != call.arguments ||
          !active.valid) {
        return <String>[];
      }
      try {
        return await (active.pending ??= active.fetch());
      } on Exception {
        return <String>[];
      }
    });
    try {
      final installed = await channel.invokeMethod<int>('installFileOffer', {
        'id': id,
        'items': names.items,
        'stamp': stamp,
        if (explicitCopy) 'explicitCopy': true,
      });
      if (installed == null || installed < 0) return false;
      if (epoch != _epoch ||
          lifetime != _lifetime ||
          !pipe.active() ||
          LocalClipboardMedia.port?.sequence() != installed) {
        await _revoke(id);
        return false;
      }
      _owner?._forget();
      _owner = this;
      _offer = offer..stamp = installed;
      offer.expiry = Timer(const Duration(minutes: 10), revoke);
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  void _forget() {
    _offer?.expiry?.cancel();
    _offer = null;
    if (identical(_owner, this)) _owner = null;
  }

  void revoke() {
    _lifetime++;
    final offer = _offer;
    _forget();
    if (offer != null) unawaited(_revoke(offer.id));
  }

  static Future<void> _revoke(String id) async {
    try {
      await channel.invokeMethod<bool>('revokeFileOffer', id);
    } on MissingPluginException {
      // Window already closed.
    } on PlatformException {
      // Clipboard ownership changed.
    }
  }
}

final class _Offer {
  _Offer(
    this.id,
    this.pipe,
    this.revision,
    this.label,
    this.names,
    this.transfers,
    this.center,
  );
  final String id, label;
  final ClipboardTransfer pipe;
  final ClipboardRevision revision;
  final ({List<String> source, List<String> items}) names;
  final ClipboardDownloads transfers;
  final TransferCenter center;
  late final int stamp;
  Timer? expiry;
  Future<List<String>>? pending;
  String? directory;
  Future<bool>? saved;
  Future<bool> save(String dir) async {
    if ((await pipe.probe()).version != revision.version || !valid) {
      return false;
    }
    final target = (viewer: pipe.viewer, label: label);
    transfers.attach(center, target);
    final task = await center.stageSelection(
      target,
      source: names.source,
      items: names.items,
      stage: dir,
      authorized: pipe.active,
    );
    return task != null;
  }

  bool get valid =>
      identical(NativeFileOffer._owner?._offer, this) &&
      pipe.active() &&
      LocalClipboardMedia.port?.sequence() == stamp;

  Future<List<String>> fetch() async {
    if ((await pipe.probe()).version != revision.version || !valid) return [];
    final stage = await Directory.systemTemp.createTemp('twinsill-paste-');
    var delivered = false;
    try {
      if (!valid) return [];
      final target = (viewer: pipe.viewer, label: label);
      transfers.attach(center, target);
      final job = await center.stageSelection(
        target,
        source: names.source,
        items: names.items,
        stage: stage.path,
        authorized: pipe.active,
        temporary: true,
      );
      if (job == null) return [];
      final done = Completer<void>();
      void check() {
        if (!done.isCompleted &&
            (job.terminal || !center.tracks(pipe.viewer))) {
          done.complete();
        }
      }

      center.addListener(check);
      try {
        check();
        await done.future.timeout(
          const Duration(minutes: 30),
          onTimeout: () => center.cancelTask(job),
        );
      } finally {
        center.removeListener(check);
      }
      if (job.phase != 'complete' ||
          job.skipped != 0 ||
          job.omitted != 0 ||
          !pipe.active()) {
        return [];
      }
      final paths = <String>[];
      for (final name in names.items) {
        final path = [stage.path, name].join(Platform.pathSeparator);
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type != FileSystemEntityType.directory &&
            type != FileSystemEntityType.file) {
          return [];
        }
        paths.add(path);
      }
      // File metadata checks yield to lifecycle and permission events. A
      // different copy can coexist with an existing paste, a revoked viewer
      // must never receive the final staged paths.
      if (!pipe.active()) return [];
      // Give Explorer time to finish copying, even if clipboard ownership
      // changes mid-copy. Never remove a user-selected destination.
      delivered = true;
      Timer(const Duration(hours: 1), () => unawaited(_clean(stage)));
      return paths;
    } finally {
      if (!delivered) await _clean(stage);
    }
  }

  static Future<void> _clean(Directory stage) async {
    try {
      if (await FileSystemEntity.type(stage.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await stage.delete(recursive: true);
      }
    } on FileSystemException {
      // Shell or virus scanner still holds a handle.
    }
  }
}
