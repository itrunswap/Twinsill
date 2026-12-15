import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/devices/device_history.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';

class _Directory extends Fake implements NativeDesktop {
  @override
  bool get supportsDirectory => true;
  final checks = <String>[];
  bool reverse = false;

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
        return {'online': true};
    }
    return null;
  }
}

void main() {
  for (final filter in [false, true]) {
    test(
      'rotates presence queries across 32 records with filtering=$filter',
      () async {
        final desktop = _Directory();
        final history = DeviceHistory(
          desktop,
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
