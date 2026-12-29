import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'account_controller.dart';

Future<bool> confirmAccountAction(
  BuildContext context,
  String title,
  String message,
  String action, {
  bool destructive = false,
}) async =>
    await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: title,
        actions: [
          NdButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          NdButton(
            variant: destructive
                ? NdButtonVariant.danger
                : NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
        child: Text(message),
      ),
    ) ==
    true;

Future<void> _unbind(
  BuildContext context,
  AccountController account,
  CloudDevice device,
) async {
  if (await confirmAccountAction(
    context,
    '解除设备绑定',
    '解除 ${device.id} 的绑定将删除当前账号在云金库中保存的设备密码。本地连接记录会保留。',
    '确认解绑',
    destructive: true,
  )) {
    await account.unbind(device);
  }
}

class HostBindingBar extends StatefulWidget {
  const HostBindingBar({
    super.key,
    required this.account,
    required this.deviceId,
    required this.security,
    this.onSecurity,
  });
  final AccountController account;
  final String deviceId;
  final bool security;
  final VoidCallback? onSecurity;

  @override
  State<HostBindingBar> createState() => _HostBindingBarState();
}

class _HostBindingBarState extends State<HostBindingBar> {
  late bool _sync = widget.security;
  bool _busy = false;
  AccountFailure? _error;
  AccountController get account => widget.account;

  @override
  void didUpdateWidget(HostBindingBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.security != oldWidget.security) _sync = widget.security;
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await task();
    } on AccountFailure catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _bind() async {
    final id = widget.deviceId;
    final owner = account.userId;
    final server = account.origin;
    final sync = widget.security && _sync;
    try {
      await account.bind(id, sync: sync);
    } on AccountFailure catch (e) {
      if (e.code != 'already_bound' ||
          !mounted ||
          account.device(server, id) != null) {
        rethrow;
      }
      final confirmed = await confirmAccountAction(
        context,
        '转移本机绑定',
        '此电脑当前已绑定其他账号，是否强制转移到当前账号？（将清除原账号的访问凭证）',
        '确认转移',
        destructive: true,
      );
      if (!confirmed ||
          !mounted ||
          id != widget.deviceId ||
          server != account.origin ||
          owner != account.userId) {
        return;
      }
      await account.bind(id, sync: sync, force: true);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: account,
    builder: (context, _) {
      if (!account.signedIn ||
          !RegExp(r'^[0-9]{9}$').hasMatch(widget.deviceId)) {
        return const SizedBox.shrink();
      }
      final d = account.device(account.origin, widget.deviceId);
      final p = context.nd;
      return NdCard(
        padding: const EdgeInsets.all(NdSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.sm,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: NdSpace.md,
              runSpacing: NdSpace.sm,
              children: [
                if (d == null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: NdSpace.sm,
                    children: [
                      NdIcon(NdGlyph.link, size: 17, color: p.accentText),
                      const Flexible(
                        child: Text('将本机绑定到当前账号', style: NdTextStyle.label),
                      ),
                    ],
                  )
                else
                  const NdBadge(
                    '已绑定到当前账号（跨 Web/手机/CLI 同步）',
                    tone: NdBadgeTone.green,
                    dot: true,
                  ),
                if (d == null)
                  NdButton(
                    key: const ValueKey('bind-current-host'),
                    glyph: NdGlyph.link,
                    variant: NdButtonVariant.accent,
                    onPressed: _busy ? null : () => _run(_bind),
                    loading: _busy,
                    child: const Text('一键绑定本机'),
                  )
                else
                  Wrap(
                    spacing: NdSpace.sm,
                    runSpacing: NdSpace.sm,
                    children: [
                      if (widget.security)
                        NdButton(
                          glyph: NdGlyph.uploadCloud,
                          size: NdButtonSize.sm,
                          onPressed: _busy
                              ? null
                              : () => _run(() async {
                                  if (d.hasVault &&
                                      !await confirmAccountAction(
                                        context,
                                        '更新云金库',
                                        '使用本机当前的安全密码替换已同步的密码？',
                                        '加密更新',
                                      )) {
                                    return;
                                  }
                                  await account.syncHost(d);
                                  if (context.mounted) {
                                    NdToastOverlay.show(context, '安全密码已加密同步。');
                                  }
                                }),
                          child: Text(d.hasVault ? '更新云密码' : '同步安全密码'),
                        ),
                      NdButton(
                        size: NdButtonSize.sm,
                        onPressed: _busy
                            ? null
                            : () => _run(() => _unbind(context, account, d)),
                        child: const Text('解除绑定'),
                      ),
                    ],
                  ),
              ],
            ),
            if (d == null && widget.security)
              NdCheckbox(
                label: '同时加密同步无人值守密码至云金库',
                value: _sync,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _sync = value),
              ),
            if (_error != null)
              Text(
                _error!.message,
                style: NdTextStyle.caption.copyWith(color: p.dangerText),
              ),
            if (widget.onSecurity != null &&
                (_error?.code == 'security_password_required' ||
                    _error?.code == 'bound_password_required'))
              Align(
                alignment: Alignment.centerLeft,
                child: NdButton(
                  onPressed: widget.onSecurity,
                  glyph: NdGlyph.key,
                  child: const Text('设置安全密码'),
                ),
              ),
          ],
        ),
      );
    },
  );
}

class CloudTags extends StatelessWidget {
  const CloudTags(this.device, {super.key, this.compact = false});
  final CloudDevice device;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    Widget tag(NdGlyph glyph, String label, Color color) => Tooltip(
      message: label,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: NdSpace.xs,
        children: [
          NdIcon(glyph, color: color, size: 14),
          if (!compact)
            Text(label, style: NdTextStyle.caption.copyWith(color: color)),
        ],
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: NdSpace.sm,
      children: [
        tag(NdGlyph.sync, '云同步', p.accentText),
        if (device.hasVault) tag(NdGlyph.lock, '已加密免密', p.greenText),
      ],
    );
  }
}

class CloudActions extends StatelessWidget {
  const CloudActions(this.account, this.device, {super.key});
  final AccountController account;
  final CloudDevice device;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: NdSpace.sm,
    runSpacing: NdSpace.xs,
    children: [
      NdButton(
        glyph: NdGlyph.edit,
        size: NdButtonSize.sm,
        onPressed: () => NdModal.show<void>(
          context,
          builder: (_) => _EditDevice(account, device),
        ),
        child: const Text('编辑云备注与分组'),
      ),
      NdButton(
        glyph: NdGlyph.linkOff,
        size: NdButtonSize.sm,
        onPressed: () async {
          try {
            await _unbind(context, account, device);
          } on AccountFailure catch (e) {
            if (context.mounted) NdToastOverlay.show(context, e.message);
          }
        },
        child: const Text('解除绑定'),
      ),
    ],
  );
}

class _EditDevice extends StatefulWidget {
  const _EditDevice(this.account, this.device);
  final AccountController account;
  final CloudDevice device;
  @override
  State<_EditDevice> createState() => _EditDeviceState();
}

class _EditDeviceState extends State<_EditDevice> {
  late final _alias = TextEditingController(text: widget.device.alias),
      _group = TextEditingController(text: widget.device.group);
  bool _busy = false;
  String? _error;
  @override
  void dispose() {
    _alias.dispose();
    _group.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      await widget.account.patch(widget.device, _alias.text, _group.text);
      if (mounted) Navigator.pop(context);
    } on AccountFailure catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '编辑云设备 · ${widget.device.id}',
    closable: !_busy,
    actions: [
      NdButton(
        variant: NdButtonVariant.accent,
        loading: _busy,
        onPressed: _busy ? null : _save,
        child: const Text('保存'),
      ),
    ],
    child: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: NdSpace.md,
      children: [
        NdInput(controller: _alias, label: '云备注', enabled: !_busy),
        NdInput(controller: _group, label: '设备分组', enabled: !_busy),
        if (_error != null)
          Text(
            _error!,
            style: NdTextStyle.caption.copyWith(color: context.nd.dangerText),
          ),
      ],
    ),
  );
}
