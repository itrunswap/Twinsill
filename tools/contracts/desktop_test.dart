import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/host_controller.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/transfer/transfer_center.dart';

class _Desktop extends Fake implements NativeDesktop {}

void main() {
  final samples = jsonDecode(
    File('../../tools/contracts/protocol.json').readAsStringSync(),
  ) as Map;

  test('desktop reads the native privacy and display rate reasons', () {
    final info = DesktopInfo.fromJson({'desktop': samples['desktop']});
    expect(info.privacyCapabilities, 0);
    expect(
      info.privacyScreenReason,
      PrivacyAvailabilityReason.captureUnfiltered,
    );
    expect(info.localMuteReason, PrivacyAvailabilityReason.deniedByHost);
    expect(info.displayRate, (
      requested: 120,
      effective: 60,
      capReason: DisplayRateCapReason.monitorRefresh,
    ));
  });

  test('desktop grants and actions implement their public subset', () {
    // Shell sessions, shutdown and heartbeat use separate native APIs.
    final bits = Map<String, int>.from(samples['capabilities'] as Map)
      ..remove('shell');
    final actions = Map<String, int>.from(samples['actions'] as Map)
      ..remove('unspecified')
      ..remove('heartbeat')
      ..remove('close');
    expect({
      for (final c in CollaborationCapability.values) c.name: c.bit,
    }, bits);
    expect({for (final a in DesktopAction.values) a.name: a.code}, actions);
    final drop = bits['fileDrop']!;
    expect(isFileDelivery(drop), isTrue);
    expect(isFileDelivery(drop | bits['fileRead']!), isFalse);
    expect(canReadFiles(drop), isFalse);
    expect(canWriteFiles(drop), isFalse);
  });

  test('real task snapshots distinguish pending and terminal phases', () {
    final terminal = (samples['terminal'] as List).cast<String>();
    final phases = [...terminal, ...(samples['active'] as List).cast<String>()];
    final center = TransferCenter.withTransport(
      (_, _) async => const {},
      (_) => {
        'tasks': [
          for (final (index, phase) in phases.indexed)
            {'id': index + 1, 'phase': phase},
        ],
      },
    );
    addTearDown(center.dispose);
    center.setSessions(center, [(viewer: 1, label: 'fixture')]);
    expect(center.tasks, hasLength(phases.length));
    for (final task in center.tasks) {
      expect(task.terminal, terminal.contains(task.phase), reason: task.phase);
    }
  });

  test('directory replies only prompt for actionable key requests', () {
    final host = HostController.withReceiver(
      _Desktop(),
      platform: 'windows',
      startReceiver: () => throw StateError('no process'),
    );
    addTearDown(host.dispose);
    for (final status in [
      ...(samples['registration'] as Map).values.cast<String>(),
      ...(samples['localStatuses'] as List).cast<String>(),
      'unknown_future_status',
    ]) {
      host.directoryStatus = status;
      expect(
        host.needsEnrollment,
        (samples['prompts'] as List).contains(status),
        reason: status,
      );
      if (!const {
        'online',
        'enrollment_required',
        'unknown_future_status',
      }.contains(status)) {
        expect(host.registrationIssue, isNotNull, reason: status);
      }
    }
  });
}
