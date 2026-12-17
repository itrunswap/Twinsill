import 'package:flutter/material.dart';

import '../lan/host_controller.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

Future<void> showMacPermissionGuide(
  BuildContext context,
  HostController host,
) async {
  if (!host.needsPermissionSetup || host.permissionGuideVisible) return;
  final navigator = Navigator.of(context, rootNavigator: true);
  final guide = NdModal.route<void>(
    context,
    builder: (_) => MacPermissionGuideDialog(host: host),
  );
  void dismissWhenReady() {
    // A connection approval may have opened above the guide.
    if (!host.needsPermissionSetup && guide.isActive) {
      navigator.removeRoute(guide);
    }
  }

  host.setPermissionGuideVisible(true);
  host.addListener(dismissWhenReady);
  try {
    await navigator.push(guide);
  } finally {
    host.removeListener(dismissWhenReady);
    host.setPermissionGuideVisible(false);
  }
}

class MacPermissionGuideDialog extends StatelessWidget {
  const MacPermissionGuideDialog({super.key, required this.host});

  final HostController host;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (context, _) {
      final status = host.permissionStatus;
      final issue = host.permissionIssue;
      final palette = context.nd;
      return NdModal(
        title: '设置这台 Mac 的远程控制权限',
        width: NdModal.sm,
        closable: false,
        actions: [
          Row(
            spacing: NdSpace.sm,
            children: [
              Expanded(
                child: Text(
                  issue ?? '授权后自动生效，无需重启',
                  style: NdTextStyle.caption.copyWith(
                    color: issue == null
                        ? palette.textSecondary
                        : palette.amberText,
                  ),
                ),
              ),
              NdButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('稍后设置'),
              ),
            ],
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.md,
          children: [
            _permissionRow(
              context,
              MacPermission.recording,
              host.recordingGranted ? true : status?.recording,
            ),
            if (host.settings.permissions.incoming.control) ...[
              Divider(height: 1, color: palette.border),
              _permissionRow(
                context,
                MacPermission.accessibility,
                status?.accessibility,
              ),
            ],
          ],
        ),
      );
    },
  );

  Widget _permissionRow(
    BuildContext context,
    MacPermission permission,
    bool? granted,
  ) {
    final (icon, title, description) = switch (permission) {
      MacPermission.recording => (NdGlyph.desktop, '屏幕录制', '让对方查看本机画面'),
      MacPermission.accessibility => (NdGlyph.mouse, '辅助功能', '让对方远程操作键盘和鼠标'),
    };
    return Row(
      spacing: NdSpace.md,
      children: [
        NdIcon(icon, size: 20, color: context.nd.accentText),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: NdSpace.xs,
            children: [
              Text(title, style: NdTextStyle.heading),
              Text(
                description,
                style: NdTextStyle.caption.copyWith(
                  color: context.nd.textSecondary,
                ),
              ),
            ],
          ),
        ),
        switch (granted) {
          true => const NdBadge('已开启', tone: NdBadgeTone.green, dot: true),
          null => const NdBadge('待确认'),
          false => NdButton(
            key: ValueKey('mac-permission-${permission.name}'),
            size: NdButtonSize.sm,
            variant: NdButtonVariant.accent,
            onPressed: host.checkingPermissions || host.loading
                ? null
                : () => host.checkSystemPermissions(request: permission),
            child: const Text('去开启'),
          ),
        },
      ],
    );
  }
}
