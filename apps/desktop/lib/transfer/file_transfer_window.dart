import 'dart:convert';

import 'package:flutter/services.dart';

import '../connection/window_connection.dart';
import '../lan/session_window.dart';

final class FileTransferWindowLaunch {
  const FileTransferWindowLaunch({
    required this.session,
    this.localName,
    this.localDeviceCode,
  });

  static const deckArgument = '--nexdesk-file-transfer-deck';

  final SessionWindowLaunch session;
  final String? localName, localDeviceCode;

  int get viewer => session.viewer;

  String encode() => jsonEncode({
    'session': session.encode(),
    'local_name': ?localName,
    'local_device_code': ?localDeviceCode,
  });

  factory FileTransferWindowLaunch.decode(String encoded) {
    final data = jsonDecode(encoded) as Map<String, Object?>;
    final session = SessionWindowLaunch.decode(data['session'] as String);
    if (session.videoEnabled) {
      throw const FormatException('Expected a file session');
    }
    return FileTransferWindowLaunch(
      session: session,
      localName: data['local_name'] as String?,
      localDeviceCode: data['local_device_code'] as String?,
    );
  }
}

typedef RemoteFileTransfer = Future<int?> Function(
  int viewer,
  List<String> paths,
);

abstract final class FileTransferWindow {
  static const _channel = MethodChannel('dev.nexdesk/file_transfer_window');
  static const _remote = MethodChannel('dev.nexdesk/session_window');

  static Future<bool> open(FileTransferWindowLaunch launch) =>
      _operation('open', {
        'id': launch.viewer,
        'title': '邻窗 Twinsill · 文件传输',
        'launch': launch.encode(),
      });

  static Future<bool> focus(int viewer) => _operation('focus', viewer);
  static Future<bool> requestClose(int viewer) =>
      _operation('requestClose', viewer);
  static Future<bool> tabClosed(int viewer) => _operation('tabClosed', viewer);
  static Future<String?> quickConnect(
    int viewer, {
    required String address,
    required int port,
    String? origin,
  }) => sendConnectionRequest(_channel, 'quickConnect', [
    viewer,
    address,
    port,
    origin,
  ]);
  static Future<bool> ready() => _operation('deckReady');

  static Future<bool> openSender(int tab, int viewer) async {
    try {
      return await _remote.invokeMethod<bool>('fileTransfer', [
            tab,
            viewer,
            'send',
          ]) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<int?> fromRemote(
    int tab,
    int viewer,
    List<String> paths,
  ) async {
    try {
      return await _remote.invokeMethod<int>('fileTransfer', [
        tab,
        viewer,
        paths,
      ]);
    } on MissingPluginException {
      return null;
    }
  }

  static void onHomeEvents({
    void Function(int viewer)? closed,
    Future<String?> Function(
      int viewer,
      String address,
      int port,
      String? origin,
    )?
    quickConnect,
    Future<int?> Function(int tab, int viewer, List<String> paths)? fromRemote,
    Future<bool> Function(int tab, int viewer)? openSender,
  }) {
    _channel.setMethodCallHandler(
      closed == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case ('closed', final int viewer):
                  closed(viewer);
                case (
                  'quickConnect',
                  [
                    final int viewer,
                    final String address,
                    final int port,
                    final String? origin,
                  ],
                ):
                  if (quickConnect == null) return false;
                  return quickConnect(viewer, address, port, origin);
                case ('fromRemote', [final int tab, final int viewer, 'send']):
                  return openSender?.call(tab, viewer) ?? false;
                case (
                  'fromRemote',
                  [final int tab, final int viewer, final List paths],
                ):
                  return fromRemote?.call(tab, viewer, paths.cast<String>());
              }
            },
    );
  }

  static void onDeckEvents({
    ConnectionPrompt? prompt,
    void Function(FileTransferWindowLaunch)? add,
    void Function(int viewer)? select,
    Future<void> Function(int viewer)? closeTab,
    Future<void> Function()? closeWindow,
    void Function(bool)? onTabLabelsChanged,
    void Function(bool)? onSavePasswords,
  }) {
    _channel.setMethodCallHandler(
      add == null
          ? null
          : (call) async {
              switch ((call.method, call.arguments)) {
                case ('connectionPrompt', final Map data):
                  return dispatchConnectionPrompt(prompt, data);
                case ('addTab', final String launch):
                  add(FileTransferWindowLaunch.decode(launch));
                case ('selectTab', final int viewer):
                  select?.call(viewer);
                case ('requestCloseTab', final int viewer):
                  await closeTab?.call(viewer);
                case ('requestCloseWindow', _):
                  await closeWindow?.call();
                case ('tabShowDeviceCode', final bool enabled):
                  onTabLabelsChanged?.call(enabled);
                case ('savePasswords', final bool enabled):
                  onSavePasswords?.call(enabled);
                case ('themeMode', final String mode):
                  SessionWindow.receiveThemeMode(mode);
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
