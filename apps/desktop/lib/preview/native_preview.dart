import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

import '../connection/native_library.dart';

typedef _Connect = int Function(
  ffi.Pointer<ffi.Uint8>,
  int,
  int,
  ffi.Pointer<ffi.Uint8>,
  int,
  ffi.Pointer<ffi.Uint8>,
  int,
);

interface class NativePreview {
  NativePreview._(ffi.DynamicLibrary library, this._libraryPath)
    : _connect = library
          .lookupFunction<
            ffi.Uint64 Function(
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
              ffi.Uint16,
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
            ),
            _Connect
          >('nexdesk_m1_connect'),
      _disconnect = library
          .lookupFunction<ffi.Void Function(ffi.Uint64), void Function(int)>(
            'nexdesk_m1_disconnect',
          ),
      _status = library
          .lookupFunction<ffi.Uint32 Function(ffi.Uint64), int Function(int)>(
            'nexdesk_m1_status',
          ),
      _visibility = _videoVisibility(library),
      _retain = _viewerOperation(library, 'nexdesk_m2_retain_viewer'),
      _release = _viewerOperation(library, 'nexdesk_m2_release_viewer'),
      _subscriptions =
          library.providesSymbol('nexdesk_m1_subscribe_frames') &&
          library.providesSymbol('nexdesk_m1_unsubscribe_frames') &&
          library.providesSymbol('nexdesk_m2_subscription_visible'),
      _sharpness = library.providesSymbol('nexdesk_m1_set_sharpness')
          ? library.lookupFunction<
              ffi.Bool Function(ffi.Uint64, ffi.Uint16),
              bool Function(int, int)
            >('nexdesk_m1_set_sharpness')
          : null,
      _size = _counter(library, 'nexdesk_m1_frame_size'),
      _presented = _counter(library, 'nexdesk_m1_presented_frames'),
      _textureWait = _counter(library, 'nexdesk_m1_texture_wait_us');

  static const _textureChannel = MethodChannel('dev.nexdesk/m1_texture');
  static final _textureChanges = <int, void Function(int)>{};
  static void Function(List<String>, Offset?)? _dropListener;
  static void Function(Offset?)? _dragListener;

  final String _libraryPath;
  String get libraryPath => _libraryPath;
  final _Connect _connect;
  final void Function(int) _disconnect;
  final int Function(int) _status, _size, _presented, _textureWait;
  final bool Function(int, bool)? _visibility;
  final bool Function(int)? _retain, _release;
  final bool _subscriptions;
  final bool Function(int, int)? _sharpness;
  late final _votes = TextureVisibility(_textureChannel, fallback: _visibility);

  static bool Function(int)? _viewerOperation(
    ffi.DynamicLibrary library,
    String name,
  ) => library.providesSymbol(name)
      ? library
            .lookupFunction<ffi.Bool Function(ffi.Uint64), bool Function(int)>(
              name,
            )
      : null;

  // Old libraries have one callback slot. Never overwrite another engine's view.
  bool retain(int viewer) =>
      _subscriptions && _release != null && (_retain?.call(viewer) ?? false);

  bool release(int viewer) {
    if (_release case final release?) return release(viewer);
    _disconnect(viewer);
    return true;
  }

  void forceDisconnect(int viewer) => _disconnect(viewer);

  bool setSharpness(int viewer, int percent) =>
      percent >= 0 &&
      percent <= 300 &&
      (_sharpness?.call(viewer, percent) ?? false);

  static NativePreview? tryLoad() {
    final path = locateCoreLibrary();
    if (path == null) return null;
    try {
      return NativePreview._(ffi.DynamicLibrary.open(path), path);
    } on ArgumentError {
      return null;
    }
  }

  int connect(String address, int port, String code, String identity) {
    final addressBytes = utf8.encode(address);
    final codeBytes = utf8.encode(code);
    final identityBytes = utf8.encode(identity);
    if (port < 1 ||
        port > 65535 ||
        addressBytes.length > 128 ||
        codeBytes.length != 6 ||
        identityBytes.length > 128) {
      return 0;
    }
    return using((arena) {
      final nativeCode = _text(arena, codeBytes);
      try {
        return _connect(
          _text(arena, addressBytes),
          addressBytes.length,
          port,
          nativeCode,
          codeBytes.length,
          _text(arena, identityBytes),
          identityBytes.length,
        );
      } finally {
        nativeCode
            .asTypedList(codeBytes.length)
            .fillRange(0, codeBytes.length, 0);
        codeBytes.fillRange(0, codeBytes.length, 0);
      }
    });
  }

  Future<int?> attachTexture(
    int viewer, {
    bool accelerated = true,
    void Function(int)? onFallback,
  }) async {
    if (onFallback != null) {
      _textureChanges[viewer] = (id) {
        if (_subscriptions) _votes.attach(viewer, id);
        onFallback(id);
      };
      _installTextureHandler();
    }
    try {
      final texture = await _textureChannel.invokeMethod<int>('attach', {
        'viewer': viewer,
        'library': _libraryPath,
        'accelerated': accelerated,
      });
      if (texture == null) {
        _textureChanges.remove(viewer);
      } else {
        if (_subscriptions) _votes.attach(viewer, texture);
      }
      return texture;
    } catch (_) {
      _textureChanges.remove(viewer);
      rethrow;
    }
  }

  Future<int?> setRenderingAcceleration(int viewer, bool enabled) async {
    try {
      final texture = await _textureChannel.invokeMethod<int>(
        'renderAcceleration',
        {'viewer': viewer, 'accelerated': enabled},
      );
      if (texture != null && _subscriptions && _votes.attached(viewer)) {
        _votes.attach(viewer, texture);
      }
      return texture;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> setFullscreen(bool enabled) =>
      _textureChannel.invokeMethod<void>('fullscreen', enabled);

  void setVideoVisible(int viewer, bool visible) {
    if (_subscriptions) {
      _votes.setVisible(viewer, visible);
    } else {
      _visibility?.call(viewer, visible);
    }
  }

  static Future<String?> selectDirectory() =>
      _textureChannel.invokeMethod<String>('selectDirectory');

  static Future<String?> defaultDownloadDirectory() =>
      _textureChannel.invokeMethod<String>('defaultDownloadDirectory');

  static Future<List<String>> selectFiles() async =>
      await _textureChannel.invokeListMethod<String>('selectFiles') ?? const [];

  static Future<Map<String, Object?>> fileLocations() async =>
      await _textureChannel.invokeMapMethod<String, Object?>('fileLocations') ??
      const {};

  static Future<void> watchDroppedFiles(
    void Function(List<String>, Offset?)? onDrop, {
    void Function(Offset?)? onDrag,
  }) async {
    _dropListener = onDrop;
    _dragListener = onDrag;
    _installTextureHandler();
    await _textureChannel.invokeMethod<void>('acceptFileDrops', onDrop != null);
  }

  static Offset? _dropPosition(Object? value) => switch (value) {
    [final num x, final num y] => Offset(x.toDouble(), y.toDouble()),
    _ => null,
  };

  static void _installTextureHandler() {
    _textureChannel.setMethodCallHandler((call) async {
      final arguments = call.arguments;
      if (call.method == 'filesDropped') {
        switch (arguments) {
          case {'paths': final List paths, 'position': final location}:
            _dropListener?.call(
              paths.whereType<String>().toList(),
              _dropPosition(location),
            );
          case final List paths:
            _dropListener?.call(paths.whereType<String>().toList(), null);
        }
      } else if (call.method == 'fileDrag') {
        _dragListener?.call(_dropPosition(arguments));
      }
      if ((call.method, arguments)
          case ('textureFallback', [final int viewer, final int texture])
          when texture >= 0) {
        _textureChanges[viewer]?.call(texture);
      }
    });
  }

  Future<void> stop(int viewer) async {
    forceDisconnect(viewer);
    await detachTexture(viewer);
  }

  Future<void> detachTexture(int viewer) async {
    if (_subscriptions) _votes.detach(viewer);
    _textureChanges.remove(viewer);
    try {
      await _textureChannel.invokeMethod<void>('detach', viewer);
    } on PlatformException {
      // A runner may already be shutting down.
    } on MissingPluginException {
      // There is no texture when the preview runner is unavailable.
    }
  }

  PreviewState inspect(int viewer) {
    final size = _size(viewer);
    return PreviewState(
      status: _status(viewer),
      width: size >>> 32,
      height: size & 0xffffffff,
      presented: _presented(viewer),
      textureWaitUs: _textureWait(viewer),
    );
  }

  static int Function(int) _counter(ffi.DynamicLibrary library, String name) =>
      library
          .lookupFunction<ffi.Uint64 Function(ffi.Uint64), int Function(int)>(
            name,
          );

  static bool Function(int, bool)? _videoVisibility(
    ffi.DynamicLibrary library,
  ) {
    const name = 'nexdesk_m2_video_visible';
    if (!library.providesSymbol(name)) return null;
    return library.lookupFunction<
      ffi.Bool Function(ffi.Uint64, ffi.Bool),
      bool Function(int, bool)
    >(name);
  }

  static ffi.Pointer<ffi.Uint8> _text(Arena arena, List<int> bytes) {
    if (bytes.isEmpty) return ffi.nullptr;
    final buffer = arena<ffi.Uint8>(bytes.length);
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    return buffer;
  }
}

/// Engine-local visibility votes. The same viewer can have unrelated texture
/// IDs in the deck and wall. A vote may arrive before attachment completes.
final class TextureVisibility {
  TextureVisibility(this._channel, {this.fallback});

  final MethodChannel _channel;
  final bool Function(int, bool)? fallback;
  final _textures = <int, int>{};
  final _visible = <int, bool>{};

  bool attached(int viewer) => _textures.containsKey(viewer);

  void attach(int viewer, int texture) {
    _textures[viewer] = texture;
    setVisible(viewer, _visible[viewer] ?? true);
  }

  void detach(int viewer) {
    _textures.remove(viewer);
    _visible.remove(viewer);
  }

  void setVisible(int viewer, bool visible) {
    _visible[viewer] = visible;
    if (_textures[viewer] case final texture?) {
      unawaited(_vote(viewer, texture, visible));
    }
  }

  Future<void> _vote(int viewer, int texture, bool visible) async {
    try {
      await _channel.invokeMethod<bool>('setSubscriptionVisible', {
        'textureId': texture,
        'visible': visible,
      });
    } on MissingPluginException {
      if (_textures[viewer] == texture && _visible[viewer] == visible) {
        fallback?.call(viewer, visible);
      }
    } on PlatformException {
      // A detached texture must not change another engine's video demand.
    }
  }
}

final class PreviewState {
  const PreviewState({
    this.status = 0,
    this.width = 0,
    this.height = 0,
    this.presented = 0,
    this.textureWaitUs = 0,
  });

  final int status, width, height, presented, textureWaitUs;
}
