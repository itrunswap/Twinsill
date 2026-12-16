import 'package:flutter/material.dart';

import '../lan/host_controller.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

/// Passive by default. Only a click on a specific permission can request it.
class MacPermissionPanel extends StatelessWidget {
  const MacPermissionPanel({
    super.key,
    required this.host,
    this.settings = false,
  });

  final HostController host;
  final bool settings;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (context, _) {
      if (!host.supportsMacPermissions ||
          !settings && !host.needsPermissionSetup) {
        return const SizedBox.shrink();
      }
      final status = host.permissionStatus;
      final busy = host.checkingPermissions;
      final allowInput = host.settings.permissions.incoming.control;
      final issue = host.permissionIssue;
      final collapsed = !settings && host.permissionsDeferred;
      final showRecording = status?.recording == false;
      final showInput = allowInput && status?.accessibility == false;
      final palette = context.nd;
      final summary = switch (status) {
        null => busy ? '正在检查系统权限…' : '检查录屏和辅助功能是否已授权。',
        (recording: false, accessibility: _) =>
          '允许录屏后，对方才能看到本机画面。仅发送文件或控制其他电脑可跳过。',
        _ when showInput => '已允许录屏。开启辅助功能后，对方才能操作本机键鼠。',
        _ when !allowInput => '已允许录屏。本机已关闭远程键鼠控制。',
        _ => '录屏与辅助功能均已授权。',
      };
      final body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: NdSpace.sm,
        children: [
          Row(
            spacing: NdSpace.sm,
            children: [
              NdIcon(NdGlyph.shield, size: 17, color: palette.accentText),
              Expanded(
                child: Text(
                  settings ? 'Mac 系统权限' : '设置这台 Mac 的远程控制权限',
                  style: NdTextStyle.heading,
                ),
              ),
              if (!settings)
                NdButton(
                  variant: NdButtonVariant.ghost,
                  size: NdButtonSize.sm,
                  onPressed: busy
                      ? null
                      : () => host.deferPermissionSetup(!collapsed),
                  child: Text(collapsed ? '继续设置' : '稍后设置'),
                ),
            ],
          ),
          if (!collapsed) ...[
            Text(
              summary,
              style: NdTextStyle.body.copyWith(color: palette.textSecondary),
            ),
            if (issue != null)
              Text(
                issue,
                style: NdTextStyle.caption.copyWith(color: palette.amberText),
              ),
            if (showRecording || showInput)
              Text(
                '在「隐私与安全性」中为 Twinsill 开启对应权限，返回后会自动检查。若已开启仍无效，请退出并重新打开邻窗。',
                style: NdTextStyle.caption.copyWith(
                  color: palette.textSecondary,
                ),
              ),
            Wrap(
              spacing: NdSpace.sm,
              runSpacing: NdSpace.sm,
              children: [
                if (showRecording)
                  _request(MacPermission.recording, primary: true),
                if (showInput)
                  _request(
                    MacPermission.accessibility,
                    primary: !showRecording,
                  ),
                NdButton(
                  key: const ValueKey('mac-permission-refresh'),
                  glyph: NdGlyph.refresh,
                  size: NdButtonSize.sm,
                  variant: showRecording || showInput
                      ? NdButtonVariant.ghost
                      : NdButtonVariant.secondary,
                  onPressed: busy || host.loading
                      ? null
                      : () => host.checkSystemPermissions(),
                  loading: busy,
                  child: const Text('检查系统权限'),
                ),
              ],
            ),
          ],
        ],
      );
      return settings
          ? body
          : NdCard(padding: const EdgeInsets.all(NdSpace.md), child: body);
    },
  );

  Widget _request(MacPermission permission, {required bool primary}) =>
      NdButton(
        key: ValueKey('mac-permission-${permission.name}'),
        size: NdButtonSize.sm,
        variant: primary ? NdButtonVariant.accent : NdButtonVariant.secondary,
        onPressed: host.checkingPermissions || host.loading
            ? null
            : () => host.checkSystemPermissions(request: permission),
        child: Text(permission == MacPermission.recording ? '设置录屏' : '设置辅助功能'),
      );
}
