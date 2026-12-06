import 'package:flutter/foundation.dart';

enum TransportEnginePreference {
  nativeUdp('native_udp', 'Native UDP'),
  webRtc('webrtc', 'WebRTC');

  const TransportEnginePreference(this.value, this.label);

  final String value, label;

  static bool get supportsNative => switch (defaultTargetPlatform) {
    TargetPlatform.windows || TargetPlatform.macOS => true,
    _ => false,
  };

  static TransportEnginePreference get platformDefault =>
      supportsNative ? nativeUdp : webRtc;

  static TransportEnginePreference? tryParse(Object? value) =>
      values.where((engine) => engine.value == value).firstOrNull;
}
