import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/host_controller.dart';
import '../lan/native_collaboration.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

class DesktopMaintenance extends StatefulWidget {
  const DesktopMaintenance({
    super.key,
    required this.host,
    required this.loadDiagnostics,
    required this.onHistoryCleared,
  });

  final HostController host;
  final Future<String> Function() loadDiagnostics;
  final VoidCallback onHistoryCleared;

  @override
  State<DesktopMaintenance> createState() => _DesktopMaintenanceState();
}

class _DesktopMaintenanceState extends State<DesktopMaintenance> {
  bool _working = false;
  String? _error;

  Future<void> _diagnostics() async {
    if (_working) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final report = await widget.loadDiagnostics();
      if (!mounted) return;
      final copy = await NdModal.show<bool>(
        context,
        builder: (dialog) => NdModal(
          title: '本机诊断',
          width: NdModal.md,
          closable: false,
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('复制诊断'),
            ),
          ],
          child: SelectableText(report, style: NdTextStyle.mono),
        ),
      );
      if (mounted && copy == true) {
        await Clipboard.setData(ClipboardData(text: report));
        if (mounted) NdToastOverlay.show(context, '已复制脱敏诊断。');
      }
    } on PlatformException {
      if (mounted) setState(() => _error = '无法将诊断复制到剪贴板。');
    } on StateError {
      if (mounted) setState(() => _error = '无法读取本机诊断。');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _clearHistory() async {
    final clear = await NdModal.show<bool>(
      context,
      builder: (dialog) => NdModal(
        title: '清除本机会话记录？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('清除记录'),
          ),
        ],
        child: const Text('这会删除诊断中的连接和断开记录。'),
      ),
    );
    if (!mounted || clear != true) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await widget.host.native.local({'operation': 'clear_session_history'});
      if (mounted) {
        widget.onHistoryCleared();
        NdToastOverlay.show(context, '已清除本机会话记录。', tone: NdBadgeTone.green);
      }
    } on StateError {
      if (mounted) setState(() => _error = '无法清除本机会话记录。');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: NdSpace.sm,
    children: [
      Wrap(
        spacing: NdSpace.sm,
        runSpacing: NdSpace.sm,
        children: [
          NdButton(
            glyph: NdGlyph.metrics,
            onPressed: _working ? null : _diagnostics,
            child: const Text('查看和复制诊断'),
          ),
          NdButton(
            variant: NdButtonVariant.danger,
            glyph: NdGlyph.delete,
            onPressed: _working ? null : _clearHistory,
            child: const Text('清除本机会话记录'),
          ),
          if (widget.host.hasDeferredSettings)
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: _working ? null : widget.host.cancelDeferredSettings,
              child: const Text('取消待生效的设置'),
            ),
        ],
      ),
      if (_error case final error?)
        Semantics(
          liveRegion: true,
          child: Text(
            error,
            style: NdTextStyle.caption.copyWith(color: context.nd.dangerText),
          ),
        ),
    ],
  );
}

class TrustedDevicesDialog extends StatefulWidget {
  const TrustedDevicesDialog({super.key, required this.host});

  final HostController host;

  @override
  State<TrustedDevicesDialog> createState() => _TrustedDevicesDialogState();
}

class _TrustedDevicesDialogState extends State<TrustedDevicesDialog> {
  late Future<List<Map<String, Object?>>> _devices = widget.host
      .trustedDevices();
  String? _error;
  bool _working = false;

  Future<void> _revoke(String scope, String identity) async {
    final confirmed = await NdModal.show<bool>(
      context,
      builder: (dialog) => NdModal(
        title: '撤销设备授权？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('撤销授权'),
          ),
        ],
        child: const Text('设备的免确认授权将失效，此连接模式中的接收会话将结束。'),
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _working = true);
    final revoked = await widget.host.revokeTrustedDevice(scope, identity);
    if (!mounted) return;
    setState(() {
      _working = false;
      _error = revoked ? null : '无法撤销该授权。';
      if (revoked) _devices = widget.host.trustedDevices();
    });
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '已授权设备',
    width: NdModal.lg,
    closable: false,
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
    child: FutureBuilder(
      future: _devices,
      builder: (context, snapshot) {
        final devices = snapshot.data;
        if (snapshot.hasError) return const Text('无法读取设备授权。');
        if (devices == null) return const LinearProgressIndicator();
        if (devices.isEmpty) return const Text('暂无已授权设备。');
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final device in devices)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  (device['identity'] as String).substring(0, 12),
                  style: NdTextStyle.mono,
                ),
                subtitle: Text(_description(device), style: NdTextStyle.tnum),
                trailing: NdButton(
                  variant: NdButtonVariant.danger,
                  onPressed: _working
                      ? null
                      : () => _revoke(
                          device['scope'] as String,
                          device['identity'] as String,
                        ),
                  child: const Text('撤销'),
                ),
              ),
            if (_error case final error?) Text(error),
          ],
        );
      },
    ),
  );

  static String _description(Map<String, Object?> device) {
    final scope = device['scope'] == 'lan' ? 'IP 直连' : device['scope'];
    final grant = device['input'] == true ? '可控制' : '仅观看';
    final expires = DateTime.fromMillisecondsSinceEpoch(
      (device['expires_at'] as int) * 1000,
    );
    final date = '${expires.year}-${expires.month}-${expires.day}';
    final expiry = expires.isAfter(DateTime.now()) ? '$date 到期' : '已于 $date 到期';
    final permissions = device['capabilities'] as int? ?? 0;
    final clipboard = permissions & CollaborationCapability.clipboard.bit == 0
        ? ''
        : device['clipboard_media'] == true
        ? ' · 剪贴板文本及图片'
        : ' · 仅剪贴板文本';
    return '$scope · $grant$clipboard · $expiry';
  }
}
