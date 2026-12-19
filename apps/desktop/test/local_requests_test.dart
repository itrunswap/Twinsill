import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/local_requests.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';
import 'package:twinsill_desktop/settings/workspace_preferences.dart';

void main() {
  const origin = 'https://directory.test';
  test('local reads and settings writes bypass blocked probes while probes share work', () async {
    final sent = <(int, Map<String, Object?>)>[];
    final release = Completer<Object?>();
    final queue = LocalRequests((lane, request) async {
      sent.add((lane, request));
      if (request['operation'] == 'directory_presence') return release.future;
      return 'local';
    });
    final pending = PresenceRequest(origin, '100000001');
    final first = queue.request(pending);
    final same = queue.request(PresenceRequest(origin, '100000001'));
    final other = queue.request(
      PresenceRequest('https://other.test', '100000001'),
    );
    final queued = PresenceRequest(origin, '100000003');
    final third = queue.request(queued);
    expect(sent, hasLength(2));
    expect(sent.map((entry) => entry.$1).toSet(), {1, 2});
    expect(sent.first.$2, isNot(isA<PresenceRequest>()));
    pending.cancel();
    queued.cancel();
    expect(await first, isNull);
    expect(await third, isNull);

    for (final operation in [
      'recent',
      'save_workspace_preferences',
      'directory_recent',
    ]) {
      expect(await queue.request({'operation': operation}), 'local');
      expect(sent.last.$1, 0);
      expect(sent.last.$2, {'operation': operation});
    }
    expect(release.isCompleted, isFalse);
    release.complete({'online': true});
    expect(await same, {'online': true});
    expect(await other, {'online': true});
    expect(sent, hasLength(5));
  });

  testWidgets(
    'a timed out request holds its worker until the native call returns',
    (tester) async {
      final requests = <Completer<Object?>>[];
      final queue = LocalRequests((_, _) {
        final call = Completer<Object?>();
        requests.add(call);
        return call.future;
      });
      final metrics = ProbeMetrics();
      final first = queue.request(
        PresenceRequest(origin, '100000001', metrics: metrics),
      );
      final second = queue.request(PresenceRequest(origin, '100000002'));
      await tester.pump(const Duration(seconds: 6));
      expect(await first, isNull);
      expect(await second, isNull);
      expect(metrics.toJson()['timeouts'], 1);
      expect(metrics.toJson()['active'], 1);
      expect(metrics.toJson()['released'], 0);
      final canceled = PresenceRequest(origin, '100000003', metrics: metrics);
      final waiting = queue.request(canceled);
      expect(metrics.toJson()['waiting'], 1);
      canceled.cancel();
      expect(await waiting, isNull);
      expect(metrics.toJson()['waiting'], 0);
      expect(metrics.toJson()['withdrawn'], 1);
      final replacement = queue.request(PresenceRequest(origin, '100000001'));
      expect(requests, hasLength(2));
      requests.first.complete({'online': false});
      await tester.pump();
      expect(requests, hasLength(3));
      expect(metrics.toJson()['active'], 0);
      expect(metrics.toJson()['released'], 1);
      expect(metrics.toJson()['last_worker_ms'], isNonNegative);
      expect(metrics.toJson()['last_queue_ms'], isNonNegative);
      requests[1].complete(null);
      requests.last.complete({'online': true});
      expect(await replacement, {'online': true});
      await tester.pump();
    },
  );

  testWidgets(
    'the network queue bounds distinct requests and drops withdrawn work',
    (tester) async {
      final release = Completer<Object?>();
      var sent = 0;
      final queue = LocalRequests((_, _) {
        sent++;
        return release.future;
      });
      final probes = List.generate(
        16,
        (i) => PresenceRequest(origin, '${100000000 + i}'),
      );
      final pending = probes.map(queue.request).toList();
      expect(await queue.request(PresenceRequest(origin, '100000099')), isNull);
      expect(sent, 2);
      for (final probe in probes) {
        probe.cancel();
      }
      expect(await Future.wait(pending), everyElement(isNull));
      release.complete({'online': true});
      await tester.pump();
      expect(sent, 2);
    },
  );

  const library = String.fromEnvironment('NEXDESK_CORE_LIBRARY');
  final nativeAvailable =
      library.isNotEmpty &&
      Platform.environment.containsKey('NEXDESK_DATA_DIR');

  test(
    'real FFI distinguishes rate-limited, unavailable and offline presence',
    () async {
      final native = NativeDesktop.tryLoad(NativePreview.tryLoad())!;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:${server.port}';
      final replies = [429, 503, 409, 200];
      server.listen((request) async {
        request.response.statusCode = replies.removeAt(0);
        request.response.write('{"online":false}');
        await request.response.close();
      });
      Future<Object?> check() =>
          native.local(PresenceRequest(origin, '100000001'));
      try {
        expect(await check(), {'online': null, 'issue': 'rate_limited'});
        expect(await check(), {'online': null});
        expect(await check(), {'online': null});
        expect(await check(), {'online': false});
        expect(replies, isEmpty);
      } finally {
        await server.close(force: true);
      }
    },
    skip: !nativeAvailable,
  );

  test('real FFI local history and saving complete before two HTTP probes are released', () async {
    final native = NativeDesktop.tryLoad(NativePreview.tryLoad())!;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final blocked = Completer<void>();
    final release = Completer<void>();
    var count = 0;
    server.listen((request) async {
      if (++count == 2) blocked.complete();
      await release.future;
      request.response.write('{"online":true}');
      await request.response.close();
    });
    final origin = 'http://127.0.0.1:${server.port}';
    final settings = WorkspacePreferences.fromJson(
      await native.local({'operation': 'workspace_preferences'}),
    ).toJson();
    Future<void> local() async {
      final history = native.local({'operation': 'recent'});
      final saved = native.local({
        'operation': 'save_workspace_preferences',
        'settings': settings,
      });
      expect(await history, isA<List>());
      expect(await saved, isA<Map>());
    }

    final pending = <Future<Object?>>[];
    try {
      await local();
      for (final id in ['100000001', '100000002']) {
        pending.add(native.local(PresenceRequest(origin, id)));
      }
      await blocked.future.timeout(const Duration(seconds: 4));
      await local().timeout(const Duration(seconds: 3));
      expect(release.isCompleted, isFalse);
      release.complete();
      expect(await Future.wait(pending), everyElement({'online': true}));
    } finally {
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
    }
  }, skip: !nativeAvailable);
}
