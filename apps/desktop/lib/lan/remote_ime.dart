import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Each window runs its own isolate. All remote surfaces in it share one IME.
final class RemoteImeController {
  RemoteImeController._();

  static final instance = RemoteImeController._();
  static const _window = MethodChannel('dev.nexdesk/window');

  final Set<Object> _owners = {};
  FocusNode? _pendingPreview;
  bool _suppressed = false;
  Future<void> Function(bool) _handler = _setNative;

  void setSuppressed(Object owner, bool active) {
    if (active) {
      if (_owners.add(owner)) _sync();
    } else if ((_owners.remove(owner) || _pendingPreview != null) &&
        _owners.isEmpty) {
      // FocusManager can notify the old surface before the new one. Let both
      // notifications finish before restoring the local IME.
      scheduleMicrotask(_sync);
    }
  }

  // A wall tap moves focus before the next build updates the selected tile's
  // input permission. Only bridge an existing suppression to that exact tile.
  void preparePreviewFocus(FocusNode focus) {
    final binding = WidgetsBinding.instance;
    if (!_suppressed || !binding.hasScheduledFrame) return;
    _pendingPreview = focus;
    binding.addPostFrameCallback((_) {
      if (_pendingPreview != focus) return;
      _pendingPreview = null;
      _sync();
    });
  }

  void releaseAll() {
    _pendingPreview = null;
    _owners.clear();
    _sync();
  }

  void _sync() {
    final active = _owners.isNotEmpty;
    if (active == _suppressed) return;
    if (!active && _pendingPreview?.hasFocus == true) return;
    _suppressed = active;
    unawaited(_handler(active));
  }

  static Future<void> _setNative(bool suppressed) async {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      await _window.invokeMethod<bool>('setRemoteImeSuppressed', suppressed);
    } on MissingPluginException {
      // Older Windows runners do not expose the IME method.
    } on PlatformException {
      // Keep remote keyboard input usable if the window is shutting down.
    }
  }

  @visibleForTesting
  bool get suppressed => _suppressed;

  @visibleForTesting
  void resetForTesting({Future<void> Function(bool)? handler}) {
    releaseAll();
    _handler = handler ?? _setNative;
  }
}
