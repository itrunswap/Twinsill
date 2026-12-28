import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart' show ThemeMode, VoidCallback;
import 'package:flutter/services.dart';

import '../connection/window_connection.dart';
import '../devices/device_history.dart';
import '../lan/session_window.dart';
import '../settings/workspace_preferences.dart';

typedef DeckTarget = ({int viewer, int? epoch});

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
    bool inDeck = false,
    int? tabEpoch,
  }) async {
    try {
      return await _channel.invokeMethod<bool>(
            'addSession',
            session.encode(inDeck: inDeck, tabEpoch: tabEpoch),
          ) ??
          false;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> focusDeckTab(int viewer) =>
      _operation('focusDeckTab', viewer);

  // Return the state and drop the owner in one ordered message. A separate
  // notification would let the wall send input between those two operations.
  static int _deckRevision = 0;
  static Future<bool> updateDeck(
    Iterable<(SessionWindowLaunch, int?)> tabs, {
    SessionTabReturn? returned,
  }) => _operation('deckState', {
    'revision': ++_deckRevision,
    'tabs': [
      for (final (tab, epoch) in tabs)
        [tab.origin, tab.address, tab.port, tab.viewer, epoch],
    ],
    'returned': ?returned?.encode(),
  });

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
  // Use the existing native forwarding path. A closed or outdated window
  // cannot supply a current launch, so never reuse the initial addSession JSON.
  static Future<SessionWindowLaunch?> snapshot(
    int viewer, {
    required bool viewOnly,
  }) async {
    try {
      final data = await _channel
          .invokeMethod<Object>('snapshotSession', {
            'viewer': viewer,
            'viewOnly': viewOnly,
          })
          .timeout(const Duration(seconds: 3));
      if (data is String) return SessionWindowLaunch.decode(data);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } on TimeoutException {
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
    return null;
  }

  static Future<bool> removeSession(int viewer) =>
      _operation('removeSession', viewer);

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
    bool Function(SessionWindowLaunch, bool)? addSession,
    void Function(Map<SessionTarget, DeckTarget>, SessionTabReturn?)? deckState,
    Future<bool> Function(bool exiting)? requestClose,
    Future<bool> Function(int, bool?)? selectSession,
    SessionWindowLaunch? Function(int, bool)? snapshot,
    Future<void> Function(int)? removeSession,
    void Function(bool)? tabShowDeviceCode,
    void Function(WorkspacePreferences)? onImeSettings,
    void Function(bool)? onSavePasswords,
    void Function(bool)? fullscreenChanged,
  }) {
    var deckRevision = 0;
    _channel.setMethodCallHandler(
      addSession == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case ('connectionPrompt', final Map data):
                  return dispatchConnectionPrompt(prompt, data);
                case ('addSession', final String json):
                  final data = jsonDecode(json) as Map<String, Object?>;
                  return addSession(
                    SessionWindowLaunch.fromJson(data),
                    data['in_deck'] == true,
                  );
                case ('deckState', final Object state):
                  final List tabs;
                  final int nextRevision;
                  SessionTabReturn? returned;
                  if (state case {
                    'revision': final int revision,
                    'tabs': final List entries,
                  }) {
                    if (revision <= deckRevision) return false;
                    nextRevision = revision;
                    tabs = entries;
                    returned = SessionTabReturn.decode(state['returned']);
                  } else if (state is List && deckRevision == 0) {
                    nextRevision = 0;
                    tabs = state;
                  } else {
                    return false;
                  }
                  final active = <SessionTarget, DeckTarget>{};
                  for (final tab in tabs) {
                    if (tab case [
                      final String? origin,
                      final String address,
                      final int port,
                      final int viewer,
                      ...final rest,
                    ]) {
                      final epoch = rest.firstOrNull;
                      if (rest.length > 1 || epoch is! int?) {
                        return false;
                      }
                      active[sessionTarget(origin, address, port)] = (
                        viewer: viewer,
                        epoch: epoch,
                      );
                    } else {
                      return false;
                    }
                  }
                  deckRevision = nextRevision;
                  deckState?.call(active, returned);
                case ('requestCloseWindow', _):
                  return requestClose?.call(call.arguments == true);
                case ('snapshotSession', {'viewer': final int viewer}):
                  return snapshot
                      ?.call(viewer, call.arguments['viewOnly'] == true)
                      ?.encode();
                case ('selectSession', {'viewer': final int viewer}):
                  return selectSession?.call(
                    viewer,
                    call.arguments['viewOnly'] as bool?,
                  );
                case ('removeSession', final int viewer):
                  await removeSession?.call(viewer);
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
    Future<bool> Function(int)? focusDeckTab,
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
                case ('focusDeckTab', final int viewer):
                  return focusDeckTab?.call(viewer) ?? false;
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
