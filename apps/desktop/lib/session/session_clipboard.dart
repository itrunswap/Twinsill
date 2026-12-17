import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../lan/clipboard_transfer.dart';
import '../lan/local_clipboard_media.dart';
import '../lan/native_collaboration.dart';
import '../ui/components/nd_components.dart';
import '../transfer/transfer_center.dart';
import 'clipboard_downloads.dart';
import 'native_file_offer.dart';
import 'clipboard_image_transfer.dart';
import 'quick_transfer_pill.dart';
import 'session_display_controller.dart';
import 'session_file_overlay.dart';
import 'transfer_mini_pill.dart';

const _window = MethodChannel('dev.nexdesk/window');

Future<String> _read() async => normalizeClipboard(
  (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '',
);

Future<ClipboardFormat> _format(Object stamp) async {
  final board = LocalClipboardMedia.port;
  if (stamp is int && board != null) {
    return board.format(stamp);
  }
  return ClipboardFormat.text;
}

/// Only read the clipboard on change on Windows/macOS. The native check also
/// distinguishes key windows in separate Flutter engines of the same process.
Future<Object> _stamp() async {
  if (defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS) {
    try {
      final value = await _window.invokeMethod<Object>('clipboardStamp');
      if (value is int && value < 0) throw const CollaborationIssue('canceled');
      if (value is int && value > 0) return value;
    } on MissingPluginException {
      // The main macOS engine has no custom window channel.
    }
    if (LocalClipboardMedia.port?.sequence() case final int value) return value;
  }
  final text = await _read();
  return (text.length, text.hashCode);
}

Future<void> _write(String text) => Clipboard.setData(
  ClipboardData(
    text: defaultTargetPlatform == TargetPlatform.windows
        ? text.replaceAll('\n', '\r\n')
        : text,
  ),
);

/// Session-owned preference. The short-lived focused binding below owns all
/// timers and revisions, so changing viewers never transfers a baseline.
final class SessionClipboard extends ChangeNotifier {
  SessionClipboard([this._enabled = true]);
  bool _enabled;
  bool get enabled => _enabled;
  bool _disposed = false;
  Object? _manual;
  _ClipboardWatch? _watch;
  final _images = ClipboardImageTransfer();
  final _downloads = ClipboardDownloads();
  final _fileOffer = NativeFileOffer();
  ClipboardDownloads get transfers => _downloads;

  // Keep queued copies bound to the grant that started this batch. Foreground
  // input focus is transient and must not stop a transfer to the same viewer.
  bool Function() quickAuthorization(
    SessionDisplayController session, {
    bool download = false,
  }) {
    final viewer = session.viewer;
    final generation = session.info.generation;
    final owner = WeakReference(session);
    final source = WeakReference(this);
    return () {
      final current = owner.target;
      final clipboard = source.target;
      if (clipboard == null ||
          clipboard._disposed ||
          current == null ||
          current.viewer != viewer ||
          current.info.generation != generation ||
          current.clipboard != clipboard) {
        return false;
      }
      return download
          ? current.info.quickFiles == 3 &&
                current.allows(CollaborationCapability.clipboard)
          : current.info.quickFiles & 1 != 0;
    };
  }

  void setEnabled(bool value) {
    if (_disposed || _enabled == value) return;
    _enabled = value;
    if (!value) _fileOffer.revoke();
    notifyListeners();
  }

  Future<bool> beforePaste() async {
    if (_disposed || _manual != null) return false;
    final watch = _watch;
    if (!_enabled || watch == null) return true;
    return watch.paste();
  }

  void afterCopy() => _watch?.copied();

  void cancelManual() {
    if (_manual == null || _disposed) return;
    _images.retire();
    _manual = null;
    notifyListeners();
  }

  Future<void> download(
    BuildContext context,
    SessionDisplayController session,
    bool Function() allowed,
  ) => _withManual(
    session,
    () =>
        context.mounted &&
        allowed() &&
        session.info.clipboardMediaSupported &&
        session.canControl &&
        (session.canReceiveCopiedFiles ||
            session.allows(CollaborationCapability.fileRead)),
    (transfer) => _downloads.download(
      context,
      transfer,
      session.launch.label,
      authorized: session.canReceiveCopiedFiles
          ? quickAuthorization(session, download: true)
          : null,
    ),
  );

  /// Pause polling while the explicit menu action is in progress. The old
  /// read/write protocol is used only for peers without versioned clipboard.
  Future<void> manual(
    SessionDisplayController session,
    bool send,
    bool Function() mounted, {
    bool image = false,
  }) => _withManual(
    session,
    () =>
        mounted() &&
        (!image || session.info.clipboardMediaSupported && session.canControl),
    (transfer) => _exchangeManual(
      transfer,
      session.info.clipboardSyncSupported,
      session.info.clipboardTextVariantSupported,
      send,
      image,
    ),
  );

  Future<void> _withManual(
    SessionDisplayController session,
    bool Function() mounted,
    Future<void> Function(ClipboardTransfer) work,
  ) async {
    if (_manual != null) throw const CollaborationIssue('busy');
    final backend = session.collaboration;
    if (_disposed || backend == null) {
      throw const CollaborationIssue('disconnected');
    }
    final viewer = session.viewer;
    final generation = session.info.generation;
    final operation = Object();
    final transfer = ClipboardTransfer(
      backend,
      viewer,
      () =>
          !_disposed &&
          _manual == operation &&
          mounted() &&
          session.viewer == viewer &&
          session.info.generation == generation &&
          session.displayAvailable &&
          session.allows(CollaborationCapability.clipboard),
      media: session.info.clipboardMediaSupported,
    );
    _manual = operation;
    notifyListeners();
    try {
      transfer.check();
      await work(transfer);
      transfer.check();
    } finally {
      if (_manual == operation) cancelManual();
    }
  }

  Future<void> _exchangeManual(
    ClipboardTransfer transfer,
    bool supported,
    bool textVariant,
    bool send,
    bool image,
  ) async {
    final local = await _stamp();
    final revision = supported ? await transfer.probe() : null;
    if (image) {
      if (revision == null) {
        throw const CollaborationIssue('image_unsupported');
      }
      if (send && await _format(local) != ClipboardFormat.png) {
        throw const CollaborationIssue('no_image');
      }
      await _images.exchange(transfer, revision, local, _stamp, send: send);
    } else if (send) {
      // Explicit text is allowed for a mixed image/text item. Keep files
      // private, even when the OS advertises their paths as plain text.
      final format = await _format(local);
      if (format != ClipboardFormat.text && format != ClipboardFormat.png) {
        throw const CollaborationIssue('empty_clipboard');
      }
      transfer.check();
      final text = await _read();
      if (local != await _stamp()) throw const CollaborationIssue('changed');
      if (revision == null) {
        await transfer.legacyWrite(text);
      } else {
        await transfer.push(revision, text);
      }
    } else {
      final String text;
      if (revision == null) {
        text = await transfer.legacyRead();
      } else if (revision.format == ClipboardFormat.png && textVariant) {
        text = await transfer.fetchImageText(revision);
      } else {
        text = await transfer.fetch(revision);
      }
      if (local != await _stamp()) throw const CollaborationIssue('changed');
      transfer.check();
      await _write(text);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _watch?.stop();
    _watch = null;
    _images.dispose();
    _fileOffer.revoke();
    _downloads.dispose();
    super.dispose();
  }
}

class SessionClipboardBinding extends StatefulWidget {
  const SessionClipboardBinding({
    super.key,
    required this.session,
    required this.focus,
    required this.active,
    required this.child,
  });
  final SessionDisplayController session;
  final FocusNode focus;
  final bool active;
  final Widget child;

  @override
  State<SessionClipboardBinding> createState() =>
      _SessionClipboardBindingState();
}

class _SessionClipboardBindingState extends State<SessionClipboardBinding>
    with WidgetsBindingObserver {
  bool _foreground = true;
  SessionDisplayController get session => widget.session;
  _ClipboardWatch? _owned;
  Timer? _outgoingCopy;
  int _focusEpoch = 0;

  void _cancelCopyProbe() {
    _outgoingCopy?.cancel();
    _outgoingCopy = null;
    _focusEpoch++;
  }

  // Ctrl+C followed immediately by Alt+Tab can beat the 70 ms foreground
  // poll. Finish only that explicit copy. No new local contents, file bytes
  // or image data are sent or fetched while another app has focus.
  void _finishFileCopy(_ClipboardWatch watch) {
    final stamp = watch._local;
    final before = watch._remote;
    if (watch._copyIntent == null ||
        before == null ||
        stamp is! int ||
        !watch.transfer.media ||
        !_allowOffer) {
      return;
    }
    _cancelCopyProbe();
    final epoch = _focusEpoch;
    bool eligible() =>
        mounted &&
        epoch == _focusEpoch &&
        _owned == null &&
        _allowOffer &&
        session.clipboard._manual == null &&
        session.viewer == watch.viewer &&
        session.info.generation == watch.generation &&
        LocalClipboardMedia.port?.sequence() == stamp;
    final probe = ClipboardTransfer(
      watch.transfer.backend,
      watch.viewer,
      eligible,
      media: true,
    );
    Future<void> check(int remaining) async {
      try {
        if (!eligible()) return;
        final next = await probe.probe();
        if (!eligible()) return;
        if (next.version == before.version) {
          if (remaining > 0) {
            _outgoingCopy = Timer(
              const Duration(milliseconds: 180),
              () => unawaited(check(remaining - 1)),
            );
          }
        } else if (next.format == ClipboardFormat.files) {
          final release = watch.offer.retireForReplacement(stamp);
          try {
            await watch.publish(next, stamp, true);
          } finally {
            release?.call();
          }
        }
      } on CollaborationIssue {
        // No implicit retry or content transfer after a failed handshake.
      } on PlatformException {
        // Clipboard ownership is best effort while the shell takes focus.
      } on MissingPluginException {
        // The window was closed.
      }
    }

    _outgoingCopy = Timer(
      const Duration(milliseconds: 90),
      () => unawaited(check(2)),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    _listen();
  }

  void _listen() {
    widget.focus.addListener(_sync);
    session.clipboard.addListener(_sync);
    _sync();
  }

  void _detach(SessionClipboardBinding old) {
    old.focus.removeListener(_sync);
    old.session.clipboard.removeListener(_sync);
    _cancelCopyProbe();
    _stop(old.session.clipboard);
    old.session.clipboard._fileOffer.revoke();
  }

  @override
  void didUpdateWidget(SessionClipboardBinding oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        oldWidget.focus != widget.focus) {
      _detach(oldWidget);
      _listen();
    } else {
      _sync();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) session.clipboard.cancelManual();
    _sync();
  }

  void _stop(SessionClipboard controller) {
    _owned?.stop();
    if (controller._watch == _owned) controller._watch = null;
    _owned = null;
  }

  bool get _allowed =>
      mounted &&
      _foreground &&
      widget.active &&
      widget.focus.hasPrimaryFocus &&
      !session.clipboard._disposed &&
      session.clipboard.enabled &&
      session.preferences.syncClipboard &&
      session.clipboard._manual == null &&
      session.displayAvailable &&
      session.canControl &&
      session.info.clipboardSyncSupported &&
      session.allows(CollaborationCapability.clipboard);

  bool get _allowOffer =>
      mounted &&
      widget.active &&
      session.canReceiveCopiedFiles &&
      session.clipboard.enabled &&
      session.preferences.syncClipboard;

  void _sync() {
    final controller = session.clipboard;
    final backend = session.collaboration;
    controller._fileOffer.revokeIfInactive();
    if (!_allowOffer ||
        _owned != null &&
            (_owned!.viewer != session.viewer ||
                _owned!.generation != session.info.generation)) {
      controller._fileOffer.revoke();
    }
    if (!_allowed || backend == null) {
      final watch = _owned;
      if (backend == null || !_allowOffer || controller._manual != null) {
        _cancelCopyProbe();
      } else if (watch != null &&
          (!_foreground || !widget.focus.hasPrimaryFocus)) {
        _finishFileCopy(watch);
      }
      _stop(controller);
      return;
    }
    _cancelCopyProbe();
    final viewer = session.viewer, generation = session.info.generation;
    if (_owned?.viewer == viewer &&
        _owned?.generation == generation &&
        _owned?.transfer.media == session.info.clipboardMediaSupported &&
        controller._watch == _owned) {
      return;
    }
    _stop(controller);
    controller._watch?.stop();
    late final _ClipboardWatch watch;
    watch = _ClipboardWatch(
      ClipboardTransfer(
        backend,
        viewer,
        () =>
            controller._watch == watch &&
            _allowed &&
            session.viewer == viewer &&
            session.info.generation == generation,
        media: session.info.clipboardMediaSupported,
      ),
      generation,
      (message) {
        if (_allowed) NdToastOverlay.show(context, message);
      },
      controller._images,
      (stamp) =>
          pasteSessionFiles(context, session, stamp, watch.transfer.active),
      controller._fileOffer,
      (revision, stamp, explicitCopy) async {
        if (!_allowOffer ||
            session.viewer != viewer ||
            session.info.generation != generation ||
            session.clipboard != controller) {
          return false;
        }
        final center = TransferScope.of(context);
        if (center == null) return false;
        // After copying in the remote window, the user necessarily switches
        // focus to the local shell. Keep only this specific offer alive.
        final pipe = ClipboardTransfer(
          backend,
          viewer,
          () =>
              _allowOffer &&
              session.viewer == viewer &&
              session.info.generation == generation &&
              session.clipboard == controller,
          media: true,
        );
        return controller._fileOffer.install(
          pipe: pipe,
          revision: revision,
          stamp: stamp,
          explicitCopy: explicitCopy,
          label: session.launch.label,
          transfers: controller._downloads,
          center: center,
        );
      },
    );
    controller._watch = _owned = watch;
    watch.start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detach(widget);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final images = session.clipboard._images;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        Positioned(
          top: 0,
          left: 8,
          right: 8,
          bottom: 10,
          child: ValueListenableBuilder(
            valueListenable: session.clipboard._downloads,
            builder: (context, center, _) =>
                center == null || !center.tracks(session.viewer)
                ? const SizedBox.shrink()
                : session.info.quickFiles != 0 ||
                      center
                          .tasksFor(session.viewer)
                          .any((t) => t.quickBatch != null)
                ? QuickTransferPill(transfers: center, viewer: session.viewer)
                : TransferMiniPill(
                    transfers: center,
                    viewer: session.viewer,
                    allowCancel: true,
                    onDismiss: session.clipboard._downloads.dismiss,
                    onExpand: () => requestSessionFiles(context, session),
                  ),
          ),
        ),
        Positioned(
          left: 6,
          right: 6,
          bottom: 10,
          child: ValueListenableBuilder<String?>(
            valueListenable: images.progress,
            builder: (_, label, _) => label == null
                ? const SizedBox.shrink()
                : Center(
                    child: NdGlassChip(
                      label: images.canCancel ? '$label · 取消' : label,
                      glyph: images.canCancel ? NdGlyph.close : null,
                      onPressed: images.canCancel ? images.cancel : null,
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}

class _ClipboardWatch {
  _ClipboardWatch(
    this.transfer,
    this.generation,
    this.notice,
    this.images,
    this.pasteFiles,
    this.offer,
    this.publish,
  );
  final NativeFileOffer offer;
  final Future<bool> Function(ClipboardRevision, int, bool) publish;
  final ClipboardImageTransfer images;
  final Future<void> Function(int stamp) pasteFiles;
  final ClipboardTransfer transfer;
  int get viewer => transfer.viewer;
  final int generation;
  final ValueChanged<String> notice;
  Timer? _timer;
  Timer? _copyIntent;
  Future<bool>? _flight;
  bool _stopped = false, _shared = false, _remoteCopy = false;
  Object? _local;
  ClipboardRevision? _remote;
  static const _interval = Duration(milliseconds: 450);

  void start() => unawaited(_poll());

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _copyIntent?.cancel();
    images.retire();
  }

  void copied() {
    // A Ctrl+C followed immediately by Ctrl+V must keep the remote copy
    // authoritative even before the remote application has updated its text.
    _remoteCopy = true;
    _copyIntent?.cancel();
    _copyIntent = Timer(const Duration(seconds: 3), () => _copyIntent = null);
    _schedule(const Duration(milliseconds: 70));
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    if (!_stopped) _timer = Timer(delay, () => unawaited(_poll()));
  }

  Future<bool> paste() async {
    if (_flight case final running?) await running;
    if (_stopped || !transfer.active()) return false;
    return _poll(paste: true);
  }

  Future<bool> _poll({bool paste = false}) {
    if (_flight case final running?) return running;
    _timer?.cancel();
    return _flight = _exchange(paste).whenComplete(() {
      _flight = null;
      if (_timer?.isActive != true) _schedule(_interval);
    });
  }

  Future<bool> _exchange(bool paste) async {
    final previousLocal = _local;
    final previousRemote = _remote;
    VoidCallback? release;
    try {
      transfer.check();
      final local = await _stamp();
      final remote = await transfer.probe();
      if (_stopped) return false;
      final localChanged = _local != null && local != _local;
      final remoteChanged =
          _remote != null && remote.version != _remote?.version;
      final copyRequested = _copyIntent != null && !localChanged;
      if (localChanged || remoteChanged) {
        _copyIntent?.cancel();
        _copyIntent = null;
      }
      _local = local;
      _remote = remote;
      if (localChanged || remoteChanged) {
        if (remoteChanged && !localChanged && offer.owns(local)) {
          release = offer.retireForReplacement(local);
        } else if (!offer.owns(local) || remoteChanged) {
          offer.revoke();
        }
        _remoteCopy = offer.owns(local);
      } else if (offer.owns(local)) {
        // A paste back into the source application stays remote.
        return transfer.active();
      }
      if (localChanged || remoteChanged) _shared = false;
      // Baseline on entry. Never copy pre-existing text to a newly focused
      // machine unless the user explicitly asks to paste there.
      if (remoteChanged && !localChanged) {
        if (remote.format != ClipboardFormat.text) {
          _remoteCopy = true;
          if (copyRequested &&
              remote.format == ClipboardFormat.png &&
              transfer.media &&
              LocalClipboardMedia.port != null) {
            await images.exchange(
              transfer,
              remote,
              local,
              _stamp,
              send: false,
              silent: true,
            );
            _local = await _stamp();
            transfer.check();
            _shared = true;
          } else if (remote.format == ClipboardFormat.files && local is int) {
            if (await publish(remote, local, copyRequested)) {
              _local = await _stamp();
              transfer.check();
              _shared = true;
            } else if (copyRequested) {
              notice('可在「同步剪贴板」中取回已授权的文件。');
            }
          }
          return transfer.active();
        }
        if (remote.size <= 0) {
          _remoteCopy = true;
          return true;
        }
        final text = await transfer.fetch(remote);
        final current = await _read();
        if (await _stamp() != local) throw const CollaborationIssue('changed');
        transfer.check();
        if (current != text) {
          await _write(text);
          transfer.check();
          _local = await _stamp();
        }
        _shared = true;
        _remoteCopy = false;
      } else if (localChanged || paste && !_shared && !_remoteCopy) {
        if (remoteChanged && !paste) return true;
        final format = await _format(local);
        transfer.check();
        if (format != ClipboardFormat.text) {
          // Polls never upload media. A real paste is required, even if the
          // file manager also advertised a plain-text list of private paths.
          if (!paste) return true;
          if (format == ClipboardFormat.files && local is int) {
            await pasteFiles(local);
            return false;
          }
          if (format != ClipboardFormat.png) {
            throw const CollaborationIssue('clipboard_invalid');
          }
          _remote = await images.exchange(
            transfer,
            remote,
            local,
            _stamp,
            send: true,
            silent: true,
          );
          _shared = true;
          return transfer.active();
        }
        final text = await _read();
        if (text.isEmpty) return true;
        if (await _stamp() != local) throw const CollaborationIssue('changed');
        _remote = await transfer.push(remote, text);
        if (paste && await _stamp() != local) {
          throw const CollaborationIssue('changed');
        }
        _shared = true;
      }
      return !_stopped && transfer.active();
    } on CollaborationIssue catch (error) {
      if (error.code == 'canceled' ||
          error.code == 'changed' ||
          error.code == 'image_unconfirmed') {
        // If either side changed during transfer, establish two fresh
        // baselines instead of overwriting the other edit on the next tick.
        _local = _remote = null;
        _shared = false;
        _remoteCopy = false;
      } else if (error.transient || error.code == 'expired') {
        // Busy readers and failed chunks must not acknowledge a revision.
        // Repeat a probe first, so a concurrent edit wins over a retry.
        _local = previousLocal;
        _remote = previousRemote;
      }
      if ((paste || _remote?.format == ClipboardFormat.png && _remoteCopy) &&
          !_stopped &&
          error.code != 'canceled') {
        notice(error.message);
      }
    } on PlatformException {
      _local = previousLocal;
      _remote = previousRemote;
      if (paste && !_stopped) notice('无法访问本机剪贴板。');
    } on MissingPluginException {
      if (paste && !_stopped) notice('当前窗口无法访问剪贴板。');
    } finally {
      release?.call();
    }
    return false;
  }
}
