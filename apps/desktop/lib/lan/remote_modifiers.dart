import 'package:flutter/foundation.dart';

enum MacModifierKey {
  command('Command (⌘)', 0x000700e3),
  control('Control (⌃)', 0x000700e0),
  option('Option (⌥)', 0x000700e2);

  const MacModifierKey(this.label, this.usage);

  final String label;
  final int usage;
}

typedef MacModifierMapping = ({
  MacModifierKey ctrl,
  MacModifierKey meta,
  MacModifierKey alt,
});

int remoteKeyUsage(int usage, String? remoteOs, MacModifierMapping? mapping) {
  if (mapping == null ||
      remoteOs != 'macOS' ||
      defaultTargetPlatform == TargetPlatform.macOS) {
    return usage;
  }
  final target = switch (usage) {
    0x000700e0 || 0x000700e4 => mapping.ctrl,
    0x000700e3 || 0x000700e7 => mapping.meta,
    0x000700e2 || 0x000700e6 => mapping.alt,
    _ => null,
  };
  return target == null ? usage : target.usage | (usage & 0x4);
}

bool sendMappedKey<K>(
  Map<K, int> pressed,
  K physical,
  int mappedUsage, {
  required bool down,
  required bool Function(int usage) send,
}) {
  if (!down) {
    final usage = pressed.remove(physical);
    // Two local modifiers may map to the same remote key.
    return usage == null || pressed.containsValue(usage) || send(usage);
  }
  if (pressed[physical] case final usage?) return send(usage);
  if (!pressed.containsValue(mappedUsage) && !send(mappedUsage)) return false;
  pressed[physical] = mappedUsage;
  return true;
}
