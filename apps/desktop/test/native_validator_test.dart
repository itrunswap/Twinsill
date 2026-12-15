import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/target_validator.dart';
import 'package:twinsill_desktop/lan/local_clipboard_media.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';

void main() {
  const nativePath = String.fromEnvironment('NEXDESK_CORE_LIBRARY');

  if (nativePath.isNotEmpty && (Platform.isWindows || Platform.isMacOS)) {
    test('native clipboard bridge rejects stale reads and revoked writes without modifying the OS clipboard', () async {
      final port = LocalClipboardMedia.port;
      expect(port, isNotNull);
      final changed = throwsA(
        isA<CollaborationIssue>().having((e) => e.code, 'code', 'changed'),
      );
      // Zero is never a valid clipboard revision. Exercise worker isolate
      // marshaling and native symbol lookup without reading user data.
      await expectLater(port!.format(0), changed);
      await expectLater(port.readPng(0), changed);
      await expectLater(port.files(0), changed);
      await expectLater(
        port.writePng(0, Uint8List(4), (cancel) => cancel()),
        changed,
      );
    });
  }

  test(
    'loads the real Rust ABI and checks connection inputs',
    () {
      final validator = RustTargetValidator.tryLoad();
      expect(validator, isNotNull);
      expect(validator!.defaultLanPort, 53980);
      expect(validator.checkDeviceId('012345678'), isNull);
      expect(validator.checkDeviceId('１２３４５６７８９'), TargetIssue.deviceId);
      expect(validator.checkDeviceId('012345678\u0000'), TargetIssue.deviceId);
      expect(
        validator.checkDeviceId(List.filled(129, '1').join()),
        TargetIssue.text,
      );
      expect(validator.checkLan('[2001:db8::20]', '53980'), isNull);
      expect(validator.checkLan('', '53980'), TargetIssue.address);
      expect(validator.checkLan('127.0.0.1', '65536'), TargetIssue.port);
    },
    skip: nativePath.isEmpty
        ? 'Set NEXDESK_CORE_LIBRARY to the built library.'
        : false,
  );
}
