import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';

import '../connection/window_connection.dart';
import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/session_permissions.dart';
import '../connection/transport_engine.dart';
import '../settings/workspace_preferences.dart';

final class SessionWindowLaunch {
  const SessionWindowLaunch({
    required this.viewer,
    required this.address,
    required this.port,
    required this.origin,
    required this.settings,
    required this.saved,
    this.preferences = const WorkspacePreferences(),
    this.permissions,
    this.identity,
    this.preset = const SavedSessionPreset(),
    this.displayName,
    this.fromWall = false,
    this.controlPaused = false,
    this.syncClipboard = true,
    this.imeModeOverride,
    this.connectedAt,
    this.videoEnabled = true,
  });

  static const argument = '--nexdesk-session-window';
  static const deckArgument = '--nexdesk-session-deck';

  factory SessionWindowLaunch.decode(String argument) =>
      SessionWindowLaunch.fromJson(
        jsonDecode(argument) as Map<String, Object?>,
      );

  factory SessionWindowLaunch.fromJson(Map<String, Object?> data) {
    return SessionWindowLaunch(
      viewer: data['viewer'] as int,
      address: data['address'] as String,
      port: data['port'] as int,
      origin: data['origin'] as String?,
      settings: DesktopSettings.fromJson(
        data['settings'] as Map<String, Object?>,
      ),
      saved: data['saved'] == true,
      preferences: WorkspacePreferences.fromJson(data['preferences']),
      permissions: data['permissions'] == null
          ? null
          : DesktopPermissions.fromJson(data['permissions']),
      identity: data['identity'] as String?,
      preset: SavedSessionPreset.fromJson(data['preset']),
      displayName: data['display_name'] as String?,
      fromWall: data['from_wall'] == true,
      controlPaused: data['control_paused'] == true,
      syncClipboard: data['sync_clipboard'] != false,
      imeModeOverride: RemoteImeMode.tryParse(data['ime_override']),
      videoEnabled: data['video_enabled'] != false,
      connectedAt: switch (data['connected_at_ms']) {
        final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
        _ => null,
      },
    );
  }

  final int viewer, port;
  final String address;
  final String? origin;
  final DesktopSettings settings;
  final bool saved;
  final WorkspacePreferences preferences;
  final DesktopPermissions? permissions;
  final String? identity;
  final String? displayName;
  final bool fromWall, controlPaused;
  final bool syncClipboard;
  final RemoteImeMode? imeModeOverride;
  final bool videoEnabled;
  final SavedSessionPreset preset;
  final DateTime? connectedAt;

  TransportEnginePreference get transportEngine =>
      preferences.configuredTransportEngine ?? settings.transportEngine;

  String get deviceCode => origin == null
      ? LanTarget(address, port.toString()).endpoint
      : formatDeviceId(address);

  String get label => switch (displayName) {
    final name? when name.trim().isNotEmpty => formatDeviceId(name),
    _ => deviceCode,
  };

  String tabLabel(bool showDeviceCode) => showDeviceCode ? deviceCode : label;
  String get tabTooltip => label == deviceCode ? label : '$label · $deviceCode';

  String encode({int? dockDeadlineMs}) => jsonEncode({
    'dock_deadline_ms': ?dockDeadlineMs,
    'viewer': viewer,
    'address': address,
    'port': port,
    'origin': origin,
    'settings': settings
        .withLanListener(transportEngine: transportEngine)
        .toJson(),
    'saved': saved,
    'preferences': preferences
        .withTransportEngine(transportEngine)
        .forSession(),
    'permissions': permissions?.toJson(),
    'identity': identity,
    'preset': preset.toJson(),
    'display_name': displayName,
    'from_wall': fromWall,
    'control_paused': controlPaused,
    if (!syncClipboard) 'sync_clipboard': false,
    'ime_override': ?imeModeOverride?.name,
    if (!videoEnabled) 'video_enabled': false,
    'connected_at_ms': ?connectedAt?.millisecondsSinceEpoch,
  });
}

abstract final class SessionWindow {
  static const _channel = MethodChannel('dev.nexdesk/session_window');
  static final _themeChanges = StreamController<ThemeMode>.broadcast(
    sync: true,
  );
  static const deckTitleBarHeight = 38.0;

  static Stream<ThemeMode> get themeChanges => _themeChanges.stream;

  static Future<bool> updateThemeMode(ThemeMode mode) =>
      _operation('themeMode', mode.name);

  static void receiveThemeMode(String name) {
    if (ThemeMode.values.asNameMap()[name] case final mode?) {
      _themeChanges.add(mode);
    }
  }

  static Future<bool> open(
    SessionWindowLaunch launch,
    String title, {
    bool multiTab = true,
    int? inDeck,
  }) => _operation('open', {
    'id': launch.viewer,
    'title': title,
    'launch': launch.encode(),
    'multiTab': multiTab,
    'inDeck': ?inDeck,
  });

  static Future<bool> focus(int viewer) => _operation('focus', viewer);

  static Future<bool> requestClose(int viewer) =>
      _operation('requestClose', viewer);

  static Future<bool> close({
    int? returnViewer,
    bool controlPaused = false,
    bool syncClipboard = true,
    RemoteImeMode? imeModeOverride,
  }) => returnViewer == null
      ? _operation('close')
      : _dock('dock', [
          returnViewer,
          controlPaused,
          if (!syncClipboard || imeModeOverride != null) syncClipboard,
          ?imeModeOverride?.name,
        ]);
  static Future<bool> minimize() => _operation('minimize');
  static Future<bool> fitFrame(int width, int height) =>
      _operation('fitFrame', [width, height]);

  static Future<bool> deckReady() => _operation('deckReady');
  static Future<bool> updateTabLabels(bool showDeviceCode) =>
      _operation('tabShowDeviceCode', showDeviceCode);
  static Future<bool> updateSavePasswords(bool enabled) =>
      _operation('savePasswords', enabled);
  static Future<bool> updateImeSettings(WorkspacePreferences preferences) =>
      _operation('imeSettings', preferences.imeSettings);
  static Future<bool> tabClosed(int tab) => _operation('tabClosed', tab);
  static Future<bool> dockTab(
    int tab,
    int viewer,
    bool controlPaused, {
    bool syncClipboard = true,
    RemoteImeMode? imeModeOverride,
  }) => _dock('dockTab', [
    tab,
    viewer,
    controlPaused,
    if (!syncClipboard || imeModeOverride != null) syncClipboard,
    ?imeModeOverride?.name,
  ]);

  // The wall's cold-start deadline is 15 seconds. A missing acknowledgement
  // on the source channel must never be interpreted as a failed handoff:
  // read the result of this transfer without offering the viewer a second time.
  static Future<bool> _dock(String method, List<Object> offer) =>
      _operation(method, offer).timeout(
        const Duration(seconds: 18),
        onTimeout: () => _operation('dockStatus', offer),
      );

  static Future<String?> quickConnectTarget(
    int tab,
    Map<String, Object?> request,
  ) => sendConnectionRequest(_channel, 'quickConnect', [tab, request]);

  static Future<bool> quickConnect(int tab) => _operation('quickConnect', tab);

  static Future<Map<String, Object?>?> Function(Map<Object?, Object?>)?
  _displayHandler;

  /// Session engines send one preference at a time to the home engine.
  static Future<Map<String, Object?>?> displayPreferences([
    String? key,
    Object? value,
  ]) async {
    final change = <String, Object?>{
      'key': ?key,
      if (key != null) 'value': value,
    };
    if (_displayHandler case final handler?) return handler(change);
    try {
      return await _channel.invokeMapMethod<String, Object?>(
        'displayPreferences',
        change,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static void onClosed(
    void Function(int)? callback, {
    Future<bool> Function(int, int, bool, bool, RemoteImeMode?)? acceptDock,
    void Function(
      int window,
      int viewer,
      bool controlPaused,
      bool syncClipboard,
    )?
    onDocked,
    Future<Map<String, Object?>?> Function(Map<Object?, Object?>)?
    displayPreferences,
    Future<void> Function(int)? onQuickConnect,
    Future<String?> Function(int, Map<String, Object?>)? onQuickConnectTarget,
  }) {
    _displayHandler = displayPreferences;
    // Keep only recent handoff receipts, including the pending Future while
    // the destination is starting up. Queries never initiate a new handoff.
    final receipts = <int, (int, Future<bool>)>{};
    final pending = <int>{};
    _channel.setMethodCallHandler(
      callback == null
          ? null
          : (call) async {
              if (call.method == 'displayPreferences' &&
                  call.arguments is Map) {
                return displayPreferences?.call(call.arguments as Map);
              }
              if (call.method == 'closed' && call.arguments is int) {
                receipts.remove(call.arguments);
                callback(call.arguments as int);
              }
              if (call.method == 'acceptDock' || call.method == 'dockStatus') {
                if (acceptDock == null) return false;
                if (call.arguments case [
                  final int tab,
                  final int viewer,
                  final bool paused,
                  ...final options,
                ]) {
                  final ime = options.length == 2
                      ? RemoteImeMode.tryParse(options.last)
                      : null;
                  if (tab <= 0 ||
                      viewer <= 0 ||
                      options.length > 2 ||
                      options.isNotEmpty && options.first is! bool ||
                      options.length == 2 && ime == null) {
                    return false;
                  }
                  final prior = receipts[tab];
                  if (call.method == 'dockStatus') {
                    if (prior == null || prior.$1 != viewer) return false;
                    return prior.$2;
                  }
                  if (!pending.add(tab)) return false;
                  final result = acceptDock(
                    tab,
                    viewer,
                    paused,
                    options.firstOrNull != false,
                    ime,
                  ).whenComplete(() => pending.remove(tab));
                  receipts.remove(tab);
                  receipts[tab] = (viewer, result);
                  if (receipts.length > 64) {
                    final completed = receipts.keys.where(
                      (id) => !pending.contains(id),
                    );
                    if (completed.isNotEmpty) receipts.remove(completed.first);
                  }
                  return result;
                }
                return false;
              }
              if ((call.method, call.arguments) case (
                'docked',
                [
                  final int window,
                  final int viewer,
                  final bool controlPaused,
                  ...final options,
                ],
              )) {
                onDocked?.call(
                  window,
                  viewer,
                  controlPaused,
                  options.isEmpty || options.first == true,
                );
              }
              if ((call.method, call.arguments) case (
                'quickConnect',
                [final int tab, final Map request],
              )) {
                if (onQuickConnectTarget == null) return false;
                return onQuickConnectTarget(
                  tab,
                  request.cast<String, Object?>(),
                );
              }
              if ((call.method, call.arguments) case (
                'quickConnect',
                final int tab,
              )) {
                await onQuickConnect?.call(tab);
                return true;
              }
            },
    );
  }

  static void onDeckEvents({
    ConnectionPrompt? prompt,
    void Function(SessionWindowLaunch)? addTab,
    void Function(int)? selectTab,
    Future<void> Function(int)? requestCloseTab,
    Future<void> Function()? requestCloseWindow,
    void Function(bool)? onFullscreenChanged,
    void Function(bool)? onTabLabelsChanged,
    void Function(bool)? onSavePasswords,
    void Function(WorkspacePreferences)? onImeSettings,
  }) {
    _channel.setMethodCallHandler(
      addTab == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case ('connectionPrompt', final Map data):
                  return dispatchConnectionPrompt(prompt, data);
                case ('addTab', final String launch):
                  addTab(SessionWindowLaunch.decode(launch));
                case ('selectTab', final int id):
                  selectTab?.call(id);
                case ('requestCloseTab', final int id):
                  await requestCloseTab?.call(id);
                case ('requestCloseWindow', _):
                  await requestCloseWindow?.call();
                case ('fullscreenChanged', final bool enabled):
                  onFullscreenChanged?.call(enabled);
                case ('tabShowDeviceCode', final bool enabled):
                  onTabLabelsChanged?.call(enabled);
                case ('savePasswords', final bool enabled):
                  onSavePasswords?.call(enabled);
                case ('imeSettings', final Map settings):
                  onImeSettings?.call(
                    WorkspacePreferences.fromImeSettings(settings),
                  );
                case ('themeMode', final String mode):
                  receiveThemeMode(mode);
              }
            },
    );
  }

  static void onCloseRequested(
    Future<void> Function()? callback, {
    ConnectionPrompt? prompt,
    void Function(bool)? onSavePasswords,
    void Function(bool)? onFullscreenChanged,
    void Function(WorkspacePreferences)? onImeSettings,
  }) {
    _channel.setMethodCallHandler(
      callback == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case ('connectionPrompt', final Map data):
                  return dispatchConnectionPrompt(prompt, data);
                case ('requestClose', _):
                  await callback();
                case ('savePasswords', final bool enabled):
                  onSavePasswords?.call(enabled);
                case ('imeSettings', final Map settings):
                  onImeSettings?.call(
                    WorkspacePreferences.fromImeSettings(settings),
                  );
                case ('fullscreenChanged', final bool enabled):
                  onFullscreenChanged?.call(enabled);
                case ('themeMode', final String mode):
                  receiveThemeMode(mode);
              }
            },
    );
  }

  static Future<bool> _operation(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<bool>(method, arguments) == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
