import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';

import '../connection/window_connection.dart';
import '../connection/desktop_settings.dart';
import '../connection/device_id.dart';
import '../connection/session_permissions.dart';
import '../connection/transport_engine.dart';
import '../connection/video_quality.dart';
import '../session/virtual_display.dart';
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
    this.virtualStartup,
    this.sourceGeneration,
    this.connectionAttempt,
    this.tabEpoch,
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
      virtualStartup: VirtualStartup.values
          .asNameMap()[data['virtual_startup']],
      sourceGeneration: data['source_generation'] as int?,
      connectionAttempt: data['connection_attempt'] as int?,
      tabEpoch: data['tab_epoch'] as int?,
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
  final VirtualStartup? virtualStartup;
  final int? sourceGeneration, connectionAttempt;
  final int? tabEpoch;

  // Keep tab identity, never carry timing, display or connection generations
  // from a different native viewer into a handoff.
  SessionWindowLaunch reconnected(int id, {int? epoch}) => SessionWindowLaunch(
    viewer: id,
    address: address,
    port: port,
    origin: origin,
    settings: settings,
    saved: saved,
    preferences: preferences,
    permissions: permissions,
    identity: identity,
    preset: preset,
    displayName: displayName,
    controlPaused: controlPaused,
    syncClipboard: syncClipboard,
    imeModeOverride: imeModeOverride,
    tabEpoch: epoch ?? tabEpoch,
    videoEnabled: videoEnabled,
  );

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

  String encode({bool inDeck = false, int? tabEpoch}) => jsonEncode({
    if (inDeck) 'in_deck': true,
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
    'virtual_startup': ?virtualStartup?.name,
    'source_generation': ?sourceGeneration,
    'connection_attempt': ?connectionAttempt,
    'tab_epoch': ?(tabEpoch ?? this.tabEpoch),
    'connected_at_ms': ?connectedAt?.millisecondsSinceEpoch,
  });
}

/// The last state of one tab, sent with the native close notification. The
/// same viewer can open several successive tabs within one connection.
final class SessionTabReturn {
  const SessionTabReturn(
    this.viewer, {
    this.tabEpoch,
    this.connectionAttempt,
    this.controlPaused = true,
    this.preferredQuality,
  });

  final int viewer;
  final int? tabEpoch, connectionAttempt;
  final bool controlPaused;
  final VideoQuality? preferredQuality;

  Object encode() => tabEpoch == null
      ? viewer
      : [
          viewer,
          {
            'tab_epoch': tabEpoch,
            'connection_attempt': ?connectionAttempt,
            'control_paused': controlPaused,
            'quality': ?preferredQuality?.toPreference(),
          },
        ];

  static SessionTabReturn? decode(Object? data) {
    // A runner can also close an engine without a final Dart snapshot.
    if (data is int) return SessionTabReturn(data);
    if (data case [final int viewer, final Map state]) {
      final epoch = state['tab_epoch'];
      if (epoch is! int) return SessionTabReturn(viewer);
      if (state case {
        'connection_attempt': final int attempt,
        'control_paused': final bool paused,
      }) {
        return SessionTabReturn(
          viewer,
          tabEpoch: epoch,
          connectionAttempt: attempt,
          controlPaused: paused,
          preferredQuality: _quality(state['quality']),
        );
      }
      return SessionTabReturn(viewer, tabEpoch: epoch);
    }
    return null;
  }

  static VideoQuality? _quality(Object? value) {
    if (value is! Map) return null;
    try {
      final quality = VideoQuality.fromPreference(
        value.cast<String, Object?>(),
      );
      // Persistence accepts legacy defaults. A partial window message must
      // not silently turn an unknown preference into a new 30 FPS request.
      return mapEquals(value, quality.toPreference()) ? quality : null;
    } on TypeError {
      return null;
    }
  }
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
    int? tabEpoch,
  }) => _operation('open', {
    'id': launch.viewer,
    'title': title,
    'launch': launch.encode(tabEpoch: tabEpoch),
    'multiTab': multiTab,
    'inDeck': ?inDeck,
  });

  static Future<bool> focus(int viewer) => _operation('focus', viewer);

  static Future<bool> requestClose(int viewer) =>
      _operation('requestClose', viewer);

  static Future<bool> close([SessionTabReturn? tab]) =>
      _operation('close', tab?.encode());
  static Future<bool> pinToWall(int viewer) => _operation('pinToWall', viewer);
  static Future<bool> replaceViewer(int previousViewer, int viewer) =>
      _operation('replaceViewer', [previousViewer, viewer]);
  static Future<bool> removeTab(int viewer) => _operation('removeTab', viewer);
  static Future<bool> viewerEnded(int viewer) =>
      _operation('viewerEnded', viewer);
  static Future<bool> minimize() => _operation('minimize');

  static Future<bool> deckReady() => _operation('deckReady');
  static Future<bool> updateTabLabels(bool showDeviceCode) =>
      _operation('tabShowDeviceCode', showDeviceCode);
  static Future<bool> updateSavePasswords(bool enabled) =>
      _operation('savePasswords', enabled);
  static Future<bool> updateImeSettings(WorkspacePreferences preferences) =>
      _operation('imeSettings', preferences.imeSettings);
  static Future<bool> tabClosed(SessionTabReturn tab) =>
      _operation('tabClosed', tab.encode());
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

  static const onClosed = listen;

  static void listen(
    void Function(SessionTabReturn)? callback, {
    Future<bool> Function(int)? pinToWall,
    void Function(int)? viewerEnded,
    void Function(int previousViewer, int viewer)? replaceViewer,
    Future<Map<String, Object?>?> Function(Map<Object?, Object?>)?
    displayPreferences,
    Future<void> Function(int)? onQuickConnect,
    Future<String?> Function(int, Map<String, Object?>)? onQuickConnectTarget,
  }) {
    _displayHandler = displayPreferences;
    _channel.setMethodCallHandler(
      callback == null
          ? null
          : (call) async {
              if (call.method == 'displayPreferences' &&
                  call.arguments is Map) {
                return displayPreferences?.call(call.arguments as Map);
              }
              if (call.method == 'closed') {
                if (SessionTabReturn.decode(call.arguments) case final tab?) {
                  callback(tab);
                }
              }
              if (call.method == 'replaceViewer') {
                if (call.arguments case [final int previous, final int viewer]
                    when previous > 0 &&
                        viewer > 0 &&
                        previous != viewer &&
                        replaceViewer != null) {
                  replaceViewer(previous, viewer);
                  return true;
                }
                return false;
              }
              if ((call.method, call.arguments) case (
                'pinToWall',
                final int viewer,
              )) {
                return pinToWall?.call(viewer) ?? false;
              }
              if ((call.method, call.arguments) case (
                'viewerEnded',
                final int viewer,
              )) {
                viewerEnded?.call(viewer);
                return true;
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
    Future<void> Function(int)? removeTab,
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
                case ('removeTab', final int id):
                  await removeTab?.call(id);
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
