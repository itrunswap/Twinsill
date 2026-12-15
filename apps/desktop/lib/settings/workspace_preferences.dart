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

  String get label => [
    if (modifiers & 1 != 0) 'Ctrl',
    if (modifiers & 2 != 0) 'Alt',
    if (modifiers & 4 != 0) 'Shift',
    if (modifiers & 8 != 0) 'Meta',
    logicalKey.keyLabel.toUpperCase(),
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
  const WorkspacePreferences([this._values = const {}]);

  factory WorkspacePreferences.fromJson(Object? value) {
    if (value is! Map) return const WorkspacePreferences();
    return WorkspacePreferences(
      Map<String, Object?>.of(value.cast<String, Object?>())
        ..remove('theme_preset'),
    );
  }

  final Map<String, Object?> _values;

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
  static const keepScreenAwakeKey = 'keep_screen_awake_when_controlled';
  bool get lockRemoteOnDisconnect => enabled(lockRemoteOnDisconnectKey);
  bool get preventSleep => enabled(preventSleepKey);
  bool get autoOpenDownloadDir => enabled(autoOpenDownloadDirKey);
  bool get showHostFileTransferNotice =>
      enabled(hostFileTransferNoticeKey, defaultValue: true);
  bool get hardwareDecode => enabled(hardwareDecodeKey, defaultValue: true);
  bool get scaleCursor => enabled(scaleCursorKey, defaultValue: true);
  bool get multiTabWindow => enabled(multiTabWindowKey, defaultValue: true);
  bool get tabShowDeviceCode => enabled(tabShowDeviceCodeKey);
  bool get mapModifiers => enabled(mapModifiersKey);
  bool get unicodeInput => enabled(unicodeInputKey, defaultValue: true);
  DeviceCoverStyle get deviceCoverStyle =>
      DeviceCoverStyle.tryParse(_values[deviceCoverStyleKey]) ??
      DeviceCoverStyle.soft;
  AssistLayout get assistLayout =>
      AssistLayout.tryParse(_values[assistLayoutKey]) ?? AssistLayout.stacked;
  DevicesLayout get devicesLayout =>
      DevicesLayout.tryParse(_values[devicesLayoutKey]) ?? DevicesLayout.split;
  RemoteImeMode get remoteImeMode =>
      RemoteImeMode.tryParse(_values[remoteImeModeKey]) ?? RemoteImeMode.remote;

  Map<String, Object> get imeSettings => {
    remoteImeModeKey: remoteImeMode.name,
    unicodeInputKey: unicodeInput,
  };
  WorkspacePreferences withImeSettings(WorkspacePreferences input) =>
      WorkspacePreferences({..._values, ...input.imeSettings});
  bool get keepScreenAwakeWhenControlled => enabled(keepScreenAwakeKey);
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
  TransportEnginePreference? get configuredTransportEngine =>
      TransportEnginePreference.tryParse(get<String>('transport_engine'));
  TransportEnginePreference get transportEngine =>
      configuredTransportEngine ?? TransportEnginePreference.platformDefault;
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
      WorkspacePreferences({..._values, key: value});

  WorkspacePreferences withThemeMode(ThemeMode mode) =>
      withValue('theme_mode', mode.name);

  WorkspacePreferences withTransportEngine(TransportEnginePreference engine) =>
      withValue('transport_engine', engine.value);

  Map<String, Object?> toJson() =>
      {
          ..._values,
          'theme_mode': themeMode.name,
          deviceCoverStyleKey: deviceCoverStyle.name,
          assistLayoutKey: assistLayout.name,
          devicesLayoutKey: devicesLayout.name,
          'transport_engine': transportEngine.value,
          sessionWindowChromeKey: sessionWindowChrome.value,
          remoteImeModeKey: remoteImeMode.name,
        }
        ..remove('theme_preset')
        ..removeWhere(
          (key, value) =>
              (key == preventSleepKey || key == autoOpenDownloadDirKey) &&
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
          ? VideoQuality.fromJson(quality.cast<String, Object?>())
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
    'quality': quality?.toJson(),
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
