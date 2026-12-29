import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../account/account_controller.dart';
import '../account/device_actions.dart';
import '../connection/device_id.dart';
import '../connection/password_policy.dart';
import '../lan/host_controller.dart';
import '../lan/native_desktop.dart';
import '../lan/session_tools.dart';
import '../session/cascading_menu.dart';
import '../settings/workspace_preferences.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../wall/wall_session.dart';
import 'device_history.dart';
import 'device_identity.dart';
import 'lan_discovery.dart';

part 'devices_components.dart';
part 'wake_dialogs.dart';
part 'devices_workbench.dart';

enum DeviceConnectionMode { control, view, wall, files }

enum _DeviceFilter {
  all('全部'),
  online('在线'),
  lan('局域网');

  const _DeviceFilter(this.label);
  final String label;
}

class DevicesPage extends StatefulWidget {
  const DevicesPage({
    super.key,
    this.account,
    required this.host,
    required this.devices,
    required this.presence,
    this.presenceDetail,
    required this.onAdd,
    required this.onConnect,
    required this.onAction,
    this.layout = DevicesLayout.split,
    this.discovered = const [],
    this.liveIdentities = const {},
    this.sessionFor,
    this.onExternalWall,
    this.fileConnected,
    this.canRequestFiles = false,
    this.connecting = false,
  });

  final DevicesLayout layout;
  final AccountController? account;
  final HostController? host;
  final List<RecentDevice> devices;
  final List<DiscoveredLanDevice> discovered;
  final Map<SessionTarget, LiveDeviceIdentity> liveIdentities;
  final bool? Function(RecentDevice) presence;
  final String? Function(RecentDevice)? presenceDetail;
  final VoidCallback onAdd;
  final void Function(RecentDevice, DeviceConnectionMode) onConnect;
  final void Function(RecentDevice, RecentAction) onAction;
  final WallSession? Function(RecentDevice)? sessionFor;
  final bool Function(RecentDevice)? onExternalWall;
  final bool Function(RecentDevice)? fileConnected;
  final bool canRequestFiles, connecting;

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  static const _listWidth = 248.0;
  static const _detailMinimum = 200.0;
  final _query = TextEditingController();
  _DeviceFilter _filter = _DeviceFilter.all;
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
    final account = widget.account;
    final devices = account?.merge(widget.devices) ?? widget.devices;
    final local = {for (final d in widget.devices) recentTarget(d)};
    for (final device in devices) {
      final target = recentTarget(device);
      if (widget.host?.isLocalDevice(device) == true) {
        nearby.remove(target);
        continue;
      }
      recent.putIfAbsent(
        target,
        () => _DeviceEntry(
          device,
          nearby.remove(target),
          recorded: local.contains(target),
          cloud: account?.device(device.origin, device.address),
          live: widget.liveIdentities[target],
        ),
      );
    }
    return [
      ...recent.values,
      for (final found in nearby.values)
        _DeviceEntry(
          found.asTarget(),
          found,
          recorded: false,
          live: widget.liveIdentities[found.target],
        ),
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

  Listenable _sessionChanges(Iterable<_DeviceEntry> entries) =>
      Listenable.merge(
        entries.map(_sessionFor).whereType<WallSession>().toList(),
      );

  bool _fileConnected(_DeviceEntry entry) =>
      widget.fileConnected?.call(entry.device) == true;

  bool _external(_DeviceEntry entry) =>
      widget.onExternalWall?.call(entry.device) == true;

  NdBadge? _sessionBadge(_DeviceEntry entry, WallSession? session) =>
      switch (session?.inDeck) {
        true => const NdBadge('会话中', tone: NdBadgeTone.green),
        false => const NdBadge('屏幕墙', tone: NdBadgeTone.blue),
        null when _external(entry) => const NdBadge(
          '屏幕墙',
          tone: NdBadgeTone.blue,
        ),
        null => null,
      };

  String _status(_DeviceEntry entry, WallSession? session) {
    if (entry.nearby != null ||
        _external(entry) ||
        session?.inDeck == true ||
        session?.ready == true ||
        _fileConnected(entry)) {
      return '在线';
    }
    return switch (entry.cloud?.online ?? widget.presence(entry.device)) {
      true => '在线',
      false => '离线',
      _ => '未知',
    };
  }

  bool _online(_DeviceEntry entry) =>
      _status(entry, _sessionFor(entry)) == '在线';

  bool _lan(_DeviceEntry entry) =>
      entry.device.origin == null || entry.nearby != null;

  NdSearchInput _search() => NdSearchInput(
    key: const ValueKey('devices-search'),
    controller: _query,
    hint: '搜索设备、ID 或 IP',
    onChanged: (_) => setState(() {}),
  );

  NdFilterPill _pill(_DeviceFilter filter, {int? count}) => NdFilterPill(
    key: ValueKey('devices-filter-${filter.name}'),
    label: filter.label,
    count: count,
    selected: _filter == filter,
    onPressed: () => setState(() => _filter = filter),
  );

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final fullWidth = widget.layout == DevicesLayout.list;
    final localName = _localName;
    final matchesLocal = _matches([
      localName,
      '本设备 本机',
      host?.directoryDevice,
      host?.endpoint,
    ]);
    final showLocal =
        matchesLocal &&
        switch (_filter) {
          _DeviceFilter.all => true,
          _DeviceFilter.online => _localOnline,
          _DeviceFilter.lan => _query.text.trim().isNotEmpty,
        };
    final matches = _entries()
        .where(
          (entry) => _matches([
            entry.name,
            entry.device.address,
            entry.device.endpoint,
            entry.device.group,
            entry.nearby?.label,
            entry.display.hostName,
            entry.display.code,
            entry.system,
          ]),
        )
        .toList();
    // A session may become ready while its row is hidden by the online filter.
    return ListenableBuilder(
      listenable: fullWidth || _filter == _DeviceFilter.online
          ? _sessionChanges(matches)
          : const AlwaysStoppedAnimation(null),
      builder: (context, _) {
        final entries = switch (_filter) {
          _DeviceFilter.all => matches,
          _DeviceFilter.online => matches.where(_online).toList(),
          _DeviceFilter.lan => matches.where(_lan).toList(),
        };
        if (fullWidth) {
          return _DeviceWorkbench(
            entries: entries,
            onAdd: widget.connecting ? null : widget.onAdd,
            localBanner: showLocal || host?.peer != null
                ? _localDetails(localName, compact: true)
                : null,
            filters: [
              _pill(_DeviceFilter.all, count: matches.length),
              _pill(_DeviceFilter.online, count: matches.where(_online).length),
              _pill(_DeviceFilter.lan, count: matches.where(_lan).length),
            ],
            search: _search(),
            itemBuilder: _collectionItem,
            detailBuilder: _remoteDetails,
          );
        }
        return _layout(localName, showLocal, entries);
      },
    );
  }

  Widget _layout(String localName, bool showLocal, List<_DeviceEntry> entries) {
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
            ? _localDetails(localName)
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
    final localAddress =
        widget.host?.shareableDirectoryDevice ?? widget.host?.endpoint;
    final recent = <_DeviceEntry>[];
    final mine = <_DeviceEntry>[];
    for (final entry in entries) {
      if (entry.cloud != null || entry.trusted || entry.nearby != null) {
        mine.add(entry);
      } else if (entry.recorded) {
        recent.add(entry);
      }
    }
    final canExpand = _query.text.trim().isEmpty && recent.length > 6;
    final shown = canExpand && !_showAllRecent ? recent.take(6) : recent;
    return ColoredBox(
      color: context.nd.bgSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.sm,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, NdSpace.md, 10, 0),
            child: Row(
              spacing: NdSpace.sm,
              children: [
                Expanded(child: _search()),
                NdIconButton(
                  variant: NdButtonVariant.accent,
                  glyph: NdGlyph.add,
                  tooltip: '添加设备',
                  onPressed: widget.connecting ? null : widget.onAdd,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              spacing: NdSpace.xs,
              children: [
                for (final filter in _DeviceFilter.values)
                  Expanded(child: _pill(filter)),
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
                  _DeviceGroupHeader('最近连接', count: '${recent.length}'),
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
                if (mine.isNotEmpty) ...[
                  ListenableBuilder(
                    listenable: _sessionChanges(mine),
                    builder: (context, _) => _DeviceGroupHeader(
                      '我的设备',
                      count: '${mine.where(_online).length}/${mine.length}',
                    ),
                  ),
                  for (final entry in mine)
                    _remoteRow(entry, active, group: 'mine'),
                ],
                if (showLocal) ...[
                  const _DeviceGroupHeader('本机'),
                  _DeviceListItem(
                    key: const ValueKey('device-local'),
                    name: localName,
                    icon: deviceOsGlyph(Platform.operatingSystem),
                    subtitle: localAddress == null
                        ? null
                        : formatDeviceId(localAddress),
                    online: _localOnline,
                    selected: active == null,
                    local: true,
                    onSelect: () => _select(null),
                  ),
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
        cloud: entry.cloud,
        icon: entry.icon,
        subtitle: entry.display.subtitleCode ?? entry.display.channel,
        online: _status(entry, session) == '在线',
        selected: active?.target == entry.target,
        onSelect: () => _select(entry.target),
        onQuickConnect: widget.connecting
            ? null
            : () =>
                  widget.onConnect(entry.device, DeviceConnectionMode.control),
        sessionBadge: _sessionBadge(entry, session),
        fileConnected: _fileConnected(entry),
      ),
    );
  }

  Widget _collectionItem(
    _DeviceEntry entry, {
    required bool listView,
    required bool selected,
    required VoidCallback open,
  }) {
    final session = _sessionFor(entry);
    final status = _status(entry, session);
    final sessionBadge = _sessionBadge(entry, session);
    final device = entry.device;
    final idle = !widget.connecting;
    return _WorkbenchDevice(
      key: ValueKey(('devices-item', entry.target)),
      entry: entry,
      listView: listView,
      selected: selected,
      status: status,
      sessionBadge: sessionBadge,
      fileConnected: _fileConnected(entry),
      open: open,
      control: idle
          ? () => widget.onConnect(device, DeviceConnectionMode.control)
          : null,
      view: idle && session?.inDeck != true
          ? () => widget.onConnect(device, DeviceConnectionMode.view)
          : null,
      files: widget.connecting || !widget.canRequestFiles
          ? null
          : () => widget.onConnect(device, DeviceConnectionMode.files),
    );
  }

  Widget _localDetails(String name, {bool compact = false}) {
    final host = widget.host;
    final byId = host?.shareableDirectoryDevice != null;
    final code = host?.shareableDirectoryDevice ?? host?.endpoint;
    final mode = host?.passwordMode(byId);
    final modeLabel = mode?.shortLabel ?? '待就绪';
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
    final copyCode = NdIconButton(
      tooltip: byId || code == null ? '复制设备代码' : '复制局域网地址',
      glyph: NdGlyph.copy,
      size: NdButtonSize.sm,
      onPressed: code == null ? null : () => _copy(code, '已复制本机连接地址。'),
    );
    final copyInvitation = NdButton(
      variant: compact ? NdButtonVariant.secondary : NdButtonVariant.accent,
      size: compact ? NdButtonSize.sm : NdButtonSize.md,
      glyph: NdGlyph.copy,
      onPressed: invitation == null
          ? null
          : () => _copy(invitation, '已复制邀请信息。'),
      child: const Text('复制邀请信息'),
    );
    final peer = host?.peer;
    final incomingTitle = host?.incomingStarting == true
        ? '正在建立来访连接'
        : '正在访问本机';
    final incoming = peer == null || host == null
        ? null
        : Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: NdSpace.sm,
            runSpacing: NdSpace.sm,
            children: [
              if (compact) Text(incomingTitle, style: NdTextStyle.label),
              Text(
                formatDeviceId(peer),
                overflow: TextOverflow.ellipsis,
                style: NdTextStyle.body.merge(NdTextStyle.tnum),
              ),
              NdBadge(
                host.incomingById ? '设备 ID' : '局域网',
                tone: NdBadgeTone.blue,
              ),
              NdButton(
                variant: NdButtonVariant.danger,
                size: compact ? NdButtonSize.sm : NdButtonSize.md,
                glyph: NdGlyph.linkOff,
                onPressed: host.revoke,
                child: const Text('断开'),
              ),
            ],
          );
    final formatted = formatDeviceId(code ?? '—');
    if (compact) {
      return _LocalDeviceBanner(
        name: name,
        code: !byId && code != null ? '局域网地址 $formatted' : formatted,
        modeLabel: modeLabel,
        online: _localOnline,
        copyCode: copyCode,
        copyInvitation: copyInvitation,
        incoming: incoming,
      );
    }
    return _details([
      _DeviceHero(
        name: name,
        icon: deviceOsGlyph(Platform.operatingSystem),
        online: _localOnline,
        status: const NdBadge('本设备', tone: NdBadgeTone.blue),
        trailing: copyInvitation,
        child: _DeviceProperties([
          _PropertyRow(
            byId || code == null ? '设备代码' : '局域网地址',
            formatted,
            action: copyCode,
          ),
          _PropertyRow('连接模式', modeLabel),
        ]),
      ),
      if (incoming != null)
        NdSectionCard(title: incomingTitle, filled: true, child: incoming)
      else
        DefaultTextStyle.merge(
          style: NdTextStyle.body.copyWith(color: context.nd.textMuted),
          child: const Wrap(
            spacing: NdSpace.sm,
            children: [Text('正在访问本机'), Text('当前没有连入的会话。')],
          ),
        ),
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
        final idle = !widget.connecting;
        final onWall = _external(entry) || session?.inWall == true;
        return _details([
          _DeviceHero(
            name: entry.name,
            icon: entry.icon,
            online: status == '在线',
            status: NdBadge(
              status,
              dot: true,
              tone: status == '在线' ? NdBadgeTone.green : NdBadgeTone.neutral,
            ),
            subtitle: _DeviceAddress(
              address: entry.display.subtitleCode,
              system: entry.system,
              onCopy: () => _copy(entry.code, '已复制设备地址。'),
            ),
            child: Wrap(
              spacing: NdSpace.sm,
              runSpacing: NdSpace.xs,
              children: [
                NdBadge(
                  device.origin == null ? '局域网' : '设备 ID',
                  tone: NdBadgeTone.blue,
                ),
                if (entry.trusted)
                  const NdBadge('已信任', tone: NdBadgeTone.green),
                if (entry.cloud case final cloud?) CloudTags(cloud),
                ?_sessionBadge(entry, session),
                if (_fileConnected(entry))
                  const NdBadge('文件已连', tone: NdBadgeTone.blue),
                if (session != null &&
                    session.ready &&
                    session.info.route != null)
                  NdBadge(
                    '${session.routeLabel} · ${session.rttLabel}',
                    mono: true,
                  ),
              ],
            ),
          ),
          if (entry.recorded &&
              device.macAddress != null &&
              session == null &&
              (status == '离线' || (status == '未知' && device.origin == null)))
            Align(
              alignment: Alignment.centerLeft,
              child: NdButton(
                variant: NdButtonVariant.accent,
                onPressed: idle
                    ? () => widget.onAction(device, RecentAction.wake)
                    : null,
                child: const Text('唤醒'),
              ),
            ),
          _DeviceConnections(
            inDeck: session?.inDeck == true,
            onWall: onWall,
            idle: idle,
            canRequestFiles: !widget.connecting && widget.canRequestFiles,
            onConnect: (mode) => widget.onConnect(device, mode),
          ),
          if (entry.cloud case final cloud?)
            CloudActions(widget.account!, cloud),
          _DeviceProperties([
            if (widget.presenceDetail?.call(device) case final detail?)
              _PropertyRow('目录查询', detail),
            if (entry.display.manualAlias != null &&
                entry.display.hostName != null)
              _PropertyRow('主机名称', entry.display.hostName!),
            _PropertyRow(
              'MAC 地址',
              device.macAddress ?? '未记录',
              action: entry.recorded
                  ? _manage(entry, RecentAction.mac, '编辑 MAC')
                  : null,
            ),
            _PropertyRow(
              '设备分组',
              device.group.isEmpty ? '未分组' : device.group,
              action: entry.recorded
                  ? _manage(entry, RecentAction.group, '修改分组')
                  : null,
            ),
            _PropertyRow(
              '保存密码',
              device.remembered ? '已记住' : '未保存',
              action: entry.recorded && device.remembered
                  ? _manage(entry, RecentAction.forget, '忘记密码')
                  : null,
            ),
            _PropertyRow('连接方式', device.origin == null ? '局域网直连' : '设备 ID 目录'),
            _PropertyRow('信任状态', entry.trusted ? '已信任设备' : '普通设备'),
          ]),
          if (entry.recorded || session != null || onWall)
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: NdSpace.sm,
              runSpacing: NdSpace.sm,
              children: [
                Wrap(
                  spacing: NdSpace.xs,
                  runSpacing: NdSpace.xs,
                  children: [
                    if (entry.recorded)
                      _manage(entry, RecentAction.rename, '编辑别名'),
                    if (device.origin != null)
                      _manage(entry, RecentAction.presence, '查询在线状态'),
                    if (terminal?.hasTerminal == true)
                      NdButton(
                        variant: NdButtonVariant.ghost,
                        size: NdButtonSize.sm,
                        glyph: NdGlyph.terminal,
                        onPressed: idle ? terminal!.terminal : null,
                        child: const Text('远程终端'),
                      ),
                  ],
                ),
                Wrap(
                  spacing: NdSpace.xs,
                  runSpacing: NdSpace.xs,
                  children: [
                    if (session != null || onWall)
                      _manage(
                        entry,
                        RecentAction.disconnect,
                        '断开会话',
                        danger: true,
                      ),
                    if (entry.recorded)
                      _manage(entry, RecentAction.remove, '移除记录', danger: true),
                  ],
                ),
              ],
            ),
        ], target: entry.target);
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

  Widget _details(List<Widget> children, {SessionTarget? target}) =>
      SingleChildScrollView(
        key: PageStorageKey(('device-details', target)),
        padding: const EdgeInsets.all(NdSpace.lg),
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
  _DeviceEntry(
    this.device,
    this.nearby, {
    this.cloud,
    required this.recorded,
    LiveDeviceIdentity? live,
  }) : display = DeviceDisplayInfo.resolve(
         device,
         discoveredName: nearby?.label,
         discoveredOs: nearby?.os,
         liveHostName: live?.name,
         liveOs: live?.os,
       );
  final RecentDevice device;
  final DeviceDisplayInfo display;
  final DiscoveredLanDevice? nearby;
  final bool recorded;
  final CloudDevice? cloud;

  SessionTarget get target => recentTarget(device);
  bool get trusted => device.identity?.isNotEmpty == true;
  String get name => display.title;
  NdGlyph get icon => deviceOsGlyph(display.os, lan: display.isLan);
  String get code => device.origin == null ? device.endpoint : device.address;
  String? get system => deviceOsLabel(display.os);
}
