import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/connection_password.dart';
import '../lan/native_desktop.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'connection_attempt.dart';
import 'session_permissions.dart';

typedef ConnectionPrompt = Future<Object?> Function(Map<Object?, Object?> data);

// The home engine assigns unique IDs. A cancellation follows the same native
// routing as the question, even if a different modal is now on top.
final _identityPrompts = <int, ConnectionAttempt>{};

Future<Object?> dispatchConnectionPrompt(
  ConnectionPrompt? prompt,
  Map<Object?, Object?> data,
) async {
  if (data['cancelPrompt'] case final int id) {
    _identityPrompts.remove(id)?.cancel();
    return true;
  }
  return prompt?.call(data);
}

/// Shared by all tabs and modal routes within one window. A read started
/// before a settings broadcast must not overwrite the newer preference.
final class WindowPasswordPolicy extends ValueNotifier<bool> {
  WindowPasswordPolicy(this._native, super.value);

  final NativeDesktop? _native;
  int _revision = 0;

  void update(bool enabled) {
    _revision++;
    value = enabled;
  }

  Future<void> refresh() async {
    final native = _native;
    if (native == null) return;
    final revision = ++_revision;
    try {
      final settings = await native.local({
        'operation': 'workspace_preferences',
      });
      if (_revision != revision) return;
      if (settings case {'save_passwords': final bool enabled}) {
        value = enabled;
      }
    } on StateError {
      if (_revision == revision) value = false;
    } on Exception {
      if (_revision == revision) value = false;
    }
  }

  @override
  void dispose() {
    _revision++;
    super.dispose();
  }
}

/// A reply always belongs to the window that initiated this connection.
Future<String?> sendConnectionRequest(
  MethodChannel channel,
  String method,
  Object arguments,
) async {
  const unavailable = '未能发起连接，请重试。';
  try {
    return switch (await channel.invokeMethod<Object?>(method, arguments)) {
      null || true => null,
      final String message => message,
      _ => unavailable,
    };
  } on PlatformException {
    return unavailable;
  } on MissingPluginException {
    return unavailable;
  }
}

/// Ask the initiating window for interactive decisions. Credentials and trust
/// are never inferred from a missing, closed or unresponsive window.
class WindowConnection {
  static const _channel = MethodChannel('dev.nexdesk/session_window');
  static int _nextPrompt = 0;

  WindowConnection({
    required this.tab,
    required this.files,
    required this.active,
    this.savePasswords,
  });
  final int tab;
  final bool files;
  final bool Function() active;
  final bool Function()? savePasswords;
  String? error;

  void report(String message) => error = message;

  Future<Object?> _prompt(
    Map<String, Object?> data, {
    String? Function()? identityIssue,
  }) async {
    if (!active()) return null;
    // Destroying a child engine may leave its method reply unresolved.
    // Stop waiting as soon as the requesting tab/window is gone.
    final closed = Completer<Object?>();
    final id = identityIssue == null ? null : ++_nextPrompt;
    if (id != null) data['promptId'] = id;
    final watch = Timer.periodic(const Duration(milliseconds: 100), (timer) {
      final alive = active();
      final issue = alive ? identityIssue?.call() : null;
      // The native trust window is 17 seconds. A password prompt does not
      // yet own a viewer and must not inherit this deadline.
      if (alive && issue == null && (id == null || timer.tick < 170)) return;
      timer.cancel();
      if (alive) report(issue ?? '设备身份确认超时，请重新连接。');
      closed.complete(null);
      if (id != null) {
        unawaited(
          sendConnectionRequest(_channel, 'connectionPrompt', [
            tab,
            files,
            {'cancelPrompt': id},
          ]),
        );
      }
    });
    try {
      final result = await Future.any([
        closed.future,
        _channel.invokeMethod<Object?>('connectionPrompt', [tab, files, data]),
      ]);
      if (!active()) return null;
      if (result == false) report('无法在当前窗口完成验证。');
      return result;
    } on PlatformException {
      report('无法在当前窗口完成验证。');
    } on MissingPluginException {
      report('当前窗口不支持连接验证。');
    } finally {
      watch.cancel();
    }
    return null;
  }

  Future<bool> confirmIdentity(
    String label,
    String fingerprint, {
    String? Function()? issue,
  }) async =>
      fingerprint.isNotEmpty &&
      await _prompt({
            'target': label,
            'fingerprint': fingerprint,
          }, identityIssue: issue) ==
          true;

  Future<ConnectionPassword?> password({
    required String target,
    required DesktopPermissions permissions,
    required bool allowRemember,
    required bool collaboration,
  }) async {
    final response = await _prompt({
      'target': target,
      'permissions': permissions.toJson(),
      'allowRemember': allowRemember,
      'collaboration': collaboration,
      'video': !files,
    });
    if (response case {
      'code': final String code,
      'security': final bool security,
      'remember': final bool remember,
    }) {
      return ConnectionPassword.request(
        code: code,
        security: security,
        remember: allowRemember && remember && (savePasswords?.call() ?? true),
        permissions: permissions,
        offersCollaboration: collaboration,
      );
    }
    return null;
  }
}

Future<Object?> showConnectionPrompt(
  BuildContext context,
  Map<Object?, Object?> data, {
  WindowPasswordPolicy? passwordPolicy,
}) async {
  final target = data['target'];
  if (target is! String) return null;
  if (data['fingerprint'] case final String fingerprint) {
    final attempt = ConnectionAttempt();
    final id = data['promptId'];
    if (id is int) _identityPrompts[id] = attempt;
    try {
      return await attempt.show<bool>(
        context,
        builder: (context) => NdModal(
          title: '核对设备指纹',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('指纹一致，继续连接'),
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: NdSpace.sm,
            children: [
              Text(target, style: NdTextStyle.label),
              const Text('请与被控电脑核对以下指纹。'),
              SelectableText(fingerprint, style: NdTextStyle.mono),
            ],
          ),
        ),
      );
    } finally {
      if (id is int && _identityPrompts[id] == attempt) {
        _identityPrompts.remove(id);
      }
    }
  }
  final password = await askConnectionPassword(
    context,
    target: target,
    saved: false,
    offersCollaboration: data['collaboration'] == true,
    allowRemember: data['allowRemember'] == true,
    passwordPolicy: passwordPolicy,
    permissions: DesktopPermissions.fromJson(data['permissions']),
    videoEnabled: data['video'] == true,
  );
  if (password == null) return null;
  return {
    'code': password.code,
    'security': password.security,
    'remember': password.remember && (passwordPolicy?.value ?? true),
  };
}
