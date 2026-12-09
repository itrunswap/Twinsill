import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../session/cascading_menu.dart';
import '../session/session_display_controller.dart';
import '../session/session_file_overlay.dart';
import '../ui/components/nd_components.dart';
import 'native_collaboration.dart';
import 'session_terminal.dart';

const windowsSecurityKeys = [0x000700e0, 0x000700e2, 0x0007004c];
const sessionKeyCombinations = [
  ('发送 Ctrl + Alt + Del', windowsSecurityKeys, '发送普通组合键，受被控系统安全桌面限制'),
  ('Alt + Tab', [0x000700e2, 0x0007002b], null),
  ('Ctrl + Esc', [0x000700e0, 0x00070029], null),
  ('Command / Win + Tab', [0x000700e3, 0x0007002b], null),
];
const sessionLockOnDisconnectLabel = '远控结束后自动锁定被控屏幕';

enum _PowerAction {
  lock('锁定计算机', NdGlyph.lock, '锁屏'),
  restart('重启计算机', NdGlyph.refresh, '重启'),
  shutdown('关闭计算机', NdGlyph.power, '关机');

  const _PowerAction(this.label, this.glyph, this.command);
  final String label, command;
  final NdGlyph glyph;
}

/// Actions use the session owner's context so closing a cascade cannot cancel a dialog.
class SessionToolActions {
  const SessionToolActions(this.context, this.session);
  final BuildContext context;
  final SessionDisplayController session;

  Future<void> _run(
    Future<void> Function(NativeCollaboration, int) work,
  ) async {
    final backend = session.collaboration;
    if (backend == null || !session.displayAvailable) return;
    session.release();
    try {
      await work(backend, session.viewer);
    } on CollaborationIssue catch (error) {
      _notice(error.message);
    } on PlatformException {
      _notice('系统无法完成此操作。');
    }
  }

  void _notice(String message) {
    if (context.mounted) {
      NdToastOverlay.show(context, message);
    }
  }

  bool get hasTerminal => sessionTerminalArguments(session) != null;

  Future<void> terminal() async {
    final arguments = sessionTerminalArguments(session);
    if (arguments == null) return;
    session.release();
    await showSessionTerminal(context, arguments);
  }

  bool get hasFiles =>
      session.allows(CollaborationCapability.fileRead) ||
      session.allows(CollaborationCapability.fileWrite);
  bool get canType =>
      session.canControl &&
      session.allows(CollaborationCapability.text) &&
      session.preferences.enabled('unicode_input', defaultValue: true);

  Future<void> clipboard({required bool send}) => _run((backend, viewer) async {
    if (!session.allows(CollaborationCapability.clipboard)) return;
    if (send) {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!context.mounted ||
          session.viewer != viewer ||
          !session.allows(CollaborationCapability.clipboard)) {
        return;
      }
      await backend.remote(
        viewer,
        'clipboard_write',
        fields: {'text': data?.text ?? ''},
      );
      _notice('文本已发送到被控端。');
    } else {
      final reply = await backend.remote(viewer, 'clipboard_read');
      await Clipboard.setData(
        ClipboardData(text: _map(reply['ok'])['text'] as String? ?? ''),
      );
      _notice('已复制被控端文本。');
    }
  });

  Future<void> text() => _run((backend, viewer) async {
    if (!canType) return;
    final generation = session.info.generation;
    final value = await NdModal.show<String>(
      context,
      builder: (_) => const _CommittedText(),
    );
    if (context.mounted &&
        value != null &&
        session.viewer == viewer &&
        session.info.generation == generation &&
        canType) {
      await backend.remote(
        viewer,
        'text',
        fields: {'generation': generation, 'text': value},
      );
    }
  });

  Future<void> audio() => _run((_, viewer) async {
    if (!session.allows(CollaborationCapability.audio)) return;
    var level = session.volume.toDouble();
    final result = await NdModal.show<int>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => NdModal(
          title: '远端音量',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(ctx, 0),
              child: const Text('静音'),
            ),
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => Navigator.pop(ctx, level.round()),
              child: const Text('应用'),
            ),
          ],
          child: NdSlider(
            min: 0,
            value: level,
            max: 100,
            divisions: 20,
            label: '${level.round()}%',
            onChanged: (v) => update(() => level = v),
          ),
        ),
      ),
    );
    if (context.mounted && result != null && viewer == session.viewer) {
      await session.setVolume(result);
    }
  });

  void files() {
    if (context.mounted && hasFiles) {
      unawaited(requestSessionFiles(context, session));
    }
  }

  Future<void> copyRemoteInfo() async {
    final id = session.launch.address;
    final masked =
        session.launch.origin != null && RegExp(r'^\d{9}$').hasMatch(id)
        ? '${id.substring(0, 3)} *** ${id.substring(6)}'
        : '局域网设备（地址已隐藏）';
    try {
      await Clipboard.setData(
        ClipboardData(text: '$masked · ${session.receivedSummary}'),
      );
      _notice('已复制脱敏设备信息。');
    } on PlatformException {
      _notice('系统无法访问剪贴板。');
    }
  }

  Future<void> requestControl() => _run((backend, viewer) async {
    await backend.request(viewer, {'operation': 'request_control'});
  });

  String? get lockOnDisconnectHint => !session.info.sessionSecuritySupported
      ? '被控端版本不支持会话锁屏。'
      : !session.info.canInput
      ? '需要被控端授予键鼠控制权限。'
      : !session.canControl
      ? '需要启用当前会话的键鼠控制。'
      : null;

  bool get canSetLockOnDisconnect =>
      lockOnDisconnectHint == null &&
      session.displayAvailable &&
      session.collaboration != null &&
      !session.settingLockOnDisconnect;

  Future<void> setLockOnDisconnect(bool enabled) => _run((_, _) async {
    if (canSetLockOnDisconnect) await session.setLockOnDisconnect(enabled);
  });

  List<NdMenuItem> powerItems({required bool canInput}) => [
    for (final action in _PowerAction.values)
      NdMenuItem(
        action.label,
        glyph: action.glyph,
        danger: action != _PowerAction.lock,
        onPressed: canInput && session.collaboration != null
            ? () => _power(action)
            : null,
      ),
  ];

  Future<void> _power(_PowerAction action) => _run((backend, viewer) async {
    if (!session.canControl) return;
    if (!session.info.powerActionsSupported) {
      throw const CollaborationIssue('unsupported');
    }
    if (action != _PowerAction.lock) {
      final connectedAt = session.connectedAt;
      final confirmed = await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: '${action.label}？',
          badge: const NdBadge('危险操作', tone: NdBadgeTone.danger),
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            NdButton(
              variant: NdButtonVariant.danger,
              onPressed: () => Navigator.pop(context, true),
              child: Text('确认${action.command}'),
            ),
          ],
          child: Text(
            '将向「${session.launch.label}」发送${action.command}指令。未保存的工作可能会丢失。',
          ),
        ),
      );
      if (!context.mounted ||
          confirmed != true ||
          !session.canControl ||
          session.viewer != viewer ||
          session.connectedAt != connectedAt) {
        return;
      }
    }
    await backend.powerAction(viewer, action.name);
    _notice('已向远端发送${action.command}指令');
  });
}

Future<bool?> confirmSessionEnd(BuildContext context, String label) =>
    NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '断开远程连接？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('继续会话'),
          ),
          NdButton(
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('断开连接'),
          ),
        ],
        child: Text('将结束与 $label 的当前会话。'),
      ),
    );

class _CommittedText extends StatefulWidget {
  const _CommittedText();
  @override
  State<_CommittedText> createState() => _CommittedTextState();
}

class _CommittedTextState extends State<_CommittedText> {
  final _text = TextEditingController();
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '输入文本',
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: () => Navigator.pop(context, _text.text),
        child: const Text('发送'),
      ),
    ],
    child: NdInput(
      autofocus: true,
      controller: _text,
      inputFormatters: [LengthLimitingTextInputFormatter(1200)],
      lines: 4,
      label: '发送给被控端当前输入位置',
    ),
  );
}

Map<String, Object?> _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : const {};
