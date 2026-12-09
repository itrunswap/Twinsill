import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/device_id.dart';
import '../connection/password_policy.dart';
import '../lan/host_controller.dart';
import '../lan/native_desktop.dart';
import '../lan/session_tools.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../wall/wall_session.dart';
import 'device_history.dart';
import 'lan_discovery.dart';

enum DeviceConnectionMode { control, view, wall, files }

class DevicesPage extends StatefulWidget {
  const DevicesPage({
    super.key,
    required this.host,
    required this.devices,
    required this.presence,
    required this.onAdd,
    required this.onConnect,
    required this.onAction,
    this.discovered = const [],
    this.sessionFor,
    this.fileConnected,
    this.canRequestFiles = false,
    this.connecting = false,
  });

  final HostController? host;
  final List<RecentDevice> devices;
  final List<DiscoveredLanDevice> discovered;
  final String? Function(RecentDevice) presence;
  final VoidCallback onAdd;
  final void Function(RecentDevice, DeviceConnectionMode) onConnect;
  final void Function(RecentDevice, RecentAction) onAction;
  final WallSession? Function(RecentDevice)? sessionFor;
  final bool Function(RecentDevice)? fileConnected;
  final bool canRequestFiles, connecting;

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  static const _listWidth = 300.0;
  static const _detailMinimum = 200.0;
  final _query = TextEditingController();
  SessionTarget? _selected;
  bool _showDetails = false;
  bool _showAllRecent = false;

  bool get _localOnline =>
      widget.host?.endpoint != null || widget.host?.directoryStatus == 'online';

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _select(SessionTarget? target) => setState(() {
    _selected = target;
    _showDetails = true;
  });

  Future<void> _copy(String value, String confirmation) async {
    final notice = NdToastOverlay.notifier(context);
    try {
      await Clipboard.setData(ClipboardData(text: value));
      notice(confirmation);
    } on PlatformException {
      notice('系统无法访问剪贴板。');
    } on MissingPluginException {
      notice('系统无法访问剪贴板。');
    }
  }

  List<_DeviceEntry> _entries() {
    final nearby = {
      for (final item in widget.discovered)
        if (item.endpoint != widget.host?.endpoint) item.target: item,
    };
    final recent = <SessionTarget, _DeviceEntry>{};
    for (final device in widget.devices) {
      final target = recentTarget(device);
      if (widget.host?.isLocalDevice(device) == true) {
        nearby.remove(target);
        continue;
      }
      recent.putIfAbsent(
        target,
        () => _DeviceEntry(device, nearby.remove(target), recorded: true),
      );
    }
    return [
      ...recent.values,
      for (final found in nearby.values)
        _DeviceEntry(found.asTarget(), found, recorded: false),
    ];
  }

  bool _matches(Iterable<String?> searchable) {
    final input = _query.text.trim().toLowerCase();
    if (input.isEmpty) return true;
    final value = searchable.whereType<String>().join(' ').toLowerCase();
    return input.split(RegExp(r'\s+')).every(value.contains);
  }

  WallSession? _sessionFor(_DeviceEntry entry) =>
      widget.sessionFor?.call(entry.device);

  bool _fileConnected(_DeviceEntry entry) =>
      widget.fileConnected?.call(entry.device) == true;

  NdBadge? _sessionBadge(WallSession? session) => switch (session?.inWindow) {
    true => const NdBadge('远控中', tone: NdBadgeTone.green),
    false => const NdBadge('屏幕墙', tone: NdBadgeTone.blue),
    null => null,
  };

  String _status(_DeviceEntry entry, WallSession? session) {
    if (entry.nearby != null ||
        session?.ready == true ||
        _fileConnected(entry) ||
        widget.presence(entry.device) == '上次查询在线') {
      return '在线';
    }
    return widget.presence(entry.device) == '上次查询离线' ? '离线' : '未知';
  }

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final localName = _localName;
    final showLocal = _matches([
      localName,
      '本设备 本机',
      host?.directoryDevice,
      host?.endpoint,
    ]);
    final entries = _entries()
        .where(
          (entry) => _matches([
            entry.name,
            entry.device.address,
            entry.device.endpoint,
            entry.device.group,
            entry.nearby?.label,
            entry.system,
          ]),
        )
        .toList();
    final active =
        entries.where((entry) => entry.target == _selected).firstOrNull ??
        (showLocal ? null : entries.firstOrNull);
    final empty = !showLocal && active == null;
    return LayoutBuilder(
      builder: (context, bounds) {
        final split = bounds.maxWidth >= _listWidth + _detailMinimum;
        final list = _list(context, localName, showLocal, entries, active);
        final details = empty
            ? Center(
                child: Text(
                  '没有匹配的设备。',
                  style: NdTextStyle.body.copyWith(color: context.nd.textMuted),
                ),
              )
            : active == null
            ? _localDetails(context, localName)
            : _remoteDetails(active);
        if (!split) {
          return !_showDetails || empty
              ? list
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        NdSpace.lg,
                        NdSpace.sm,
                        NdSpace.lg,
                        0,
                      ),
                      child: NdButton(
                        variant: NdButtonVariant.ghost,
                        glyph: NdGlyph.back,
                        onPressed: () => setState(() => _showDetails = false),
                        child: const Text('返回设备列表'),
                      ),
                    ),
                    Expanded(child: details),
                  ],
                );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(width: _listWidth, child: list),
            VerticalDivider(width: 1, thickness: 1, color: context.nd.border),
            Expanded(child: details),
          ],
        );
      },
    );
  }

  Widget _list(
    BuildContext context,
    String localName,
    bool showLocal,
    List<_DeviceEntry> entries,
    _DeviceEntry? active,
  ) {
    final localAddress = widget.host?.directoryDevice ?? widget.host?.endpoint;
    final recent = <_DeviceEntry>[];
    final mine = <_DeviceEntry>[];
    for (final entry in entries) {
      if (entry.trusted || entry.nearby != null) {
        mine.add(entry);
      } else if (entry.recorded) {
        recent.add(entry);
      }
    }
    final canExpand = _query.text.trim().isEmpty && recent.length > 6;
    final shown = canExpand && !_showAllRecent ? recent.take(6) : recent;
    final online = mine
        .where((entry) => _status(entry, _sessionFor(entry)) == '在线')
        .length;
    return ColoredBox(
      color: context.nd.bgSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.sm,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              NdSpace.md,
              NdSpace.lg,
              NdSpace.md,
              0,
            ),
            child: Row(
              spacing: NdSpace.sm,
              children: [
                Expanded(
                  child: NdSearchInput(
                    key: const ValueKey('devices-search'),
                    controller: _query,
                    hint: '搜索设备、ID 或 IP',
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                NdButton(
                  variant: NdButtonVariant.accent,
                  glyph: NdGlyph.add,
                  onPressed: widget.connecting ? null : widget.onAdd,
                  child: const Text('添加'),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              key: const PageStorageKey('device-list'),
              padding: const EdgeInsets.fromLTRB(
                NdSpace.sm,
                NdSpace.xs,
                NdSpace.sm,
                NdSpace.lg,
              ),
              children: [
                if (recent.isNotEmpty) ...[
                  const _DeviceGroupHeader('最近连接'),
                  for (final entry in shown)
                    _remoteRow(entry, active, group: 'recent'),
                  if (canExpand)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: NdButton(
                        size: NdButtonSize.sm,
                        variant: NdButtonVariant.ghost,
                        onPressed: () =>
                            setState(() => _showAllRecent = !_showAllRecent),
                        child: Text(
                          _showAllRecent ? '收起' : '查看全部 ${recent.length} 项',
                        ),
                      ),
                    ),
                ],
                if (showLocal || mine.isNotEmpty) ...[
                  _DeviceGroupHeader(
                    '我的设备',
                    count:
                        '${online + (showLocal && _localOnline ? 1 : 0)}/${mine.length + (showLocal ? 1 : 0)}',
                  ),
                  if (showLocal)
                    _DeviceListItem(
                      key: const ValueKey('device-local'),
                      name: localName,
                      icon: _systemIcon(Platform.operatingSystem),
                      subtitle: localAddress == null
                          ? null
                          : formatDeviceId(localAddress),
                      online: _localOnline,
                      selected: active == null,
                      local: true,
                      onSelect: () => _select(null),
                    ),
                  for (final entry in mine)
                    _remoteRow(entry, active, group: 'mine'),
                ],
                if (!showLocal && entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(NdSpace.md),
                    child: Text(
                      '没有匹配的设备。',
                      style: NdTextStyle.body.copyWith(
                        color: context.nd.textMuted,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _remoteRow(
    _DeviceEntry entry,
    _DeviceEntry? active, {
    required String group,
  }) {
    final session = _sessionFor(entry);
    return ListenableBuilder(
      key: ValueKey((group, entry.target)),
      listenable: session ?? const AlwaysStoppedAnimation(null),
      builder: (context, _) => _DeviceListItem(
        name: entry.name,
        icon: _systemIcon(entry.nearby?.os),
        subtitle: [
          entry.system,
          formatDeviceId(entry.code),
        ].whereType<String>().join(' · '),
        online: _status(entry, session) == '在线',
        selected: active?.target == entry.target,
        onSelect: () => _select(entry.target),
        sessionBadge: _sessionBadge(session),
        fileConnected: _fileConnected(entry),
      ),
    );
  }

  Widget _localDetails(BuildContext context, String name) {
    final host = widget.host;
    final byId =
        host?.settings.idReceiveDisabled == false &&
        host?.directoryDevice != null;
    final code = byId ? host?.directoryDevice : host?.endpoint;
    final mode = host?.passwordMode(byId);
    final temporary = mode == ConnectionPasswordMode.security
        ? null
        : byId
        ? host?.directoryCode
        : host?.code;
    final invitation = switch ((code, temporary, mode)) {
      (final String target, final String password, _) => '$target\n$password',
      (final String target, _, ConnectionPasswordMode.security) => target,
      _ => null,
    };
    return _details([
      _DeviceTitle(
        name: name,
        status: const NdBadge('本设备', tone: NdBadgeTone.blue),
      ),
      NdCard(
        filled: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: NdSpace.sm,
          children: [
            _DeviceCode(
              label: byId || code == null ? '设备代码' : '局域网地址',
              value: code,
              onCopy: code == null ? null : () => _copy(code, '已复制本机连接地址。'),
            ),
            Row(
              spacing: NdSpace.sm,
              children: [
                Expanded(
                  child: Text(
                    '连接模式',
                    style: NdTextStyle.body.copyWith(
                      color: context.nd.textSecondary,
                    ),
                  ),
                ),
                NdBadge(mode?.shortLabel ?? '待就绪'),
              ],
            ),
          ],
        ),
      ),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: NdButton(
          variant: NdButtonVariant.accent,
          size: NdButtonSize.lg,
          glyph: NdGlyph.copy,
          onPressed: invitation == null
              ? null
              : () => _copy(invitation, '已复制邀请信息。'),
          child: const Text('复制邀请信息'),
        ),
      ),
      switch (host?.peer) {
        final peer? => NdSectionCard(
          title: '正在访问本机',
          filled: true,
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: NdSpace.sm,
            runSpacing: NdSpace.sm,
            children: [
              Text(
                formatDeviceId(peer),
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.body.merge(NdTextStyle.tnum),
              ),
              NdBadge(
                host!.incomingById ? '设备 ID' : '局域网',
                tone: NdBadgeTone.blue,
              ),
              NdButton(
                variant: NdButtonVariant.danger,
                glyph: NdGlyph.linkOff,
                onPressed: host.revoke,
                child: const Text('断开'),
              ),
            ],
          ),
        ),
        null => DefaultTextStyle.merge(
          style: NdTextStyle.body.copyWith(color: context.nd.textMuted),
          child: const Wrap(
            spacing: NdSpace.sm,
            children: [Text('正在访问本机'), Text('当前没有连入的会话。')],
          ),
        ),
      },
    ]);
  }

  Widget _remoteDetails(_DeviceEntry entry) {
    final session = _sessionFor(entry);
    return ListenableBuilder(
      listenable: session ?? const AlwaysStoppedAnimation(null),
      builder: (context, _) {
        final device = entry.device;
        final status = _status(entry, session);
        final terminal = session == null
            ? null
            : SessionToolActions(context, session);
        final idle = !widget.connecting && session?.handoff != true;
        final onWall = session != null && !session.inWindow;
        VoidCallback connect(DeviceConnectionMode mode) =>
            () => widget.onConnect(device, mode);
        final actions = <Widget>[
          _connectionButton(
            session == null ? '远程控制' : '聚焦远控',
            NdGlyph.mouse,
            idle ? connect(DeviceConnectionMode.control) : null,
            primary: true,
          ),
          if (session?.inWindow != true)
            _connectionButton(
              '仅观看',
              NdGlyph.eye,
              idle ? connect(DeviceConnectionMode.view) : null,
            ),
          _connectionButton(
            onWall ? '查看屏幕墙' : '加入屏幕墙',
            NdGlyph.wall,
            idle ? connect(DeviceConnectionMode.wall) : null,
          ),
          _connectionButton(
            '文件传输',
            NdGlyph.folder,
            !widget.connecting && widget.canRequestFiles
                ? connect(DeviceConnectionMode.files)
                : null,
          ),
        ];
        return _details([
          _DeviceTitle(
            name: entry.name,
            status: NdBadge(
              status,
              dot: true,
              tone: status == '在线' ? NdBadgeTone.green : NdBadgeTone.neutral,
            ),
            badges: [
              NdBadge(
                device.origin == null ? '局域网' : '设备 ID',
                tone: NdBadgeTone.blue,
              ),
              if (entry.trusted) const NdBadge('已信任', tone: NdBadgeTone.green),
              ?_sessionBadge(session),
              if (_fileConnected(entry))
                const NdBadge('文件已连', tone: NdBadgeTone.blue),
              if (session != null &&
                  session.ready &&
                  session.info.route != null)
                NdBadge(
                  '${session.routeLabel} · ${session.rttLabel}',
                  mono: true,
                ),
              if (device.group.isNotEmpty) NdBadge(device.group),
            ],
          ),
          NdCard(
            filled: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: NdSpace.xs,
              children: [
                _DeviceCode(
                  label: device.origin == null ? '局域网地址' : '设备代码',
                  value: entry.code,
                  onCopy: () => _copy(entry.code, '已复制设备地址。'),
                ),
                if (entry.system case final system?)
                  Text(
                    system,
                    style: NdTextStyle.caption.copyWith(
                      color: context.nd.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: NdSpace.sm,
            children: [
              const Text('基础连接', style: NdTextStyle.heading),
              LayoutBuilder(
                builder: (context, box) {
                  final columns = ((box.maxWidth + NdSpace.sm) / 116)
                      .floor()
                      .clamp(1, actions.length);
                  final width =
                      (box.maxWidth - (columns - 1) * NdSpace.sm) / columns;
                  return Wrap(
                    spacing: NdSpace.sm,
                    runSpacing: NdSpace.sm,
                    children: [
                      for (final action in actions)
                        SizedBox(width: width.clamp(0.0, 128.0), child: action),
                    ],
                  );
                },
              ),
            ],
          ),
          if (entry.recorded || session != null)
            NdSectionCard(
              title: '管理设备',
              filled: true,
              child: Wrap(
                spacing: NdSpace.sm,
                runSpacing: NdSpace.sm,
                children: [
                  if (entry.recorded) ...[
                    _manage(entry, RecentAction.rename, '编辑别名'),
                    _manage(entry, RecentAction.group, '修改分组'),
                    if (device.origin != null)
                      _manage(entry, RecentAction.presence, '查询在线状态'),
                    if (device.remembered)
                      _manage(entry, RecentAction.forget, '忘记密码'),
                    _manage(entry, RecentAction.remove, '移除记录', danger: true),
                  ],
                  if (terminal?.hasTerminal == true)
                    NdButton(
                      variant: NdButtonVariant.ghost,
                      size: NdButtonSize.sm,
                      glyph: NdGlyph.terminal,
                      onPressed: idle ? terminal!.terminal : null,
                      child: const Text('远程终端'),
                    ),
                  if (session != null)
                    _manage(
                      entry,
                      RecentAction.disconnect,
                      '断开会话',
                      danger: true,
                    ),
                ],
              ),
            ),
        ]);
      },
    );
  }

  Widget _manage(
    _DeviceEntry entry,
    RecentAction action,
    String label, {
    bool danger = false,
  }) => NdButton(
    variant: danger ? NdButtonVariant.danger : NdButtonVariant.ghost,
    size: NdButtonSize.sm,
    onPressed: () => widget.onAction(entry.device, action),
    child: Text(label),
  );

  Widget _connectionButton(
    String label,
    NdGlyph icon,
    VoidCallback? onPressed, {
    bool primary = false,
  }) {
    final p = context.nd;
    return NdButton(
      variant: primary ? NdButtonVariant.accent : NdButtonVariant.ghost,
      height: 80,
      padding: const EdgeInsets.all(NdSpace.sm),
      expand: true,
      onPressed: onPressed,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: NdSpace.sm,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: primary ? p.accentFg.withValues(alpha: .16) : p.accentSoft,
              borderRadius: BorderRadius.circular(NdRadius.filled),
            ),
            child: SizedBox.square(
              dimension: 36,
              child: NdIcon(
                icon,
                size: 20,
                color: primary ? p.accentFg : p.accentText,
              ),
            ),
          ),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyle.button,
          ),
        ],
      ),
    );
  }

  Widget _details(List<Widget> children) => SingleChildScrollView(
    key: PageStorageKey(('device-details', _selected)),
    padding: const EdgeInsets.all(NdSpace.xxl),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: NdSpace.lg,
      children: children,
    ),
  );

  static String get _localName {
    try {
      return Platform.localHostname;
    } on OSError {
      return '这台电脑';
    }
  }
}

final class _DeviceEntry {
  const _DeviceEntry(this.device, this.nearby, {required this.recorded});
  final RecentDevice device;
  final DiscoveredLanDevice? nearby;
  final bool recorded;

  SessionTarget get target => recentTarget(device);
  bool get trusted => device.identity?.isNotEmpty == true;
  String get name => formatDeviceId(
    device.label == device.endpoint ? nearby?.label ?? code : device.label,
  );
  String get code => device.origin == null ? device.endpoint : device.address;
  String? get system => nearby?.system;
}

NdGlyph _systemIcon(String? os) => switch (os) {
  'windows' => NdGlyph.windows,
  'macos' => NdGlyph.laptop,
  'linux' => NdGlyph.terminal,
  _ => NdGlyph.desktop,
};

class _DeviceGroupHeader extends StatelessWidget {
  const _DeviceGroupHeader(this.label, {this.count});
  final String label;
  final String? count;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      NdSpace.sm,
      NdSpace.sm,
      NdSpace.sm,
      NdSpace.xs,
    ),
    child: Row(
      spacing: NdSpace.sm,
      children: [
        Text(label, style: NdTextStyle.heading),
        if (count case final total?) NdBadge(total, mono: true),
      ],
    ),
  );
}

class _DeviceListItem extends StatelessWidget {
  const _DeviceListItem({
    super.key,
    required this.name,
    required this.icon,
    required this.subtitle,
    required this.online,
    required this.selected,
    required this.onSelect,
    this.local = false,
    this.sessionBadge,
    this.fileConnected = false,
  });

  final String name;
  final NdGlyph icon;
  final String? subtitle;
  final bool online, selected, local;
  final Widget? sessionBadge;
  final bool fileConnected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    const radius = BorderRadius.all(Radius.circular(NdRadius.md));
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: NdTappable(
        selected: selected,
        onPressed: onSelect,
        builder: (context, states) => DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: radius,
            color: selected
                ? p.bgActive
                : states.contains(WidgetState.hovered)
                ? p.bgHover
                : NexDeskPalette.clear,
            border: Border.all(
              color: states.contains(WidgetState.focused)
                  ? p.borderFocus
                  : NexDeskPalette.clear,
              strokeAlign: BorderSide.strokeAlignOutside,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: NdSpace.sm,
              vertical: NdSpace.xs,
            ),
            child: Row(
              spacing: NdSpace.sm,
              children: [
                NdStatusDot(color: online ? p.green : p.iconMuted),
                NdIcon(
                  icon,
                  size: 16,
                  color: online ? p.accentText : p.iconMuted,
                ),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyle.label,
                      ),
                      if (subtitle case final detail? when detail.isNotEmpty)
                        Text(
                          detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyle.caption
                              .merge(NdTextStyle.tnum)
                              .copyWith(color: p.textSecondary),
                        ),
                    ],
                  ),
                ),
                if (local) const NdBadge('本设备', tone: NdBadgeTone.blue),
                ?sessionBadge,
                if (fileConnected)
                  const NdBadge('文件已连', tone: NdBadgeTone.blue),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DeviceTitle extends StatelessWidget {
  const _DeviceTitle({
    required this.name,
    required this.status,
    this.badges = const [],
  });
  final String name;
  final Widget status;
  final List<Widget> badges;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: NdSpace.sm,
    children: [
      Row(
        spacing: NdSpace.sm,
        children: [
          Expanded(
            child: Text(
              name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyle.title.merge(NdTextStyle.tnum),
            ),
          ),
          status,
        ],
      ),
      if (badges.isNotEmpty)
        Wrap(spacing: NdSpace.sm, runSpacing: NdSpace.xs, children: badges),
    ],
  );
}

class _DeviceCode extends StatelessWidget {
  const _DeviceCode({
    required this.label,
    required this.value,
    required this.onCopy,
  });
  final String label;
  final String? value;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final caption = Text(
      label,
      style: NdTextStyle.body.copyWith(color: p.textSecondary),
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        final inline = bounds.maxWidth >= 256;
        final content = Row(
          spacing: NdSpace.xs,
          children: [
            Expanded(
              child: Text(
                formatDeviceId(value ?? '—'),
                textAlign: inline ? TextAlign.end : TextAlign.start,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.identifier.copyWith(color: p.text),
              ),
            ),
            NdIconButton(
              tooltip: '复制$label',
              glyph: NdGlyph.copy,
              size: NdButtonSize.sm,
              onPressed: onCopy,
            ),
          ],
        );
        return inline
            ? Row(
                spacing: NdSpace.md,
                children: [
                  caption,
                  Expanded(child: content),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [caption, content],
              );
      },
    );
  }
}
