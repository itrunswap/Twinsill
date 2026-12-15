import 'dart:convert';
import 'dart:typed_data';

import 'local_clipboard_media.dart';
import 'native_collaboration.dart';

const clipboardByteLimit = 1024 * 1024;
const _messageBytes = 4096;

String normalizeClipboard(String text) =>
    text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

void validateClipboard(String text, {int limit = clipboardByteLimit}) {
  if (text.isEmpty) throw const CollaborationIssue('empty_clipboard');
  if (text.length > limit || utf8.encode(text).length > limit) {
    throw const CollaborationIssue('limit');
  }
  if (RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\x9F]').hasMatch(text)) {
    throw const CollaborationIssue('invalid');
  }
}

/// Both committed text and clipboard chunks have a 4096-byte UTF-8 budget.
Iterable<String> textChunks(String text) sync* {
  final runes = text.runes.iterator;
  var start = 0, bytes = 0;
  while (runes.moveNext()) {
    final size = switch (runes.current) {
      <= 0x7f => 1,
      <= 0x7ff => 2,
      <= 0xffff => 3,
      _ => 4,
    };
    if (bytes + size > _messageBytes) {
      yield text.substring(start, runes.rawIndex);
      start = runes.rawIndex;
      bytes = 0;
    }
    bytes += size;
  }
  if (start < text.length) yield text.substring(start);
}

typedef ClipboardRevision = ({int version, int size, ClipboardFormat format});

// The native bridge pipelines smaller control messages under this limit.
const _pngBlock = 45 * 1024;

/// No clipboard content is requested by a probe. A version is opaque and
/// meaningful only for this viewer. Never mix chunks across two revisions.
final class ClipboardTransfer {
  ClipboardTransfer(
    this.backend,
    this.viewer,
    this.active, {
    this.media = false,
  });
  final bool media;
  final NativeCollaboration backend;
  final int viewer;
  final bool Function() active;
  static int _sequence = 0;

  void check() {
    if (!active()) throw const CollaborationIssue('canceled');
  }

  Future<Map> _request(
    String kind, [
    Map<String, Object?> fields = const {},
  ]) async {
    check();
    final result = await backend.remote(viewer, kind, fields: fields);
    check();
    if (result['ok'] case final Map ok) return ok;
    throw const CollaborationIssue('invalid');
  }

  ClipboardRevision _revision(Map result) {
    if (result
        case {
          'kind': 'clipboard_state',
          'version': final int version,
          'size': final int size,
        }
        when version > 0 && size >= -1 && size <= clipboardByteLimit) {
      return (version: version, size: size, format: ClipboardFormat.text);
    }
    throw const CollaborationIssue('invalid');
  }

  ClipboardRevision _mediaRevision(Map result) {
    if (result
        case {
          'kind': 'clipboard_media_state',
          'version': final int version,
          'size': final int size,
          'format': final String format,
        }
        when version > 0 && size >= -1) {
      for (final value in ClipboardFormat.values) {
        if (value.name != format) continue;
        final valid = switch (value) {
          ClipboardFormat.text => size <= clipboardByteLimit,
          ClipboardFormat.png => size <= clipboardPngLimit,
          _ => size == 0,
        };
        if (valid) return (version: version, size: size, format: value);
      }
    }
    throw const CollaborationIssue('clipboard_invalid');
  }

  Future<ClipboardRevision> probe() async => media
      ? _mediaRevision(await _request('clipboard_media_probe'))
      : _revision(await _request('clipboard_probe'));

  Future<String> fetchImageText(ClipboardRevision image) async {
    if (!media || image.format != ClipboardFormat.png) {
      throw const CollaborationIssue('empty_clipboard');
    }
    final text = _revision(
      await _request('clipboard_text_probe', {'version': image.version}),
    );
    if (text.version != image.version) {
      throw const CollaborationIssue('changed');
    }
    return fetch(text);
  }

  /// Only shared-root relative names. The peer never gets to set the
  /// download folder or supply a native path to a local filesystem API.
  Future<({List<String> source, List<String> items})> files(
    ClipboardRevision at,
  ) async {
    if (!media || at.format != ClipboardFormat.files) {
      throw const CollaborationIssue('no_files');
    }
    final response = await _request('clipboard_files', {'version': at.version});
    bool valid(Object? part) =>
        part is String &&
        part.isNotEmpty &&
        part != '.' &&
        part != '..' &&
        part.length <= 255 &&
        !RegExp(r'[\\/:\x00-\x1f\x7f-\x9f]').hasMatch(part);
    if (response
        case {
          'kind': 'clipboard_files',
          'version': final int version,
          'source': final List source,
          'items': final List items,
        }
        when version == at.version &&
            source.length < 32 &&
            source.every(valid) &&
            items.isNotEmpty &&
            items.length <= 32 &&
            items.every(valid) &&
            items.toSet().length == items.length) {
      return (
        source: List<String>.of(source.cast<String>()),
        items: List<String>.of(items.cast<String>()),
      );
    }
    throw const CollaborationIssue('clipboard_invalid');
  }

  void _checkImage(int length) {
    if (!media) throw const CollaborationIssue('image_unsupported');
    if (length < 0 || length > clipboardPngLimit) {
      throw const CollaborationIssue('image_limit');
    }
  }

  Future<Uint8List> fetchPng(
    ClipboardRevision revision, {
    void Function(int, int)? progress,
  }) async {
    if (revision.format != ClipboardFormat.png) {
      throw const CollaborationIssue('no_image');
    }
    var total = revision.size;
    _checkImage(total);
    final bytes = BytesBuilder(copy: false);
    do {
      final result = await _request('clipboard_png_fetch', {
        'version': revision.version,
        'offset': bytes.length,
      });
      final size = result['size'];
      final data = result['data'];
      if (result['kind'] != 'clipboard_png_chunk' ||
          result['version'] != revision.version ||
          size is! int ||
          size <= 0 ||
          (total != 0 && total != size) ||
          data is! String ||
          data.isEmpty ||
          data.length > _pngBlock ~/ 3 * 4) {
        throw const CollaborationIssue('clipboard_invalid');
      }
      _checkImage(total = size);
      final Uint8List part;
      try {
        part = base64Decode(data);
      } on FormatException {
        throw const CollaborationIssue('clipboard_invalid');
      }
      if (part.isEmpty ||
          part.length > _pngBlock ||
          bytes.length + part.length > total ||
          (bytes.length + part.length < total && part.length != _pngBlock)) {
        throw const CollaborationIssue('clipboard_invalid');
      }
      bytes.add(part);
      progress?.call(bytes.length, total);
    } while (bytes.length < total);
    return bytes.takeBytes();
  }

  Future<ClipboardRevision> pushPng(
    ClipboardRevision revision,
    Uint8List bytes, {
    required Future<bool> Function() unchanged,
    void Function(int, int)? progress,
    void Function()? committing,
  }) async {
    _checkImage(bytes.length);
    if (bytes.isEmpty) throw const CollaborationIssue('no_image');
    final transfer = ++_sequence;
    // A finish=true request may already have changed the OS clipboard when
    // its reply arrives. Keep the final byte for a separate commit, even
    // for images smaller than a batch. No wire change is needed on old hosts.
    final staged = bytes.length - 1;
    var offset = 0;
    while (offset < bytes.length) {
      final finish = offset == staged;
      final end = finish ? bytes.length : (offset + _pngBlock).clamp(0, staged);
      check();
      if (!await unchanged()) throw const CollaborationIssue('changed');
      check();
      if (finish) committing?.call();
      final result = await _request('clipboard_png_push', {
        'version': revision.version,
        'transfer': transfer,
        'offset': offset,
        'data': base64Encode(Uint8List.sublistView(bytes, offset, end)),
        'finish': finish,
      });
      if (finish) {
        final next = _mediaRevision(result);
        if (next.format != ClipboardFormat.png ||
            next.size != bytes.length ||
            next.version == revision.version) {
          throw const CollaborationIssue('clipboard_invalid');
        }
        return next;
      }
      if (result['kind'] != 'ok') {
        throw const CollaborationIssue('clipboard_invalid');
      }
      offset = end;
      progress?.call(end, bytes.length);
    }
    throw const CollaborationIssue('no_image');
  }

  Future<String> fetch(ClipboardRevision revision) async {
    if (revision.format != ClipboardFormat.text) {
      throw const CollaborationIssue('empty_clipboard');
    }
    if (revision.size < 0) throw const CollaborationIssue('limit');
    if (revision.size == 0) throw const CollaborationIssue('empty_clipboard');
    final text = StringBuffer();
    var offset = 0;
    while (offset < revision.size) {
      final result = await _request('clipboard_fetch', {
        'version': revision.version,
        'offset': offset,
      });
      final part = result['text'];
      if (result['kind'] != 'clipboard_chunk' ||
          result['version'] != revision.version ||
          part is! String ||
          part.isEmpty) {
        throw const CollaborationIssue('invalid');
      }
      final count = utf8.encode(part).length;
      if (count > _messageBytes || offset + count > revision.size) {
        throw const CollaborationIssue('invalid');
      }
      offset += count;
      text.write(part);
    }
    final value = normalizeClipboard(text.toString());
    validateClipboard(value);
    return value;
  }

  Future<ClipboardRevision> push(
    ClipboardRevision revision,
    String text,
  ) async {
    validateClipboard(text);
    final transfer = ++_sequence;
    var offset = 0, end = 0;
    for (final part in textChunks(text)) {
      end += part.length;
      final finish = end == text.length;
      final result = await _request('clipboard_push', {
        'version': revision.version,
        'transfer': transfer,
        'offset': offset,
        'text': part,
        'finish': finish,
      });
      if (finish) return _revision(result);
      if (result['kind'] != 'ok') throw const CollaborationIssue('invalid');
      offset += utf8.encode(part).length;
    }
    throw const CollaborationIssue('empty_clipboard');
  }

  Future<String> legacyRead() async {
    final response = await _request('clipboard_read');
    final value = response['text'];
    if (value is! String) throw const CollaborationIssue('empty_clipboard');
    final text = normalizeClipboard(value);
    validateClipboard(text, limit: _messageBytes);
    return text;
  }

  Future<void> legacyWrite(String text) async {
    validateClipboard(text, limit: _messageBytes);
    await _request('clipboard_write', {'text': text});
  }
}
