import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../connection/native_library.dart';
import 'native_collaboration.dart';

const clipboardPngLimit = 8 * 1024 * 1024;

enum ClipboardFormat { text, png, files, other }

/// All operations are local. In particular a filename is never a remote
/// clipboard message. Only a confirmed file transfer may open a source path.
abstract interface class ClipboardMediaPort {
  int? sequence();
  Future<ClipboardFormat> format(int stamp);
  Future<Uint8List> readPng(int stamp);
  Future<List<String>> files(int stamp);
  Future<void> writePng(
    int stamp,
    Uint8List bytes,
    void Function(VoidCallback) registerCancel,
  );
}

abstract final class LocalClipboardMedia {
  static final ClipboardMediaPort? _native = _SystemClipboard.tryLoad();
  static ClipboardMediaPort? get port => debugPort ?? _native;

  @visibleForTesting
  static ClipboardMediaPort? debugPort;
  @visibleForTesting
  static Future<List<String>> Function()? debugReadFiles;
  @visibleForTesting
  static Future<int?> Function()? debugSequence;

  static Future<int?> sequence() async {
    if (debugSequence case final get?) return get();
    return port?.sequence();
  }

  static Future<List<String>> readFiles() async {
    if (debugReadFiles case final read?) return read();
    final board = port;
    final stamp = board?.sequence();
    if (board == null ||
        stamp == null ||
        await board.format(stamp) != ClipboardFormat.files) {
      return const [];
    }
    return board.files(stamp);
  }
}

int _checked(int status) {
  if (status > 0) return status;
  throw CollaborationIssue(switch (status) {
    -2 => 'changed',
    -3 => 'limit',
    -4 => 'clipboard_invalid',
    _ => 'unavailable',
  });
}

class _SystemClipboard implements ClipboardMediaPort {
  _SystemClipboard(this.path, this.library);

  final String path;
  final ffi.DynamicLibrary library;

  static _SystemClipboard? tryLoad() {
    if (!Platform.isWindows && !Platform.isMacOS) return null;
    final path = locateCoreLibrary();
    if (path == null) return null;
    try {
      final library = ffi.DynamicLibrary.open(path);
      for (final name in [
        'sequence',
        'format',
        'read',
        'writer',
        'write_png',
        'cancel',
      ]) {
        if (!library.providesSymbol('nexdesk_clipboard_$name')) {
          library.close();
          return null;
        }
      }
      return _SystemClipboard(path, library);
    } on ArgumentError {
      return null;
    }
  }

  @override
  int? sequence() {
    final value = library.lookupFunction<ffi.Uint64 Function(), int Function()>(
      'nexdesk_clipboard_sequence',
    )();
    return value == 0 ? null : value;
  }

  @override
  Future<ClipboardFormat> format(int stamp) => _format(path, stamp);

  @override
  Future<Uint8List> readPng(int stamp) =>
      _load(path, stamp, ClipboardFormat.png);

  @override
  Future<List<String>> files(int stamp) async {
    final data = await _load(path, stamp, ClipboardFormat.files);
    final paths = jsonDecode(utf8.decode(data)) as List;
    return paths.cast<String>().toList(growable: false);
  }

  @override
  Future<void> writePng(
    int stamp,
    Uint8List bytes,
    void Function(VoidCallback) registerCancel,
  ) async {
    final ticket = library
        .lookupFunction<ffi.Uint64 Function(), int Function()>(
          'nexdesk_clipboard_writer',
        )();
    final revoke = library
        .lookupFunction<ffi.Void Function(ffi.Uint64), void Function(int)>(
          'nexdesk_clipboard_cancel',
        );
    void cancel() => revoke(ticket);
    registerCancel(cancel);
    try {
      await _write(path, stamp, ticket, bytes);
    } finally {
      cancel();
    }
  }
}

// Never send a native handle across isolates. Only the worker owns this
// reference and releases it even if the clipboard changed during conversion.
Future<T> _worker<T>(String path, T Function(ffi.DynamicLibrary) action) =>
    Isolate.run(() {
      final library = ffi.DynamicLibrary.open(path);
      try {
        return action(library);
      } finally {
        library.close();
      }
    });

Future<ClipboardFormat> _format(String path, int stamp) =>
    _worker(path, (library) {
      final value = library
          .lookupFunction<ffi.Int32 Function(ffi.Uint64), int Function(int)>(
            'nexdesk_clipboard_format',
          )(stamp);
      return ClipboardFormat.values[_checked(value) - 1];
    });

Future<Uint8List> _load(String path, int stamp, ClipboardFormat format) =>
    _worker(path, (library) {
      final read = library
          .lookupFunction<
            ffi.Int32 Function(
              ffi.Uint64,
              ffi.Int32,
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
            ),
            int Function(int, int, ffi.Pointer<ffi.Uint8>, int)
          >('nexdesk_clipboard_read');
      final capacity = format == ClipboardFormat.png
          ? clipboardPngLimit
          : 128 * 1024;
      final buffer = malloc<ffi.Uint8>(capacity);
      try {
        final size = _checked(read(stamp, format.index + 1, buffer, capacity));
        return Uint8List.fromList(buffer.asTypedList(size));
      } finally {
        malloc.free(buffer);
      }
    });

Future<void> _write(String path, int stamp, int ticket, Uint8List bytes) =>
    _worker(path, (library) {
      final write = library
          .lookupFunction<
            ffi.Int32 Function(
              ffi.Uint64,
              ffi.Uint64,
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
            ),
            int Function(int, int, ffi.Pointer<ffi.Uint8>, int)
          >('nexdesk_clipboard_write_png');
      using((arena) {
        final buffer = arena<ffi.Uint8>(bytes.length);
        buffer.asTypedList(bytes.length).setAll(0, bytes);
        _checked(write(stamp, ticket, buffer, bytes.length));
      });
    });
