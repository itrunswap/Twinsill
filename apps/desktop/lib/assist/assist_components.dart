part of 'assist_page.dart';

Widget _heading(String title) =>
    Semantics(header: true, child: Text(title, style: NdTextStyle.heading));

class _LocalCard extends StatelessWidget {
  const _LocalCard({
    required this.lan,
    required this.sideBySide,
    required this.inlineCredentials,
    required this.status,
    required this.copy,
    required this.receiver,
    this.settings,
    required this.address,
    required this.password,
    this.access,
    required this.issue,
  });

  final bool lan, sideBySide, inlineCredentials;
  final Widget status, address, password, copy, receiver;
  final Widget? settings, access;
  final String? issue;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final compact = _compactHeight(context);
    final message = issue;
    final notice = message == null
        ? null
        : Tooltip(
            message: message,
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyle.caption.copyWith(color: p.textSecondary),
            ),
          );
    return Container(
      key: const ValueKey('assist-local-card'),
      padding: EdgeInsets.symmetric(
        horizontal: sideBySide ? NdSpace.md : NdSpace.lg,
        vertical: compact ? NdSpace.sm : NdSpace.md,
      ),
      decoration: BoxDecoration(
        color: p.workspaceHighlight,
        border: Border.all(color: p.border),
        borderRadius: BorderRadius.circular(NdRadius.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: compact ? 6 : NdSpace.sm,
        mainAxisAlignment: sideBySide
            ? MainAxisAlignment.spaceBetween
            : MainAxisAlignment.start,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: NdSpace.sm,
            runSpacing: NdSpace.xs,
            children: [
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: NdSpace.sm,
                runSpacing: NdSpace.xs,
                children: [
                  NdIcon(
                    lan ? NdGlyph.lan : NdGlyph.desktop,
                    size: 16,
                    color: p.accentText,
                  ),
                  _heading('允许连接本机'),
                  status,
                ],
              ),
              if (sideBySide)
                receiver
              else
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: NdSpace.sm,
                  runSpacing: NdSpace.xs,
                  children: [copy, ?settings, receiver],
                ),
            ],
          ),
          if (!sideBySide) Divider(height: 1, thickness: 1, color: p.border),
          if (inlineCredentials)
            Row(
              spacing: NdSpace.lg,
              children: [
                Expanded(child: address),
                SizedBox(
                  width: 1,
                  height: 36,
                  child: ColoredBox(color: p.border),
                ),
                Expanded(child: password),
              ],
            )
          else ...[
            address,
            if (sideBySide) Divider(height: 1, thickness: 1, color: p.border),
            password,
          ],
          if (compact &&
              inlineCredentials &&
              !sideBySide &&
              access != null &&
              notice != null)
            Row(
              spacing: NdSpace.sm,
              children: [
                Flexible(child: notice),
                Flexible(flex: 3, child: access!),
              ],
            )
          else ...[
            ?access,
            if (sideBySide && settings != null && notice != null)
              Row(
                spacing: NdSpace.xs,
                children: [
                  Expanded(child: notice),
                  Flexible(child: settings!),
                ],
              )
            else ...[
              ?notice,
              if (sideBySide && settings != null) settings!,
            ],
          ],
          if (sideBySide) copy,
        ],
      ),
    );
  }
}

class _RemoteCard extends StatelessWidget {
  const _RemoteCard({required this.sideBySide, required this.children});

  final bool sideBySide;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final compact = _compactHeight(context);
    final radius = BorderRadius.circular(NdRadius.lg);
    final tight = sideBySide && compact;
    final card = NdCard(
      key: const ValueKey('assist-remote-card'),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? NdSpace.lg : 18,
        vertical: tight
            ? NdSpace.sm
            : compact
            ? NdSpace.md
            : 14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: tight
            ? 6
            : compact
            ? NdSpace.sm
            : NdSpace.md,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            spacing: NdSpace.sm,
            children: [
              Container(
                width: 24,
                height: 24,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.accentSoft,
                  borderRadius: BorderRadius.circular(NdRadius.sm),
                ),
                child: NdIcon(NdGlyph.link, size: 14, color: p.accentText),
              ),
              Expanded(child: _heading('控制其他电脑')),
            ],
          ),
          ...children,
        ],
      ),
    );
    return Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          if (!p.isDark)
            BoxShadow(
              color: p.text.withValues(alpha: .045),
              blurRadius: 14,
              offset: const Offset(0, 4),
            ),
        ],
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: p.isDark ? null : Border.all(color: p.borderStrong),
      ),
      child: card,
    );
  }
}

class _RecentDeviceCard extends StatefulWidget {
  const _RecentDeviceCard({
    super.key,
    required this.device,
    required this.online,
    required this.connected,
    required this.canRequestFiles,
    required this.connect,
  });

  final RecentDevice device;
  final bool? online;
  final bool canRequestFiles, connected;
  final void Function(RecentDevice, DeviceConnectionMode)? connect;

  @override
  State<_RecentDeviceCard> createState() => _RecentDeviceCardState();
}

class _RecentDeviceCardState extends State<_RecentDeviceCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final compact = _compactHeight(context);
    final connect = widget.connect;
    final device = widget.device;
    final display = DeviceDisplayInfo.resolve(device);
    final group = device.group;
    final online = widget.online;
    final control = connect == null
        ? null
        : () => connect(device, DeviceConnectionMode.control);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: NdDeviceActivation(
        onActivate: control,
        child: NdDeviceCard(
          display: display,
          hovered: _hovered,
          compact: compact,
          fallback: group.isEmpty
              ? display.channel
              : '${display.channel} · $group',
          cover: NdDeviceCover(
            os: display.os,
            isLan: display.isLan,
            online: online,
            height: compact ? 54 : 62,
            statusLabel: switch (online) {
              true => '在线',
              false => '离线',
              null => '未知',
            },
            statusTone: online == true
                ? NdBadgeTone.green
                : NdBadgeTone.neutral,
            topTrailing: display.isLan ? const NdDeviceTag('局域网') : null,
          ),
          actions: NdDeviceActivation.shortcut(
            NdQuickConnectCapsule(
              compact: compact,
              returnToSession: widget.connected,
              onControl: control,
              onFiles: connect == null || !widget.canRequestFiles
                  ? null
                  : () => connect(device, DeviceConnectionMode.files),
            ),
          ),
        ),
      ),
    );
  }
}

class _CredentialBox extends StatelessWidget {
  const _CredentialBox({
    required this.label,
    this.trailingLabel,
    required this.value,
    required this.actions,
    required this.stackActions,
    this.valueStyle = NdTextStyle.identifier,
  });

  final Widget label;
  final String? trailingLabel;
  final String value;
  final List<Widget> actions;
  final bool stackActions;
  final TextStyle valueStyle;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final code = FittedBox(
      fit: BoxFit.scaleDown,
      alignment: AlignmentDirectional.centerStart,
      child: Text(
        value,
        maxLines: 1,
        style: valueStyle.copyWith(color: p.text),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 28),
          child: Row(
            spacing: NdSpace.xs,
            children: [
              Expanded(
                child: DefaultTextStyle.merge(
                  style: NdTextStyle.caption.copyWith(color: p.textSecondary),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: label,
                  ),
                ),
              ),
              if (trailingLabel case final hint?) NdBadge(hint),
            ],
          ),
        ),
        if (stackActions && actions.isNotEmpty) ...[
          code,
          Wrap(children: actions),
        ] else
          Row(
            spacing: NdSpace.xs,
            children: [
              Expanded(child: code),
              ...actions,
            ],
          ),
      ],
    );
  }
}

class _AssistField extends StatelessWidget {
  const _AssistField({required this.label, required this.child});
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: NdSpace.xs,
    children: [
      Text(
        label,
        style: NdTextStyle.caption.copyWith(color: context.nd.textSecondary),
      ),
      child,
    ],
  );
}
