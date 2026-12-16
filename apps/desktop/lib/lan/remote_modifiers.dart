import 'package:flutter/foundation.dart';

// Destination HID codes, shared by the session menu and a short Caps Lock tap.
// In particular, do not remap this Control to Command on Windows.
const macInputSourceKeys = [0x000700e0, 0x0007002c];

/// On failure the caller must release the destination's partial chord.
bool sendRemoteChord(List<int> keys, bool Function(int, bool) send) =>
    keys.every((key) => send(key, true)) &&
    keys.reversed.every((key) => send(key, false));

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

enum WindowsModifierKey {
  ctrl('Ctrl', 0x000700e0),
  win('Windows / Super', 0x000700e3),
  alt('Alt', 0x000700e2);

  const WindowsModifierKey(this.label, this.usage);
  final String label;
  final int usage;
}

typedef RemoteKeyMapping = ({int ctrl, int meta, int alt, int backspace});

int remoteKeyUsage(int usage, String? remoteOs, RemoteKeyMapping? mapping) {
  if (mapping == null) return usage;
  final crossPlatform = switch (defaultTargetPlatform) {
    TargetPlatform.windows || TargetPlatform.linux => remoteOs == 'macOS',
    TargetPlatform.macOS => remoteOs == 'Windows' || remoteOs == 'Linux',
    _ => false,
  };
  if (!crossPlatform) return usage;
  if (usage == 0x0007002a) return mapping.backspace;
  final target = switch (usage) {
    0x000700e0 || 0x000700e4 => mapping.ctrl,
    0x000700e3 || 0x000700e7 => mapping.meta,
    0x000700e2 || 0x000700e6 => mapping.alt,
    _ => null,
  };
  return target == null ? usage : target | (usage & 0x4);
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
