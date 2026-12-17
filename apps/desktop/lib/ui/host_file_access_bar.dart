import 'package:flutter/material.dart';

import '../lan/host_controller.dart';
import 'components/nd_components.dart';
import 'theme/nd_theme.dart';

/// File access can outlive a transfer or run alongside a desktop session.
/// Keep the stop action independent of the optional transfer notifications.
class HostFileAccessBar extends StatelessWidget {
  const HostFileAccessBar({super.key, required this.host});

  final HostController host;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (context, _) {
      final sessions = host.fileSessions.toList();
      final quick = host.quickSessions.toList();
      if (sessions.isEmpty && quick.isEmpty) return const SizedBox.shrink();
      return Semantics(
        liveRegion: true,
        child: ColoredBox(
          color: context.nd.accentSoft,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .25,
            ),
            child: SingleChildScrollView(
              primary: false,
              padding: const EdgeInsets.symmetric(
                horizontal: NdSpace.md,
                vertical: NdSpace.sm,
              ),
              child: Column(
                spacing: NdSpace.sm,
                children: [
                  for (final item in quick)
                    Row(
                      key: ValueKey(('quick', item.id)),
                      spacing: NdSpace.sm,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.mode == QuickFiles.off
                                    ? '${item.peer} 申请本次传文件'
                                    : '${item.peer} · ${item.mode.label}',
                                style: NdTextStyle.label,
                              ),
                              Text(
                                item.limit == QuickFiles.both
                                    ? '双向允许对方取回本次连接中复制的文件。不会开放目录浏览。'
                                    : '对方只能发送到本机收件目录，同名保留两份。',
                                style: NdTextStyle.caption,
                              ),
                            ],
                          ),
                        ),
                        if (item.mode == QuickFiles.off &&
                            item.limit == QuickFiles.both)
                          NdButton(
                            size: NdButtonSize.sm,
                            onPressed: () =>
                                host.setQuickFiles(item.id, QuickFiles.both),
                            child: const Text('允许双向'),
                          ),
                        if (item.mode != QuickFiles.receive)
                          NdButton(
                            size: NdButtonSize.sm,
                            onPressed: () =>
                                host.setQuickFiles(item.id, QuickFiles.receive),
                            child: const Text('仅接收'),
                          ),
                        NdButton(
                          size: NdButtonSize.sm,
                          variant: NdButtonVariant.danger,
                          onPressed: () =>
                              host.setQuickFiles(item.id, QuickFiles.off),
                          child: Text(
                            item.mode == QuickFiles.off ? '拒绝' : '停止传文件',
                          ),
                        ),
                      ],
                    ),
                  for (final session in sessions) _row(context, session),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _row(BuildContext context, HostFileAccess session) {
    final scope = switch (session.share) {
      null => '范围未知',
      '' => '本机全部可用目录',
      final path => path,
    };
    final status = session.starting ? '正在连接文件管理' : '正在访问本机文件';
    final label = '${session.peer} · $status';
    final detail = [
      fileAccessLabel(session.capabilities, changes: session.changes),
      if (session.unattended) '免确认',
      scope,
    ].join(' · ');
    return Row(
      key: ValueKey(session.id),
      spacing: NdSpace.sm,
      children: [
        Expanded(
          child: Tooltip(
            message: '$label\n$detail',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyle.label,
                ),
                Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyle.caption,
                ),
              ],
            ),
          ),
        ),
        NdButton(
          size: NdButtonSize.sm,
          variant: NdButtonVariant.danger,
          onPressed: () => host.stopFileAccess(session.id),
          child: const Text('停止文件访问'),
        ),
      ],
    );
  }
}
