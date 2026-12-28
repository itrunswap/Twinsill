import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../session/cascading_menu.dart';
import '../session/session_display_controller.dart';
import '../session/session_file_overlay.dart';
import '../session/virtual_display.dart';
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import 'clipboard_transfer.dart';
import 'local_clipboard_media.dart';
import 'native_collaboration.dart';
import 'native_desktop.dart';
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
  const SessionToolActions(this.context, this.session, {this.syncEnabled});
  final BuildContext context;
  final SessionDisplayController session;
  final bool Function()? syncEnabled;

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

  bool get hasFiles => session.hasFileGrant;
  bool get canOpenFileManager => session.canOpenFileManager;
  bool get canType => session.canLocalIme;

  // Only physical input is synchronized. Recheck before each queued text
  // request as sync can be switched on while a previous request is in flight.
  RemoteImeMode get effectiveImeMode => syncEnabled?.call() == true
      ? RemoteImeMode.remote
      : session.effectiveImeMode;

  NdSubmenu imeMenu(
    ValueChanged<RemoteImeMode> onChanged,
    ValueChanged<List<int>> sendKeys, {
    required bool canInput,
  }) {
    final local = effectiveImeMode == RemoteImeMode.local;
    final syncing = syncEnabled?.call() == true;
    final source = switch (session.info.remoteOs) {
      'macOS' => ('Control + Space', const [0x000700e0, 0x0007002c]),
      'Windows' => ('Win + Space', const [0x000700e3, 0x0007002c]),
      _ => null,
    };
    final hint = syncing
        ? '群控同步期间使用被控端输入法'
        : !session.preferences.unicodeInput
        ? '未启用 Unicode'
        : !session.canControl
        ? '需先获得控制权限'
        : !canType
        ? '远端不支持'
        : null;
    return NdSubmenu(
      '输入法模式',
      [
        NdMenuItem(
          '使用被控端输入法',
          selected: !local,
          hint:
              !syncing &&
                  defaultTargetPlatform == TargetPlatform.windows &&
                  session.info.remoteOs == 'macOS'
              ? 'Caps Lock 按原键发送，切换输入法可使用下方菜单'
              : null,
          onPressed: syncing ? null : () => onChanged(RemoteImeMode.remote),
        ),
        NdMenuItem(
          '使用本机输入法直输',
          selected: local,
          hint: hint,
          onPressed: hint == null ? () => onChanged(RemoteImeMode.local) : null,
        ),
        if (source != null) ...[
          menuDivider,
          NdMenuItem(
            '切换远端输入法',
            glyph: NdGlyph.keyboard,
            hint: syncing ? '请先关闭群控同步' : '发送 ${source.$1}，以远端系统设置为准',
            onPressed: !canInput || syncing
                ? null
                : () {
                    if (session.canControl && syncEnabled?.call() != true) {
                      session.release();
                      sendKeys(source.$2);
                    }
                  },
          ),
        ],
      ],
      value: local ? '本机直输' : '被控端',
      width: 224,
      glyph: NdGlyph.keyboard,
    );
  }

  // Bind each queued commit to the viewer and display that accepted it.
  Future<void> Function(String, bool Function() active)? imeSender() {
    final backend = session.collaboration;
    if (backend == null || effectiveImeMode != RemoteImeMode.local) {
      return null;
    }
    final viewer = session.viewer;
    final generation = session.info.generation;
    return (text, active) async {
      try {
        for (final part in textChunks(text)) {
          if (!context.mounted ||
              !active() ||
              session.viewer != viewer ||
              session.info.generation != generation ||
              effectiveImeMode != RemoteImeMode.local) {
            return;
          }
          await backend.remote(
            viewer,
            'text',
            fields: {'generation': generation, 'text': part},
          );
        }
      } on CollaborationIssue catch (error) {
        _notice(error.message);
      } on PlatformException {
        _notice('无法向被控端发送文本。');
      }
    };
  }

  NdSubmenu clipboardMenu(bool granted) {
    final syncing = syncEnabled?.call() == true;
    final supported =
        granted &&
        session.info.clipboardSyncSupported &&
        session.preferences.syncClipboard;
    final controller = session.clipboard;
    final images =
        granted &&
        session.info.clipboardMediaSupported &&
        LocalClipboardMedia.port != null &&
        !syncing &&
        session.canControl;
    return NdSubmenu(
      '同步剪贴板',
      [
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => NdMenuItem(
            session.info.clipboardMediaSupported ? '自动同步与复制粘贴' : '自动同步文本',
            toggle:
                supported &&
                controller.enabled &&
                !syncing &&
                session.canControl,
            hint: !granted
                ? '未获得剪贴板权限'
                : !session.preferences.syncClipboard
                ? '请在连接设置中启用同步剪贴板'
                : !supported
                ? '请升级被控端，当前支持手动同步'
                : syncing
                ? '群控同步期间暂停自动同步'
                : !session.canControl
                ? '仅在可控制时启用'
                : session.info.clipboardMediaSupported
                ? '新文本自动同步，图片和文件按需传输'
                : '仅同步当前聚焦画布中的新文本，最多 1 MiB',
            onPressed: supported && session.canControl && !syncing
                ? () => controller.setEnabled(!controller.enabled)
                : null,
          ),
        ),
        menuDivider,
        NdMenuItem(
          '发送本机剪贴板文本',
          onPressed: granted ? () => clipboard(send: true) : null,
        ),
        NdMenuItem(
          '取回远端剪贴板文本',
          onPressed: granted ? () => clipboard(send: false) : null,
        ),
        if (session.info.clipboardMediaSupported &&
            LocalClipboardMedia.port != null) ...[
          menuDivider,
          NdMenuItem(
            '发送本机剪贴板图片',
            hint: syncing ? '请先关闭群控同步' : 'PNG，最多 8 MiB',
            onPressed: images ? () => clipboard(send: true, image: true) : null,
          ),
          NdMenuItem(
            '取回远端剪贴板图片',
            hint: '复制到本机后即可粘贴',
            onPressed: images
                ? () => clipboard(send: false, image: true)
                : null,
          ),
        ],
        if (granted &&
            session.info.clipboardMediaSupported &&
            (session.canReceiveCopiedFiles ||
                session.allows(CollaborationCapability.fileRead)))
          NdMenuItem(
            '取回远端剪贴板文件',
            hint: session.canReceiveCopiedFiles
                ? '保存到本机收件目录，同名保留两份'
                : '仅限共享范围，确认后下载',
            onPressed: !syncing && session.canControl
                ? () => _run(
                    (_, _) => session.clipboard.download(
                      context,
                      session,
                      () => syncEnabled?.call() != true,
                    ),
                  )
                : null,
          ),
      ],
      glyph: NdGlyph.paste,
      width: 220,
    );
  }

  Future<void> clipboard({required bool send, bool image = false}) =>
      _run((_, _) async {
        if (!session.allows(CollaborationCapability.clipboard)) return;
        await session.clipboard.manual(
          session,
          send,
          () => context.mounted && (!image || syncEnabled?.call() != true),
          image: image,
        );
        final type = image ? '图片' : '文本';
        _notice(send ? '$type已发送到被控端。' : '已复制被控端$type。');
      });

  Future<void> text() => _run((backend, viewer) async {
    if (!canType) return;
    final generation = session.info.generation;
    final value = await NdModal.show<String>(
      context,
      builder: (_) => const _CommittedText(),
    );
    if (value == null || value.isEmpty) return;
    validateClipboard(value);
    for (final part in textChunks(value)) {
      if (!context.mounted ||
          session.viewer != viewer ||
          session.info.generation != generation ||
          !canType) {
        return;
      }
      await backend.remote(
        viewer,
        'text',
        fields: {'generation': generation, 'text': part},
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
    if (context.mounted && canOpenFileManager) {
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

  ({SessionControlAction action, VoidCallback? onPressed, String? hint})
  controlButton(bool paused, VoidCallback toggle) {
    final action = session.controlAction(paused);
    final VoidCallback? onPressed = !session.controlAvailable
        ? null
        : switch (action) {
            SessionControlAction.view => null,
            SessionControlAction.request => requestControl,
            _ => toggle,
          };
    return (
      action: action,
      onPressed: onPressed,
      hint: switch (action) {
        SessionControlAction.view => session.info.inputRestriction,
        SessionControlAction.request => '需要重新连接，观看可能中断',
        _ => null,
      },
    );
  }

  static final _controlRequests = <(SessionDisplayController, int)>{};

  Future<void> requestControl() => _run((backend, viewer) async {
    final key = (session, viewer);
    if (!session.canRequestControl || !_controlRequests.add(key)) return;
    final connectedAt = session.connectedAt;
    try {
      final confirmed = await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: '申请键鼠控制？',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('继续观看'),
            ),
            NdButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认申请'),
            ),
          ],
          child: Text(
            '将重新连接「${session.launch.label}」并申请键鼠控制，画面会暂时中断。如果对方拒绝或确认超时，当前观看将结束。',
          ),
        ),
      );
      if (!context.mounted ||
          confirmed != true ||
          session.viewer != viewer ||
          session.connectedAt != connectedAt ||
          !identical(backend, session.collaboration) ||
          !session.canRequestControl) {
        return;
      }
      await backend.request(viewer, {'operation': 'request_control'});
    } finally {
      _controlRequests.remove(key);
    }
  });

  bool get canSetVirtualDisplay =>
      session.displayAvailable &&
      session.allows(CollaborationCapability.display) &&
      session.collaboration != null &&
      session.canControl &&
      session.info.canInput &&
      !session.switchingDisplay &&
      !session.info.mediaInterrupted &&
      session.info.virtualDisplayStatus != 'denied' &&
      (session.info.virtualDisplayActive != null ||
          session.info.virtualDisplaySupported == true);

  Future<void> setVirtualDisplay(bool enabled) => _run((backend, viewer) async {
    if (!canSetVirtualDisplay ||
        enabled == (session.info.virtualDisplayActive != null)) {
      return;
    }
    try {
      await backend.setVirtualDisplay(
        viewer,
        enabled ? virtualDisplaySpec(View.of(context)) : null,
      );
    } on CollaborationIssue catch (error) {
      if (error.code == 'unavailable') {
        throw const CollaborationIssue('virtual_display_unavailable');
      }
      rethrow;
    }
  });

  String? privacyHint(PrivacyFeature feature) {
    final info = session.info;
    final bits = info.privacyCapabilities;
    if (!info.canInput || !session.canControl) return '需要已启用的键鼠控制权限。';
    if (bits == null) return '被控端未声明隐私控制能力，请检查版本。';
    if (!session.displayAvailable || session.collaboration == null) {
      return '当前会话不可用。';
    }
    if (bits & feature.bit != 0) return null;
    final reason = switch (feature) {
      PrivacyFeature.privacyScreen => info.privacyScreenReason,
      PrivacyFeature.localMute => info.localMuteReason,
      PrivacyFeature.blockLocalInput => null,
    };
    final screen = feature == PrivacyFeature.privacyScreen;
    switch (reason) {
      case PrivacyAvailabilityReason.unsupported:
        return screen ? '被控端系统不支持隐私屏。' : '被控端系统不支持本地静音。';
      case PrivacyAvailabilityReason.deniedByHost:
        return screen ? '被控端未在「连接设置」中允许远控端开启隐私屏。' : '被控端未在「连接设置」中允许远控端静音本机扬声器。';
      case PrivacyAvailabilityReason.escapedLocally:
        return '被控端已通过快捷键退出隐私控制，本次会话已锁定。';
      case PrivacyAvailabilityReason.captureUnfiltered when screen:
        return '当前采集方式未启用窗口过滤，暂无法遮罩屏幕。';
      default:
        // An explanatory field alone never enables a privacy RPC.
        break;
    }
    if (info.remoteOs == 'Linux') return 'Linux 被控端暂不支持隐私控制。';
    return switch (feature) {
      PrivacyFeature.blockLocalInput => '无法保证本机退出热键可用，暂不支持禁用键鼠。',
      PrivacyFeature.privacyScreen => '被控端未允许，或当前采集方式无法排除遮罩。',
      PrivacyFeature.localMute => '被控端未允许，或系统不支持本地静音。',
    };
  }

  Future<void> setPrivacyControl(PrivacyFeature feature, bool enabled) =>
      _run((backend, viewer) async {
        if (privacyHint(feature) != null) return;
        try {
          await backend.setPrivacyControl(viewer, feature, enabled);
        } on CollaborationIssue catch (error) {
          if (error.code == 'unavailable') {
            throw const CollaborationIssue('privacy_unavailable');
          }
          rethrow;
        }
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

Future<bool?> confirmSessionEnd(
  BuildContext context,
  String label, {
  bool closingView = false,
}) => NdModal.show<bool>(
  context,
  builder: (context) => NdModal(
    title: closingView ? '关闭远控标签？' : '断开远程连接？',
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context, false),
        child: const Text('继续会话'),
      ),
      NdButton(
        variant: NdButtonVariant.danger,
        onPressed: () => Navigator.pop(context, true),
        child: Text(closingView ? '关闭标签' : '断开连接'),
      ),
    ],
    child: Text(
      closingView
          ? '关闭 $label 的远控标签。若屏幕墙仍在监看，连接会保留。'
          : '将结束与 $label 的连接，并关闭此设备的所有远控和监看视图。',
    ),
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
      inputFormatters: [LengthLimitingTextInputFormatter(16384)],
      lines: 4,
      label: '发送给被控端当前输入位置',
    ),
  );
}
