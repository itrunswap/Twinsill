import 'dart:convert';

import 'package:flutter/material.dart' show ThemeMode, VoidCallback;
import 'package:flutter/services.dart';

import '../connection/window_connection.dart';
import '../lan/session_window.dart';
import '../settings/workspace_preferences.dart';

final class WallWindowLaunch {
  const WallWindowLaunch({
    this.preferences = const WorkspacePreferences(),
    this.sessions = const [],
  });

  final WorkspacePreferences preferences;
  final List<SessionWindowLaunch> sessions;

  String encode() => jsonEncode({
    'themeMode': preferences.themeMode.name,
    'preferences': preferences.forSession(),
    'sessions': sessions.map((session) => session.encode()).toList(),
  });

  factory WallWindowLaunch.decode(String argument) {
    // An addSession cold start uses the session JSON for its preferences.
    // The viewer itself arrives through the acknowledged ready queue.
    final data = jsonDecode(argument) as Map<String, Object?>;
    var preferences = WorkspacePreferences.fromJson(data['preferences']);
    if (ThemeMode.values.asNameMap()[data['themeMode']] case final mode?) {
      preferences = preferences.withThemeMode(mode);
    }
    return WallWindowLaunch(
      preferences: preferences,
      sessions: [
        for (final session in data['sessions'] as List? ?? const [])
          SessionWindowLaunch.decode(session as String),
      ],
    );
  }
}

abstract final class WallWindow {
  static const argument = '--nexdesk-wall-window';
  static const _channel = MethodChannel('dev.nexdesk/wall_window');

  static Future<bool> _operation(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<bool>(method, arguments) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> open([
    WallWindowLaunch launch = const WallWindowLaunch(),
  ]) => _operation('open', {
    'launch': launch.encode(),
    // A running native window can forward these without parsing JSON.
    'sessions': launch.sessions.map((session) => session.encode()).toList(),
  });

  /// Only a missing channel permits the caller to host the viewer locally.
  static Future<bool?> addSession(
    SessionWindowLaunch session, {
    bool docking = false,
  }) async {
    try {
      // Expire cold-start messages at the destination before allowing the
      // source to reattach. Leave time for the reply or the wall snapshot.
      final deadline = docking
          ? DateTime.now().millisecondsSinceEpoch + 12000
          : null;
      final reply = _channel.invokeMethod<bool>(
        'addSession',
        session.encode(dockDeadlineMs: deadline),
      );
      return await (docking
              ? reply.timeout(
                  const Duration(seconds: 15),
                  onTimeout: () => false,
                )
              : reply) ??
          false;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> close() => _operation('close');
  static Future<bool> ready() => _operation('wallReady');
  static Future<String?> connectTargets(List<Map<String, Object?>> requests) =>
      sendConnectionRequest(_channel, 'connectTargets', requests);

  static Future<bool> requestConnect() => _operation('requestConnect');
  static Future<bool> openSender(int viewer) =>
      _operation('openSender', viewer);
  static Future<bool> popOutSession(SessionWindowLaunch session) =>
      _operation('popOutSession', session.encode());
  static Future<bool> sessionEnded(String? issue) =>
      _operation('sessionEnded', issue);
  static Future<bool> reportState(List<SessionWindowLaunch> sessions) =>
      _operation('wallCountChanged', {
        'count': sessions.length,
        'targets': sessions.map((session) => session.encode()).toList(),
      });

  static Future<bool> selectSession(int viewer, {bool? viewOnly}) =>
      _operation('selectSession', {'viewer': viewer, 'viewOnly': ?viewOnly});
  static Future<bool> disconnect(int viewer) =>
      _operation('disconnect', viewer);

  static Future<int?> requestFiles(
    int tab,
    int viewer,
    List<String> paths,
  ) async {
    try {
      return await _channel.invokeMethod<int>('requestFiles', {
        'tab': tab,
        'viewer': viewer,
        'paths': paths,
      });
    } on MissingPluginException {
      return null;
    }
  }

  static void onEvents({
    ConnectionPrompt? prompt,
    bool Function(SessionWindowLaunch)? addSession,
    Future<bool> Function(bool exiting)? requestClose,
    Future<bool> Function(int, bool?)? selectSession,
    Future<void> Function(int)? disconnect,
    void Function(bool)? tabShowDeviceCode,
    void Function(WorkspacePreferences)? onImeSettings,
    void Function(bool)? onSavePasswords,
    void Function(bool)? fullscreenChanged,
  }) {
    _channel.setMethodCallHandler(
      addSession == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case ('connectionPrompt', final Map data):
                  return dispatchConnectionPrompt(prompt, data);
                case ('addSession', final String json):
                  final data = jsonDecode(json) as Map<String, Object?>;
                  final deadline = data['dock_deadline_ms'];
                  if (deadline is int &&
                      DateTime.now().millisecondsSinceEpoch >= deadline) {
                    return false;
                  }
                  return addSession(SessionWindowLaunch.fromJson(data));
                case ('requestCloseWindow', _):
                  return requestClose?.call(call.arguments == true);
                case ('selectSession', {'viewer': final int viewer}):
                  return selectSession?.call(
                    viewer,
                    call.arguments['viewOnly'] as bool?,
                  );
                case ('disconnect', final int viewer):
                  await disconnect?.call(viewer);
                case ('themeMode', final String name):
                  SessionWindow.receiveThemeMode(name);
                case ('tabShowDeviceCode', final bool value):
                  tabShowDeviceCode?.call(value);
                case ('imeSettings', final Map settings):
                  onImeSettings?.call(
                    WorkspacePreferences.fromImeSettings(settings),
                  );
                case ('savePasswords', final bool enabled):
                  onSavePasswords?.call(enabled);
                case ('fullscreenChanged', final bool value):
                  fullscreenChanged?.call(value);
                default:
                  return false;
              }
              return true;
            },
    );
  }

  static void onHomeEvents({
    void Function(int, List<SessionWindowLaunch>)? stateChanged,
    Future<void> Function()? requestConnect,
    Future<String?> Function(List<Map<String, Object?>>)? connectTargets,
    Future<bool> Function(SessionWindowLaunch)? popOutSession,
    Future<int?> Function(int, int, List<String>)? requestFiles,
    Future<bool> Function(int viewer)? openSender,
    void Function(String?)? sessionEnded,
    VoidCallback? closed,
  }) {
    _channel.setMethodCallHandler(
      stateChanged == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case (
                  'wallCountChanged',
                  {'count': final int count, 'targets': final List targets},
                ):
                  stateChanged(count, [
                    for (final target in targets.whereType<String>())
                      SessionWindowLaunch.decode(target),
                  ]);
                case ('connectTargets', final List requests):
                  if (connectTargets == null ||
                      requests.any((item) => item is! Map)) {
                    return false;
                  }
                  return connectTargets([
                    for (final request in requests.cast<Map>())
                      request.cast<String, Object?>(),
                  ]);
                case ('requestConnect', _):
                  await requestConnect?.call();
                case ('openSender', final int viewer):
                  return openSender?.call(viewer) ?? false;
                case ('popOutSession', final String json):
                  return popOutSession?.call(SessionWindowLaunch.decode(json));
                case (
                  'requestFiles',
                  {
                    'tab': final int tab,
                    'viewer': final int viewer,
                    'paths': final List paths,
                  },
                ):
                  return requestFiles?.call(tab, viewer, paths.cast<String>());
                case ('sessionEnded', final issue):
                  sessionEnded?.call(issue is String ? issue : null);
                case ('wallClosed', _):
                  closed?.call();
                default:
                  return false;
              }
              return true;
            },
    );
  }
}
