import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';

class _Directory extends Fake implements NativeDesktop {
  @override
  bool get supportsDirectory => true;
  final checks = <String>[];
  bool reverse = false;
  Future<Object?> Function()? probe;

  @override
  Future<Object?> local(Map<String, Object?> req) async {
    switch (req['operation']) {
      case 'recent':
        return [];
      case 'directory_recent':
        return List.generate(
          32,
          (i) => {
            'device': '${100000000 + i}',
            'origin': i == 0 ? 'https://other.test' : 'https://example.test',
            'label': 'test',
            'identity': 'trusted',
            'remembered': false,
            'connected_at': reverse ? i : 1000 - i,
          },
        );
      case 'directory_presence':
        checks.add(req['device'] as String);
        if (probe case final handler?) return handler();
        return {'online': true};
    }
    return null;
  }
}

void main() {
  for (final online in [true, false]) {
    testWidgets(
      'an earlier online=$online result cannot survive repeated failures',
      (tester) async {
        final desktop = _Directory()..probe = () async => {'online': online};
        final history = DeviceHistory(desktop, now: tester.binding.clock.now);
        addTearDown(history.dispose);
        await history.load();
        final device = history.devices.first;
        await history.checkPresence(device);
        expect(history.presence(device), isNotNull);
        desktop.probe = () async => throw StateError('offline');
        for (var i = 0; i < 120; i++) {
          await tester.pump(const Duration(seconds: 30));
          await history.checkPresence(device);
        }
        expect(history.presence(device), isNull);
      },
    );
  }

  testWidgets(
    'a failed or rate-limited lookup keeps the original expiry and reports a reason',
    (tester) async {
      final desktop = _Directory()..probe = () async => {'online': false};
      final history = DeviceHistory(desktop, now: tester.binding.clock.now);
      await history.load();
      final device = history.devices.first;
      var updates = 0;
      history.addListener(() => ++updates);
      await history.checkPresence(device);
      final success = history.lastProbe(device)!.lastSuccess;
      expect(history.presence(device), isFalse);
      await tester.pump(
        DevicePresence.validity - const Duration(milliseconds: 1),
      );
      desktop.probe = () async => {'online': null, 'issue': 'rate_limited'};
      await history.checkPresence(device);
      expect(history.presence(device), isFalse);
      expect(history.lastProbe(device)!.result, PresenceResult.limited);
      expect(history.lastProbe(device)!.lastSuccess, success);
      expect(history.presenceDetail(device), contains('查询受限'));
      expect(updates, 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(updates, 3);
      expect(history.presence(device), isNull);
      expect(history.hasPresence, isFalse);
      final metrics = history.presenceDiagnostics();
      expect(metrics['limited'], 1);
      expect(metrics['oldest_success_seconds'], greaterThanOrEqualTo(120));
      expect(metrics.toString(), isNot(contains(device.address)));
      expect(history.presenceDetail(device), contains('已过期'));
      desktop.probe = () async => {'online': null};
      await history.checkPresence(device);
      expect(history.presence(device), isNull);
      expect(history.lastProbe(device)!.result, PresenceResult.failed);
      expect(history.presenceDetail(device), contains('查询失败'));
      desktop.probe = () async => {'online': true};
      await history.checkPresence(device);
      expect(history.presence(device), isTrue);
      expect(history.presenceDetail(device), isNot(contains('已过期')));
      history.dispose();
    },
  );

  test('page changes and directory replacement discard old replies and stop the rotation', () async {
    final desktop = _Directory();
    final history = DeviceHistory(desktop);
    addTearDown(history.dispose);
    await history.load();
    final device = history.devices.first;
    final started = Completer<void>();
    final pending = Completer<Object?>();
    desktop.probe = () {
      started.complete();
      return pending.future;
    };
    final old = history.refresh(reload: false);
    await started.future;
    await history.refresh();
    await history.checkPresence(device);
    expect(desktop.checks, hasLength(1));
    history.cancelChecks();
    expect(history.refreshing, isFalse);
    desktop.probe = () async => {'online': true};
    await history.checkPresence(device);
    pending.complete({'online': false});
    await old;
    expect(history.presence(device), isTrue);
    expect(desktop.checks, hasLength(2));
    expect(history.lastProbe(device)?.origin, device.origin);
    history.cancelChecks(clear: true);
    expect(history.presence(device), isNull);
    expect(history.lastProbe(device), isNull);
  });

  test(
    'a limited first device cannot starve the visible recent list',
    () async {
      final desktop = _Directory();
      var now = DateTime.utc(2026);
      final history = DeviceHistory(desktop, now: () => now);
      addTearDown(history.dispose);
      await history.load();
      final visible = history.devices.skip(1).take(6).toList();
      desktop.probe = () async => desktop.checks.last == visible.first.address
          ? {'issue': 'rate_limited'}
          : {'online': true};
      final rounds = <List<String>>[];
      for (var i = 0; i < 10; i++) {
        desktop.checks.clear();
        history.refreshRecent(visible);
        await Future<void>.delayed(Duration.zero);
        rounds.add([...desktop.checks]);
        now = now.add(const Duration(seconds: 30));
      }
      expect(
        rounds.skip(4).expand((ids) => ids).toSet(),
        visible.map((device) => device.address).toSet(),
      );
      expect(rounds[3].first, visible[3].address);
      expect(history.lastProbe(visible.first)?.result, PresenceResult.limited);
      expect(history.presence(visible.last), isTrue);
    },
  );

  test(
    'two visible lists share a budget and back off only the limited origin',
    () async {
      final desktop = _Directory();
      var now = DateTime.utc(2026);
      final history = DeviceHistory(desktop, now: () => now);
      addTearDown(history.dispose);
      await history.load();
      final main = history.devices.skip(1).toList();
      desktop.probe = () async => {'issue': 'rate_limited'};
      await history.checkPresence(main.first);
      expect(history.presence(main.first), isNull);
      desktop.probe = () async => {'online': true};
      history.refreshRecent(main);
      await history.refresh();
      expect(desktop.checks, [
        main.first.address,
        history.devices.first.address,
      ]);
      now = now.add(const Duration(seconds: 30));
      desktop.checks.clear();
      history.refreshRecent(main.take(3));
      await history.refresh();
      expect(
        desktop.checks.where((id) => id != history.devices.first.address),
        hasLength(6),
      );
      expect(history.presenceDiagnostics()['deferred'], greaterThan(0));
      now = now.add(const Duration(seconds: 30));
      desktop.checks.clear();
      await history.refresh();
      expect(
        desktop.checks.where((id) => id != history.devices.first.address),
        hasLength(7),
      );
    },
  );

  test('a clock correction cannot extend a rate limit indefinitely', () async {
    final desktop = _Directory()..probe = () async => {'issue': 'rate_limited'};
    var now = DateTime.utc(2026);
    final history = DeviceHistory(
      desktop,
      now: () => now,
      includeInRefresh: (device) => device.origin == 'https://example.test',
    );
    addTearDown(history.dispose);
    await history.refresh();
    now = now.subtract(const Duration(hours: 2));
    await history.refresh();
    expect(desktop.checks, hasLength(1));
    now = now.add(const Duration(seconds: 30));
    desktop.probe = () async => {'online': true};
    await history.refresh();
    expect(desktop.checks, hasLength(7));
  });

  test('rate limits reduce requests across repeated rotations without starving the next device', () async {
    final desktop = _Directory()..probe = () async => {'issue': 'rate_limited'};
    var now = DateTime.utc(2026);
    final history = DeviceHistory(
      desktop,
      now: () => now,
      includeInRefresh: (device) => device.origin == 'https://example.test',
    );
    addTearDown(history.dispose);
    for (var i = 0; i < 4; i++) {
      await history.refresh();
      await history.refresh();
      expect(desktop.checks, hasLength(i + 1));
      now = now.add(const Duration(seconds: 30));
    }
    expect(desktop.checks.toSet(), hasLength(4));
    desktop.probe = () async => {'online': true};
    await history.refresh();
    expect(desktop.checks, hasLength(5));
  });

  for (final filter in [false, true]) {
    test(
      'rotates presence queries across 32 records with filtering=$filter',
      () async {
        final desktop = _Directory();
        var now = DateTime.utc(2026);
        final history = DeviceHistory(
          desktop,
          now: () => now,
          includeInRefresh: filter
              ? (d) =>
                    d.origin == 'https://example.test' &&
                    d.address != '100000001'
              : null,
        );
        addTearDown(history.dispose);
        for (var i = 1; i <= 3; i++) {
          await history.refresh();
          expect(desktop.checks, hasLength(12 * i));
          desktop.reverse = !desktop.reverse;
          now = now.add(const Duration(seconds: 30));
        }
        expect(desktop.checks.toSet(), hasLength(filter ? 30 : 32));
        if (filter) {
          expect(desktop.checks, isNot(contains('100000000')));
          expect(desktop.checks, isNot(contains('100000001')));
        }
      },
    );
  }
}
