import 'package:flutter/foundation.dart';

enum TransportEnginePreference {
  automatic('auto', '自动（推荐）'),
  nativeUdp('native_udp', '仅 Native UDP'),
  webRtc('webrtc', '仅 WebRTC');

  const TransportEnginePreference(this.value, this.label);

  final String value, label;

  static bool get supportsNative => switch (defaultTargetPlatform) {
    TargetPlatform.windows || TargetPlatform.macOS => true,
    _ => false,
  };

  static TransportEnginePreference get platformDefault =>
      supportsNative ? nativeUdp : webRtc;

  // Automatic is a UI policy. Desktop settings and launched sessions have
  // always carried a concrete engine and remain readable by older clients.
  TransportEnginePreference get concrete =>
      this == automatic ? platformDefault : this;

  static TransportEnginePreference? tryParse(Object? value) =>
      values.where((engine) => engine.value == value).firstOrNull;
}
