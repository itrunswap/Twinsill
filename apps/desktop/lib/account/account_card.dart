import 'dart:convert';

import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'account_controller.dart';

class AccountCard extends StatelessWidget {
  const AccountCard(this.account, {super.key, this.compact = false});
  final AccountController account;
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: account,
    builder: (context, _) {
      final p = context.nd;
      const guest = '登录账号 · 跨端同步设备';
      final label = account.signedIn ? account.name : guest;
      final avatar = account.signedIn
          ? Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: p.accentSoft,
                  ),
                  child: Text(
                    label.characters.firstOrNull?.toUpperCase() ?? 'T',
                    style: NdTextStyle.label.copyWith(color: p.accentText),
                  ),
                ),
                Positioned(
                  right: -1,
                  bottom: 0,
                  child: NdStatusDot(
                    color: account.online ? p.green : p.textMuted,
                  ),
                ),
              ],
            )
          : NdIcon(NdGlyph.sync, size: 17, color: p.accentText);
      return Tooltip(
        message: account.signedIn
            ? '${account.email} · ${account.online ? '云同步在线' : '等待同步'}'
            : guest,
        child: NdTappable(
          key: const ValueKey('account-card'),
          semanticLabel: label,
          onPressed: () {
            if (account.origin == null) {
              NdToastOverlay.show(context, '请先在网络设置中配置目录服务。');
              return;
            }
            NdModal.show<void>(
              context,
              builder: (_) => _AccountDialog(account),
              barrierDismissible: false,
            );
          },
          builder: (context, states) => Container(
            height: account.signedIn ? 46 : 36,
            padding: const EdgeInsets.symmetric(horizontal: NdSpace.sm),
            decoration: BoxDecoration(
              color: states.contains(WidgetState.hovered)
                  ? p.bgHover
                  : p.bgCard,
              border: Border.all(
                color: states.contains(WidgetState.focused)
                    ? p.borderFocus
                    : p.border,
              ),
              borderRadius: BorderRadius.circular(NdRadius.md),
            ),
            child: compact
                ? Center(child: avatar)
                : Row(
                    spacing: NdSpace.sm,
                    children: [
                      avatar,
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              (account.signedIn
                                      ? NdTextStyle.label
                                      : NdTextStyle.caption)
                                  .copyWith(color: p.text),
                        ),
                      ),
                      if (account.signedIn)
                        NdBadge(account.plan, tone: NdBadgeTone.blue),
                    ],
                  ),
          ),
        ),
      );
    },
  );
}

class _AccountDialog extends StatefulWidget {
  const _AccountDialog(this.account);
  final AccountController account;
  @override
  State<_AccountDialog> createState() => _AccountDialogState();
}

class _AccountDialogState extends State<_AccountDialog> {
  final _email = TextEditingController(),
      _name = TextEditingController(),
      _password = TextEditingController(),
      _invite = TextEditingController(),
      _code = TextEditingController();
  AccountController get account => widget.account;
  late final _origin = account.origin;
  late final _userId = account.userId;
  bool _register = false, _busy = false, _approval = false;
  String? _registration, _error;
  AccountData? _challenge;

  @override
  void initState() {
    super.initState();
    if (_userId == null) _load();
  }

  @override
  void dispose() {
    for (final controller in [_email, _name, _password, _invite, _code]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on AccountFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _load() => _run(() async {
    _registration = await account.config();
  });
  void _submit() => _run(() async {
    if (_email.text.trim().isEmpty ||
        utf8.encode(_password.text).length < 8 ||
        _register &&
            (_name.text.trim().isEmpty ||
                _registration == 'invite' && _invite.text.trim().isEmpty)) {
      setState(() => _error = '请填写必要信息，登录密码至少需要 8 个 UTF-8 字节。');
      return;
    }
    await account.authenticate(
      email: _email.text,
      password: _password.text,
      name: _register ? _name.text : null,
      invite: _register && _registration == 'invite' ? _invite.text : null,
    );
    if (mounted) {
      _password.clear();
      Navigator.pop(context);
    }
  });

  void _authorize() => _run(() async {
    final challenge = _challenge;
    if (challenge == null) {
      _challenge = await account.lookup(_code.text);
    } else {
      await account.approve(challenge);
      if (!mounted) return;
      NdToastOverlay.show(context, '已批准该设备登录。');
      Navigator.pop(context);
    }
  });

  NdInput _input(
    String key,
    String label,
    TextEditingController controller, {
    bool secret = false,
    VoidCallback? submit,
  }) => NdInput(
    fieldKey: ValueKey('account-$key'),
    label: label,
    controller: controller,
    enabled: !_busy,
    obscureText: secret,
    autocorrect: false,
    enableSuggestions: false,
    keyboardType: key == 'email' ? TextInputType.emailAddress : null,
    onSubmitted: submit == null ? null : (_) => submit(),
  );

  NdButton _action(
    String text,
    VoidCallback callback, {
    bool primary = false,
    NdGlyph? glyph,
  }) => NdButton(
    variant: primary ? NdButtonVariant.accent : NdButtonVariant.secondary,
    onPressed: _busy ? null : callback,
    loading: primary && _busy,
    glyph: glyph,
    child: Text(text),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: account,
    builder: (context, _) {
      final p = context.nd;
      if (_origin != account.origin ||
          _userId != null && _userId != account.userId) {
        return const NdModal(title: '账号状态已变更', child: Text('请关闭窗口后重试。'));
      }
      final signedIn = _userId != null;
      final challenge = _challenge;
      final profile = account.user;
      final total = profile?['plan_tier'] == 'unlimited'
          ? '不限'
          : profile?['max_devices'] ?? '—';
      final registerable = _registration == 'invite' || _registration == 'open';
      return NdModal(
        title: signedIn
            ? (_approval ? '批准其他设备登录' : '账号详情')
            : (_register ? '注册账号' : '登录账号'),
        closable: !_busy,
        badge: signedIn ? NdBadge(account.plan, tone: NdBadgeTone.blue) : null,
        actions: !signedIn
            ? [
                if (_registration == null)
                  _action('重新加载', _load)
                else ...[
                  if (registerable)
                    _action(_register ? '返回登录' : '注册账号', () {
                      setState(() {
                        _register = !_register;
                        _error = null;
                        _password.clear();
                      });
                    }),
                  _action(_register ? '注册并登录' : '登录', _submit, primary: true),
                ],
              ]
            : _approval
            ? [
                _action('取消', () {
                  setState(() {
                    _approval = false;
                    _challenge = null;
                    _code.clear();
                    _error = null;
                  });
                }),
                _action(
                  challenge == null ? '查询设备' : '确认批准',
                  _authorize,
                  primary: true,
                ),
              ]
            : [
                _action(
                  '退出登录',
                  () => _run(() async {
                    await account.logout();
                    if (context.mounted) Navigator.pop(context);
                  }),
                ),
                _action(
                  '批准其他设备登录',
                  () {
                    setState(() => _approval = true);
                  },
                  primary: true,
                  glyph: NdGlyph.key,
                ),
              ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.md,
          children: [
            Row(
              spacing: NdSpace.sm,
              children: [
                NdIcon(NdGlyph.link, size: 15, color: p.textMuted),
                Expanded(
                  child: Text(
                    _origin ?? '',
                    style: NdTextStyle.caption.copyWith(color: p.textSecondary),
                  ),
                ),
              ],
            ),
            if (!signedIn) ...[
              if (_registration == null && _busy) const Text('正在获取登录设置…'),
              if (_registration != null) ...[
                _input('email', '邮箱', _email),
                if (_register) _input('name', '昵称', _name),
                _input(
                  'password',
                  '登录密码',
                  _password,
                  secret: true,
                  submit: _submit,
                ),
                if (_register && _registration == 'invite')
                  _input('invite', '邀请码', _invite, submit: _submit),
                if (!registerable) const Text('当前目录已关闭注册。'),
                if (_register)
                  Text(
                    '登录密码用于解锁云金库，请妥善保管。',
                    style: NdTextStyle.caption.copyWith(color: p.textSecondary),
                  ),
              ],
            ] else if (!_approval) ...[
              Text(account.name, style: NdTextStyle.heading),
              Text(account.email),
              Wrap(
                spacing: NdSpace.sm,
                runSpacing: NdSpace.sm,
                children: [
                  NdBadge(
                    account.online ? '云同步在线' : '等待同步',
                    dot: true,
                    tone: account.online
                        ? NdBadgeTone.green
                        : NdBadgeTone.neutral,
                  ),
                  NdBadge('已绑定 ${profile?['bound_devices'] ?? '—'} / $total'),
                  NdBadge(
                    profile?['ai_enabled'] == true ? 'AI 权益已开启' : 'AI 权益未开启',
                  ),
                ],
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: _action(
                  '刷新设备',
                  () => _run(account.refresh),
                  glyph: NdGlyph.refresh,
                ),
              ),
            ] else if (challenge == null) ...[
              _input('code', '输入其他设备上的 8 位授权码', _code, submit: _authorize),
            ] else ...[
              Text(
                challenge['client_label'] as String,
                style: NdTextStyle.heading,
              ),
              Text(
                '${challenge['kind'] == 'cli_device' ? '命令行' : '浏览器'} · ${challenge['user_code']}',
              ),
              const Text('请核对设备名和授权码。批准后，该设备可登录当前账号并解锁云金库。'),
            ],
            if (_error != null)
              Text(
                _error!,
                style: NdTextStyle.body.copyWith(color: p.dangerText),
              ),
          ],
        ),
      );
    },
  );
}
