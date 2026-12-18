import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/clipboard_transfer.dart';
import 'package:twinsill_desktop/lan/local_clipboard_media.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/session/clipboard_downloads.dart';
import 'package:twinsill_desktop/session/native_file_offer.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';

const _channel = MethodChannel('dev.nexdesk/paste');
const _names = ['说明.txt', '空目录'];
const _windows = TargetPlatformVariant({TargetPlatform.windows});
const _mac = TargetPlatformVariant({TargetPlatform.macOS});
const _both = TargetPlatformVariant({
  TargetPlatform.windows,
  TargetPlatform.macOS,
});

class _Board extends Fake implements ClipboardMediaPort {
  int stamp = 71;
  @override
  int sequence() => stamp;
}

class _Stage extends Fake implements Directory {
  int created = 0, removed = 0;
  @override
  String get path => 'twinsill-paste-mock';
  @override
  Future<Directory> createTemp([String? prefix]) async {
    expectSync(prefix, 'twinsill-paste-');
    created++;
    return this;
  }

  @override
  Future<Directory> delete({bool recursive = false}) async {
    expectSync(recursive, isTrue);
    removed++;
    return this;
  }
}

class _Offers extends Fake implements NativeCollaboration {
  final board = _Board();
  final downloader = ClipboardDownloads();
  final owner = NativeFileOffer();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final messages = <String>[];
  final requests = <Map<String, Object?>>[];
  int version = 11;
  bool active = true;
  String? source;
  Completer<void>? installing;
  late final TransferCenter center = TransferCenter.withTransport(
    (viewer, request) async {
      expectSync(viewer, 7);
      requests.add(request);
      return {
        'ok': {'task': 1},
      };
    },
    (viewer) => {
      'tasks': [
        if (requests.isNotEmpty) {'id': 1, 'phase': 'complete'},
      ],
    },
  );

  _Offers() {
    LocalClipboardMedia.debugPort = board;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      if (call.method == 'revokeFileOffer') return true;
      expectSync(call.method, 'installFileOffer');
      await installing?.future;
      if (defaultTargetPlatform == TargetPlatform.windows) board.stamp++;
      return board.stamp;
    });
  }

  void dispose() {
    owner.revoke();
    downloader.dispose();
    center.dispose();
    LocalClipboardMedia.debugPort = null;
    _channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(_channel, null);
  }

  Future<bool> install([NativeFileOffer? next]) => (next ?? owner).install(
    pipe: ClipboardTransfer(this, 7, () => active, media: true),
    revision: (version: version, size: 0, format: ClipboardFormat.files),
    stamp: board.stamp,
    label: '演示电脑',
    transfers: downloader,
    center: center,
  );

  String get id =>
      (calls.lastWhere((call) => call.method == 'installFileOffer').arguments
              as Map)['id']
          as String;

  Future<Object?> fromRunner(String method, Object args) async {
    final bytes = await messenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall(method, args)),
      null,
    );
    return bytes == null ? null : _channel.codec.decodeEnvelope(bytes);
  }

  Future<Object?> save(String dir, {String? token}) =>
      fromRunner('saveOffer', {'id': token ?? id, 'directory': dir});
  Future<Object?> paste([String? token]) =>
      fromRunner('materialize', token ?? id);
  Future<Object?> perform() =>
      defaultTargetPlatform == TargetPlatform.macOS ? save('/chosen') : paste();

  @override
  Future<Map<String, Object?>> remote(
    int viewer,
    String method, {
    Map<String, Object?> fields = const {},
    bool remember = false,
  }) async {
    expectSync(viewer, 7);
    messages.add(method);
    if (method == 'clipboard_files') {
      expectSync(fields, {'version': version});
      return {
        'ok': {
          'kind': 'clipboard_files',
          'version': version,
          'source': [source ?? 'copy-$version'],
          'items': _names,
        },
      };
    }
    expectSync(method, 'clipboard_media_probe');
    return {
      'ok': {
        'kind': 'clipboard_media_state',
        'version': version,
        'format': 'files',
        'size': 0,
      },
    };
  }
}

void main() {
  testWidgets(
    'publish only opaque id, revision guard and names; revoke on expiry',
    (tester) async {
      final h = _Offers();
      try {
        h.source = 'private';
        expect(await h.install(), isFalse);
        expect(h.calls, isEmpty);
        h.source = null;
        expect(await h.install(), isTrue);
        final id = h.id;
        expect(id, hasLength(32));
        expect(h.calls.single.arguments, {
          'id': id,
          'items': _names,
          'stamp': 71,
        });
        expect(h.owner.owns(h.board.stamp), isTrue);
        expect(h.messages, ['clipboard_files', 'clipboard_files']);
        await tester.pump(const Duration(minutes: 10, seconds: 1));
        expect(h.owner.owns(h.board.stamp), isFalse);
        expect(h.calls.last.method, 'revokeFileOffer');
        expect(h.calls.last.arguments, id);
        expect(await h.perform(), anyOf(isFalse, isEmpty));
        expect(h.requests, isEmpty);
      } finally {
        h.dispose();
      }
    },
    variant: _both,
  );

  testWidgets('revoke during installation cannot re-enable a stale offer', (
    tester,
  ) async {
    final h = _Offers()..installing = Completer<void>();
    try {
      final installing = h.install();
      await tester.pump();
      final id = h.id;
      h.owner.revoke();
      h.installing!.complete();
      expect(await installing, isFalse);
      expect(h.calls.last.method, 'revokeFileOffer');
      expect(h.calls.last.arguments, id);
      expect(h.owner.owns(h.board.stamp), isFalse);
      expect(h.requests, isEmpty);
    } finally {
      h.dispose();
    }
  }, variant: _both);

  testWidgets(
    'stale token, local copy, tab change and updated remote selection are refused',
    (tester) async {
      final h = _Offers();
      final next = NativeFileOffer();
      try {
        expect(await h.install(), isTrue);
        final first = h.id;
        expect(await h.install(next), isTrue);
        expect(h.owner.owns(h.board.stamp), isFalse);
        expect(next.owns(h.board.stamp), isTrue);
        expect(await h.paste(first), isEmpty);
        expect(await h.save('/chosen', token: first), isFalse);
        h.board.stamp++;
        expect(await h.perform(), anyOf(isFalse, isEmpty));
        expect(await h.install(next), isTrue);
        h.active = false;
        expect(await h.perform(), anyOf(isFalse, isEmpty));
        h.active = true;
        h.version++;
        expect(await h.perform(), anyOf(isFalse, isEmpty));
        expect(h.requests, isEmpty);
      } finally {
        next.revoke();
        h.dispose();
      }
    },
    variant: _both,
  );

  testWidgets(
    'deactivated session cannot regain a stale shell offer on reconnect',
    (tester) async {
      final h = _Offers();
      try {
        expect(await h.install(), isTrue);
        final token = h.id;
        h.active = false;
        h.owner.revokeIfInactive();
        await tester.pump();
        h.active = true;
        expect(h.owner.owns(h.board.stamp), isFalse);
        expect(h.calls.last.method, 'revokeFileOffer');
        expect(h.calls.last.arguments, token);
        expect(await h.perform(), anyOf(isFalse, isEmpty));
        expect(h.requests, isEmpty);
      } finally {
        h.dispose();
      }
    },
    variant: _both,
  );

  testWidgets(
    'authorization lost while checking staged paths returns no partial files',
    (tester) async {
      final h = _Offers();
      final stage = _Stage();
      await IOOverrides.runZoned(
        () async {
          try {
            expect(await h.install(), isTrue);
            final paste = h.paste();
            await tester.pump();
            await tester.pump(TransferCenter.pollInterval);
            expect(await paste, isEmpty);
            expect(h.requests, hasLength(1));
            expect(stage.removed, 1);
          } finally {
            h.dispose();
          }
        },
        getSystemTempDirectory: () => stage,
        fseGetType: (path, links) async {
          expectSync(links, isFalse);
          if (path.endsWith('.txt')) {
            h.active = false;
            return FileSystemEntityType.file;
          }
          return FileSystemEntityType.directory;
        },
      );
    },
    variant: _windows,
  );

  testWidgets(
    'Explorer materialization coalesces readers into one staged transfer',
    (tester) async {
      final h = _Offers();
      final stage = _Stage();
      await IOOverrides.runZoned(
        () async {
          try {
            expect(await h.install(), isTrue);
            expect(await h.save('/chosen'), isFalse);
            expect(stage.created, 0);
            final one = h.paste(), two = h.paste();
            await tester.pump();
            await tester.pump(TransferCenter.pollInterval);
            final expected = [
              for (final name in _names)
                [stage.path, name].join(Platform.pathSeparator),
            ];
            expect(await one, expected);
            expect(await two, expected);
            expect(await h.paste(), expected);
            expect(stage.created, 1);
            expect(h.requests.single, {
              'operation': 'transfer',
              'stage': stage.path,
              'transfer': {
                'direction': 'download',
                'source': ['copy-11'],
                'destination': [],
                'items': _names,
                'conflict': 'keep_both',
              },
            });
            expect(stage.removed, 0);
          } finally {
            h.dispose();
            await tester.pump(const Duration(hours: 1, seconds: 1));
          }
        },
        getSystemTempDirectory: () => stage,
        fseGetType: (path, links) async {
          expectSync(links, isFalse);
          return path.endsWith('.txt')
              ? FileSystemEntityType.file
              : FileSystemEntityType.directory;
        },
      );
      expect(stage.removed, 1);
    },
    variant: _windows,
  );

  testWidgets(
    'Mac only accepts an explicit valid folder once and never stages for preview',
    (tester) async {
      final h = _Offers();
      try {
        expect(await h.install(), isTrue);
        expect(await h.paste(), isEmpty);
        expect(await h.save('relative/folder'), isFalse);
        expect(await h.save('/chosen\u0000/other'), isFalse);
        expect(h.requests, isEmpty);
        final first = h.save('/chosen'), second = h.save('/chosen');
        expect(await first, isTrue);
        expect(await second, isTrue);
        expect(await h.save('/another'), isFalse);
        expect(h.requests.single, {
          'operation': 'transfer',
          'stage': '/chosen',
          'transfer': {
            'direction': 'download',
            'source': ['copy-11'],
            'destination': [],
            'items': _names,
            'conflict': 'keep_both',
          },
        });
        expect(h.board.stamp, 71);
      } finally {
        h.dispose();
      }
    },
    variant: _mac,
  );
}
