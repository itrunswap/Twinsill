import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';

import '../connection/transport_engine.dart';
import '../connection/video_quality.dart';
import '../lan/native_desktop.dart';
import '../lan/remote_modifiers.dart';

enum SessionShortcut {
  fullscreen('切换全屏 / 窗口模式', LogicalKeyboardKey.keyF),
  wall('返回屏幕墙', LogicalKeyboardKey.keyW),
  windowsSecurity('向远端发送 Ctrl + Alt + Del', LogicalKeyboardKey.end),
  synchronize('切换群控同步开关', LogicalKeyboardKey.keyS),
  nextDisplay('快速切换远端显示器', LogicalKeyboardKey.keyM);

  const SessionShortcut(this.label, this.defaultKey);
  final String label;
  final LogicalKeyboardKey defaultKey;

  SessionHotkey get defaultBinding => SessionHotkey(defaultKey.keyId, 3);
}

final class SessionHotkey {
  const SessionHotkey(this.key, this.modifiers);

  final int key, modifiers;

  static int activeModifiers() {
    final keyboard = HardwareKeyboard.instance;
    return (keyboard.isControlPressed ? 1 : 0) |
        (keyboard.isAltPressed ? 2 : 0) |
        (keyboard.isShiftPressed ? 4 : 0) |
        (keyboard.isMetaPressed ? 8 : 0);
  }

  LogicalKeyboardKey get logicalKey => LogicalKeyboardKey(key);

  @override
  bool operator ==(Object other) =>
      other is SessionHotkey &&
      other.key == key &&
      other.modifiers == modifiers;

  @override
  int get hashCode => Object.hash(key, modifiers);

  String get label => [
    if (modifiers & 1 != 0) 'Ctrl',
    if (modifiers & 2 != 0)
      defaultTargetPlatform == TargetPlatform.macOS ? 'Option' : 'Alt',
    if (modifiers & 4 != 0) 'Shift',
    if (modifiers & 8 != 0)
      defaultTargetPlatform == TargetPlatform.macOS ? 'Command' : 'Meta',
    logicalKey == LogicalKeyboardKey.space
        ? 'Space'
        : logicalKey.keyLabel.toUpperCase(),
  ].join(' + ');

  Map<String, int> toJson() => {'key': key, 'modifiers': modifiers};
}

enum DeviceCoverStyle {
  soft,
  slate;

  static DeviceCoverStyle? tryParse(Object? value) => switch (value) {
    'soft' => soft,
    'slate' => slate,
    _ => null,
  };
}

enum AssistLayout {
  stacked,
  split;

  static AssistLayout? tryParse(Object? value) => switch (value) {
    'stacked' => stacked,
    'split' => split,
    _ => null,
  };
}

enum DevicesLayout {
  split,
  list;

  static DevicesLayout? tryParse(Object? value) => switch (value) {
    'split' => split,
    'list' => list,
    _ => null,
  };
}

enum RemoteImeMode {
  remote,
  local;

  static RemoteImeMode? tryParse(Object? value) => switch (value) {
    'remote' => remote,
    'local' => local,
    _ => null,
  };
}

enum SessionWindowChrome {
  floating('floating'),
  topBar('top_bar');

  const SessionWindowChrome(this.value);
  final String value;

  static SessionWindowChrome? tryParse(Object? value) => switch (value) {
    'floating' => floating,
    'top_bar' => topBar,
    _ => null,
  };
}

final class WorkspacePreferences {
  const WorkspacePreferences([this._values = const {}]) : _partial = false;

  // Older engines only broadcast the two IME settings. Preserve all absent
  // fields in those updates, but allow a complete reset from the settings UI.
  WorkspacePreferences.fromImeSettings(Map values)
    : _values = values.cast<String, Object?>(),
      _partial = true;

  factory WorkspacePreferences.fromJson(Object? value) {
    if (value is! Map) return const WorkspacePreferences();
    return WorkspacePreferences(
      Map<String, Object?>.of(value.cast<String, Object?>())
        ..remove('theme_preset'),
    );
  }

  final Map<String, Object?> _values;
  final bool _partial;

  T? get<T>(String key) {
    final value = _values[key];
    return value is T ? value : null;
  }

  bool enabled(String key, {bool defaultValue = false}) =>
      get<bool>(key) ?? defaultValue;

  int get wheelSpeed => get<int>('wheel_speed') ?? 100;
  bool get forwardShortcuts => enabled('forward_shortcuts', defaultValue: true);
  bool get rememberPresets => enabled('remember_presets', defaultValue: true);
  bool get savePasswords => enabled('save_passwords', defaultValue: true);
  static const deviceCoverStyleKey = 'device_cover_style';
  static const assistLayoutKey = 'assist_layout';
  static const devicesLayoutKey = 'devices_layout';
  static const autoVirtualDisplayKey = 'auto_virtual_display';
  static const lockRemoteOnDisconnectKey = 'lock_remote_on_disconnect';
  static const preventSleepKey = 'prevent_sleep';
  static const autoOpenDownloadDirKey = 'auto_open_download_dir';
  static const hostFileTransferNoticeKey = 'show_host_file_transfer_notice';
  static const hardwareDecodeKey = 'hardware_decode';
  static const scaleCursorKey = 'scale_cursor';
  static const multiTabWindowKey = 'multi_tab_window';
  static const tabShowDeviceCodeKey = 'tab_show_device_code';
  static const mapModifiersKey = 'map_modifiers';
  static const remoteImeModeKey = 'remote_ime_mode';
  static const unicodeInputKey = 'unicode_input';
  static const macCtrlKey = 'mac_ctrl_key';
  static const macMetaKey = 'mac_meta_key';
  static const macAltKey = 'mac_alt_key';
  static const mapWindowsModifiersKey = 'map_windows_modifiers';
  static const windowsCommandKey = 'windows_command_key';
  static const windowsControlKey = 'windows_control_key';
  static const windowsOptionKey = 'windows_option_key';
  static const windowsBackspaceKey = 'windows_backspace_key';
  static const maxIgnoredShortcuts = 32;
  static const keepScreenAwakeKey = 'keep_screen_awake_when_controlled';
  bool get autoVirtualDisplay => enabled(autoVirtualDisplayKey);
  bool get lockRemoteOnDisconnect => enabled(lockRemoteOnDisconnectKey);
  bool get preventSleep => enabled(preventSleepKey);
  bool get autoOpenDownloadDir => enabled(autoOpenDownloadDirKey);
  bool get showHostFileTransferNotice =>
      enabled(hostFileTransferNoticeKey, defaultValue: true);
  bool get hardwareDecode => enabled(hardwareDecodeKey, defaultValue: true);
  bool get scaleCursor => enabled(scaleCursorKey, defaultValue: true);
  bool get multiTabWindow => enabled(multiTabWindowKey, defaultValue: true);
  bool get tabShowDeviceCode => enabled(tabShowDeviceCodeKey);
  bool get mapModifiers => enabled(mapModifiersKey, defaultValue: true);
  bool get mapWindowsModifiers =>
      enabled(mapWindowsModifiersKey, defaultValue: true);
  bool get unicodeInput => enabled(unicodeInputKey, defaultValue: true);
  // A missing preference defers to the actual negotiated clipboard grant.
  bool get syncClipboard => enabled('clipboard', defaultValue: true);
  DeviceCoverStyle get deviceCoverStyle =>
      DeviceCoverStyle.tryParse(_values[deviceCoverStyleKey]) ??
      DeviceCoverStyle.soft;
  AssistLayout get assistLayout =>
      AssistLayout.tryParse(_values[assistLayoutKey]) ?? AssistLayout.stacked;
  DevicesLayout get devicesLayout =>
      DevicesLayout.tryParse(_values[devicesLayoutKey]) ?? DevicesLayout.split;
  RemoteImeMode get remoteImeMode =>
      RemoteImeMode.tryParse(_values[remoteImeModeKey]) ?? RemoteImeMode.remote;

  Map<String, Object> get _keyboardOptions => {
    remoteImeModeKey: remoteImeMode.name,
    unicodeInputKey: unicodeInput,
    'clipboard': syncClipboard,
    'forward_shortcuts': forwardShortcuts,
    mapModifiersKey: mapModifiers,
    macCtrlKey: macModifierKeys.ctrl.name,
    macMetaKey: macModifierKeys.meta.name,
    macAltKey: macModifierKeys.alt.name,
    mapWindowsModifiersKey: mapWindowsModifiers,
    windowsCommandKey: windowsModifierKeys.command.name,
    windowsControlKey: windowsModifierKeys.control.name,
    windowsOptionKey: windowsModifierKeys.option.name,
    windowsBackspaceKey: windowsModifierKeys.backspace,
  };

  bool sameKeyboardSettings(WorkspacePreferences other) =>
      mapEquals(_keyboardOptions, other._keyboardOptions) &&
      listEquals(ignoredShortcuts, other.ignoredShortcuts) &&
      SessionShortcut.values.every(
        (action) => shortcut(action) == other.shortcut(action),
      );

  Map<String, Object> get imeSettings => {
    ..._keyboardOptions,
    'shortcuts': [
      for (final action in SessionShortcut.values) shortcut(action).toJson(),
    ],
    'ignored_shortcuts': [
      for (final binding in ignoredShortcuts) binding.toJson(),
    ],
  };

  WorkspacePreferences withImeSettings(WorkspacePreferences input) =>
      WorkspacePreferences({
        ..._values,
        for (final entry in input.imeSettings.entries)
          if (!input._partial || input._values.containsKey(entry.key))
            entry.key: entry.value,
      });
  bool get keepScreenAwakeWhenControlled =>
      enabled(keepScreenAwakeKey, defaultValue: true);
  MacModifierKey _macKey(String key, MacModifierKey fallback) =>
      MacModifierKey.values
          .where((item) => item.name == get<String>(key))
          .firstOrNull ??
      fallback;

  MacModifierMapping get macModifierKeys => (
    ctrl: _macKey(macCtrlKey, MacModifierKey.command),
    meta: _macKey(macMetaKey, MacModifierKey.control),
    alt: _macKey(macAltKey, MacModifierKey.option),
  );
  WindowsModifierKey _windowsKey(String key, WindowsModifierKey fallback) =>
      WindowsModifierKey.values
          .where((item) => item.name == get<String>(key))
          .firstOrNull ??
      fallback;

  ({
    WindowsModifierKey command,
    WindowsModifierKey control,
    WindowsModifierKey option,
    String backspace,
  })
  get windowsModifierKeys => (
    command: _windowsKey(windowsCommandKey, WindowsModifierKey.ctrl),
    control: _windowsKey(windowsControlKey, WindowsModifierKey.win),
    option: _windowsKey(windowsOptionKey, WindowsModifierKey.alt),
    backspace: _values[windowsBackspaceKey] == 'delete'
        ? 'delete'
        : 'backspace',
  );

  RemoteKeyMapping? get modifierMapping {
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      if (!mapWindowsModifiers) return null;
      final keys = windowsModifierKeys;
      return (
        ctrl: keys.control.usage,
        meta: keys.command.usage,
        alt: keys.option.usage,
        backspace: keys.backspace == 'delete' ? 0x0007004c : 0x0007002a,
      );
    }
    if (!mapModifiers) return null;
    final keys = macModifierKeys;
    return (
      ctrl: keys.ctrl.usage,
      meta: keys.meta.usage,
      alt: keys.alt.usage,
      backspace: 0x0007002a,
    );
  }

  bool get supportsWebRtc => enabled('supports_webrtc', defaultValue: true);
  bool get supportsAutomatic =>
      TransportEnginePreference.supportsNative &&
      supportsWebRtc &&
      (_values.containsKey('transport_auto') ||
          !_values.containsKey('transport_engine'));

  bool get _automaticTransport => enabled(
    'transport_auto',
    defaultValue: !_values.containsKey('transport_engine'),
  );

  TransportEnginePreference? get configuredTransportEngine =>
      _automaticTransport
      ? null
      : TransportEnginePreference.tryParse(get<String>('transport_engine'));
  TransportEnginePreference get transportEngine =>
      configuredTransportEngine ?? TransportEnginePreference.platformDefault;

  TransportEnginePreference get transportPolicy =>
      _automaticTransport && supportsAutomatic
      ? TransportEnginePreference.automatic
      : transportEngine;
  static const sessionWindowChromeKey = 'session_window_chrome';
  SessionWindowChrome get sessionWindowChrome =>
      SessionWindowChrome.tryParse(_values[sessionWindowChromeKey]) ??
      SessionWindowChrome.floating;

  ThemeMode get themeMode => switch (get<String>('theme_mode')) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  WorkspacePreferences withValue(String key, Object? value) =>
      WorkspacePreferences({
        ..._values,
        key: value,
        if (key == 'quality' && value != get<int>('quality')) 'bandwidth': 0,
        if ((key == 'fps' && value == 0) ||
            (key == 'fixed_fps' && get<int>('fps') == 0))
          'fixed_fps': false,
      });

  WorkspacePreferences withThemeMode(ThemeMode mode) =>
      withValue('theme_mode', mode.name);

  WorkspacePreferences withTransportEngine(TransportEnginePreference engine) =>
      WorkspacePreferences({
        ..._values,
        'transport_engine': engine.concrete.value,
        if (supportsAutomatic || _values.containsKey('transport_auto'))
          'transport_auto': engine == TransportEnginePreference.automatic,
      });

  Map<String, Object?> toJson() =>
      {
          ..._values,
          'theme_mode': themeMode.name,
          deviceCoverStyleKey: deviceCoverStyle.name,
          assistLayoutKey: assistLayout.name,
          devicesLayoutKey: devicesLayout.name,
          'transport_engine': transportEngine.concrete.value,
          if (supportsAutomatic || _values.containsKey('transport_auto'))
            'transport_auto': _automaticTransport,
          sessionWindowChromeKey: sessionWindowChrome.value,
          remoteImeModeKey: remoteImeMode.name,
        }
        ..remove('theme_preset')
        ..remove('supports_webrtc')
        ..removeWhere(
          (key, value) =>
              (key == preventSleepKey ||
                  key == autoOpenDownloadDirKey ||
                  key == autoVirtualDisplayKey) &&
              value != true,
        );
  Map<String, Object?> forSession() => toJson()..remove('proxy');

  SessionHotkey shortcut(SessionShortcut action) {
    final bindings = get<List>('shortcuts');
    final binding = bindings != null && bindings.length > action.index
        ? bindings[action.index]
        : null;
    if (binding is Map &&
        binding['key'] is int &&
        binding['modifiers'] is int) {
      return SessionHotkey(binding['key'] as int, binding['modifiers'] as int);
    }
    return action.defaultBinding;
  }

  WorkspacePreferences withShortcut(
    SessionShortcut action,
    SessionHotkey binding,
  ) {
    return withValue('shortcuts', [
      for (final existing in SessionShortcut.values)
        (existing == action ? binding : shortcut(existing)).toJson(),
    ]);
  }

  List<SessionHotkey> get ignoredShortcuts {
    final bindings = <SessionHotkey>{};
    for (final data in get<List>('ignored_shortcuts') ?? const []) {
      if (data case {'key': final int key, 'modifiers': final int mods}
          when key > 0 && mods >= 1 && mods <= 15) {
        bindings.add(SessionHotkey(key, mods));
        if (bindings.length == maxIgnoredShortcuts) break;
      }
    }
    return bindings.toList(growable: false);
  }

  bool ignoresShortcut(LogicalKeyboardKey key, int modifiers) =>
      ignoredShortcuts.contains(SessionHotkey(key.keyId, modifiers));

  WorkspacePreferences withIgnoredShortcuts(Iterable<SessionHotkey> bindings) =>
      withValue('ignored_shortcuts', [
        for (final item in bindings.toSet().take(maxIgnoredShortcuts))
          item.toJson(),
      ]);

  VideoQuality videoQuality() {
    final selection = get<int>('quality') ?? 0;
    final preset =
        selection >= 0 && selection < SessionQualityPreset.values.length
        ? SessionQualityPreset.values[selection]
        : SessionQualityPreset.automatic;
    final limit = get<int>('bandwidth');
    final base = preset.at(
      get<int>('fps') ?? 30,
      fixedFps: enabled('fixed_fps'),
      lowLatency: enabled('low_latency'),
      chroma444: get<bool>('chroma_444'),
    );
    return limit != null && limit > 0 ? base.withMaxMbps(limit) : base;
  }
}

final class SavedSessionPreset {
  const SavedSessionPreset({
    this.fullscreen,
    this.scale,
    this.zoomPercent,
    this.liftShadows,
    this.quality,
    this.volume,
  });

  factory SavedSessionPreset.fromJson(Object? value) {
    if (value is! Map) return const SavedSessionPreset();
    final quality = value['quality'];
    return SavedSessionPreset(
      fullscreen: value['fullscreen'] as bool?,
      scale: value['scale'] as int?,
      zoomPercent: value['zoom_percent'] as int?,
      liftShadows: value['lift_shadows'] as bool?,
      quality: quality is Map
          ? VideoQuality.fromPreference(quality.cast<String, Object?>())
          : null,
      volume: value['volume'] as int?,
    );
  }

  final bool? fullscreen, liftShadows;
  final int? scale, volume, zoomPercent;
  final VideoQuality? quality;

  Map<String, Object?> toJson() => {
    'fullscreen': fullscreen,
    'scale': scale,
    if (zoomPercent != null) 'zoom_percent': zoomPercent,
    'lift_shadows': liftShadows,
    'quality': quality?.toPreference(),
    'volume': volume,
  };

  static Future<SavedSessionPreset> load(
    NativeDesktop native,
    String? origin,
    String? identity,
  ) async {
    if (identity == null) return const SavedSessionPreset();
    return SavedSessionPreset.fromJson(
      await native.local({
        'operation': 'session_preset',
        'mode': origin == null ? 'lan' : 'id',
        'identity': identity,
      }),
    );
  }

  Future<void> save(NativeDesktop native, String? origin, String identity) =>
      native.local({
        'operation': 'save_session_preset',
        'mode': origin == null ? 'lan' : 'id',
        'identity': identity,
        'preset': toJson(),
      });
}
