import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/desktop_settings.dart';
import '../connection/target_validator.dart';
import '../devices/device_history.dart';
import '../devices/device_identity.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../preview/native_preview.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'file_session_manager.dart';
import 'local_directories.dart';
import 'transfer_center.dart';
import 'transfer_history.dart';
import 'transfer_list.dart';
import 'transfer_queue_drawer.dart';
import 'window_file_drop.dart';

part 'transfer_components.dart';

final class FileCenterDevice {
  const FileCenterDevice(
    this.device, {
    this.online,
    this.connected = false,
    this.writable,
  });

  final RecentDevice device;
  final bool? online, writable;
  final bool connected;

  SessionTarget get target => recentTarget(device);
  DeviceDisplayInfo get display => DeviceDisplayInfo.resolve(device);
  String? get hostName => display.hostName;
  String? get os => display.os;
  bool get isLan => display.isLan;
  String get label => display.title;
  String get address => display.code;
  bool get canSelect => writable != false && online != false;
  String get status => switch ((connected, online, writable)) {
    (_, _, false) => '仅只读',
    (true, _, _) => '已连双栏',
    (_, false, _) => '离线',
    (_, true, _) => '在线',
    _ => '未知',
  };
  String get detail {
    final code = display.subtitleCode;
    return code == null ? status : '$code · $status';
  }
}

// Desktop quick transfers only support keep-both. Freeze the choice with the
// paths so an explicit skip always uses a dedicated manifest-bound delivery.
typedef FileCenterBatch = ({Map<String, bool> paths, String conflict});

typedef FileCenterConnect = Future<FileSession?> Function(
  RecentDevice device, {
  required bool openWindow,
  FileCenterBatch? batch,
});

typedef FileCenterAddress = ({RecentDevice? device, String? issue});

/// A fresh user action, including a second request for the same device.
final class FileRecipientRequest {
  FileRecipientRequest(this.target);
  final SessionTarget target;
}

enum _DeviceFilter {
  all('全部'),
  online('在线'),
  connected('已连双栏');

  const _DeviceFilter(this.label);
  final String label;
}

class TransferPage extends StatefulWidget {
  const TransferPage({
    super.key,
    required this.files,
    required this.transfers,
    required this.devices,
    required this.connectDevice,
    this.quickViewer,
    this.validator,
    this.directoryOrigin,
    this.isLocalDevice,
    this.recipient,
    this.active = true,
    this.connecting = false,
  });

  static const maxFooterHeight = 92.0;
  final FileSessionManager files;
  final TransferCenter transfers;
  final List<FileCenterDevice> devices;
  final FileCenterConnect connectDevice;
  final int? Function(RecentDevice)? quickViewer;
  final FileRecipientRequest? recipient;
  final TargetValidator? validator;
  final String? directoryOrigin;
  final bool Function(RecentDevice)? isLocalDevice;
  final bool active, connecting;

  // Resolve before asking any recipient for approval. A device ID belongs to
  // the active directory, even if the same digits appear in another history.
  FileCenterAddress resolveAddress(String text) {
    final value = text.trim();
    if (value.isEmpty) return (device: null, issue: null);
    final core = validator;
    if (core == null) return (device: null, issue: '当前构建未加载远控核心。');
    final name = value.toLowerCase();
    final key = name.replaceAll(RegExp(r'\s+'), '');
    final RecentDevice device;
    if (RegExp(r'^\d{9}$').hasMatch(key)) {
      final origin = directoryOrigin;
      if (origin == null) return (device: null, issue: '请先在设置中配置 ID 服务。');
      if (core.checkDeviceId(key) != null) {
        return (device: null, issue: '请核对对方识别码。');
      }
      device = _endpoint(sessionTarget(origin, key, 0));
    } else {
      final lan = LanTarget.fromInput(value, core.defaultLanPort);
      if (core.checkLan(lan.address, lan.port) == null) {
        device = _endpoint(
          sessionTarget(null, lan.address, int.parse(lan.port)),
        );
      } else {
        var matching = devices
            .where((item) {
              final display = item.display;
              return display.manualAlias?.toLowerCase() == name ||
                  display.hostName?.toLowerCase() == name;
            })
            .take(2)
            .toList();
        // Keep the spaced host-name shortcut without merging distinct aliases.
        if (matching.isEmpty && key != name) {
          matching = devices
              .where((item) => item.hostName?.toLowerCase() == key)
              .take(2)
              .toList();
        }
        if (matching.isEmpty) {
          return (device: null, issue: '请输入 9 位设备代码、已知电脑名、别名或局域网地址。');
        }
        if (matching.length > 1) {
          return (device: null, issue: '有多台设备使用这个名称，请输入设备代码或局域网地址。');
        }
        device = matching.single.device;
      }
    }
    if (isLocalDevice?.call(device) == true) {
      return (device: null, issue: '请选择要接收文件的其他设备。');
    }
    return (device: device, issue: null);
  }

  RecentDevice _endpoint(SessionTarget target) {
    for (final item in devices) {
      if (item.target == target) return item.device;
    }
    final (origin, address, port) = target;
    return RecentDevice(
      endpoint: origin == null ? LanTarget(address, '$port').endpoint : address,
      address: address,
      port: port,
      origin: origin,
      label: '',
      remembered: false,
    );
  }

  @override
  State<TransferPage> createState() => _TransferPageState();
}

class _TransferPageState extends State<TransferPage> {
  final _search = TextEditingController();
  final _address = TextEditingController();
  final _paths = <String, bool>{};
  final _selected = <SessionTarget>{};
  late final _history = TransferHistory(widget.files.native);
  _DeviceFilter _filter = _DeviceFilter.all;
  bool _listView = false;
  bool _queueOpen = false;
  String _conflict = 'keep_both';
  bool _showHistory = false;
  bool _sending = false;
  FileCenterAddress _resolved = (device: null, issue: null);

  bool get _busy => _sending || widget.connecting;

  @override
  void initState() {
    super.initState();
    _applyRecipient();
    unawaited(_history.refresh());
  }

  void _applyRecipient() {
    final target = widget.recipient?.target;
    if (target == null) return;
    final hasOtherDraft =
        _paths.isNotEmpty &&
        (_trimmedAddress.isNotEmpty || _selected.any((item) => item != target));
    if (_busy || hasOtherDraft) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _notice(
          hasOtherDraft
              ? '已保留其他设备的待发项目，请先完成或清空后再切换接收设备。'
              : '正在建立连接，请稍后再选择接收设备。',
        );
      });
      return;
    }
    _address.clear();
    _resolveAddress();
    _filter = _DeviceFilter.all;
    _queueOpen = false;
    _showHistory = false;
    _search.clear();
    _selected.clear();
    if (widget.devices.any((d) => d.target == target && d.canSelect)) {
      _selected.add(target);
    }
  }

  @override
  void didUpdateWidget(TransferPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.recipient != oldWidget.recipient) _applyRecipient();
    // An ID service change or reassigned alias must never redirect a draft.
    // Require a new edit before allowing a different target, even on retry.
    if (_resolved.device case final previous?) {
      final updated = widget.resolveAddress(_address.text);
      final device = updated.device;
      _resolved =
          device != null && recentTarget(device) != recentTarget(previous)
          ? (device: null, issue: '接收设备已变化，请重新输入地址。')
          : updated;
    }
    if (_selected.isNotEmpty) {
      _selected.retainAll(
        widget.devices
            .where((item) => item.canSelect)
            .map((item) => item.target),
      );
    }
    if (widget.active && !oldWidget.active) unawaited(_history.refresh());
  }

  @override
  void dispose() {
    _history.dispose();
    _search.dispose();
    _address.dispose();
    super.dispose();
  }

  void _selectView(bool showHistory) {
    if (_showHistory == showHistory) return;
    setState(() {
      _showHistory = showHistory;
      _queueOpen = false;
    });
    if (showHistory) unawaited(_history.refresh());
  }

  void _notice(String text, {NdBadgeTone tone = NdBadgeTone.neutral}) {
    if (mounted) {
      NdToastOverlay.show(
        context,
        text,
        tone: tone,
        bottomInset: TransferPage.maxFooterHeight,
      );
    }
  }

  void _addPaths(Map<String, bool> paths) {
    if (!mounted || _busy || paths.isEmpty) return;
    if ({..._paths.keys, ...paths.keys}.length > TransferCenter.maxFiles) {
      _notice('一次最多添加 ${TransferCenter.maxFiles} 个文件或文件夹。');
      return;
    }
    setState(() => _paths.addAll(paths));
  }

  Future<void> _drop(List<String> paths) async {
    if ({..._paths.keys, ...paths}.length > TransferCenter.maxFiles) {
      _notice('一次最多添加 ${TransferCenter.maxFiles} 个文件或文件夹。');
      return;
    }
    final items = await Future.wait(
      paths.toSet().map((path) async {
        final type = await FileSystemEntity.type(path, followLinks: false);
        return MapEntry(path, type == FileSystemEntityType.directory);
      }),
    );
    _addPaths(Map.fromEntries(items));
  }

  Future<void> _pick({required bool directory}) async {
    try {
      final paths = directory
          ? [?await NativePreview.selectDirectory()]
          : await NativePreview.selectFiles();
      _addPaths({for (final path in paths) path: directory});
    } on PlatformException {
      _notice('无法打开系统选择器。');
    } on MissingPluginException {
      _notice('当前客户端的系统选择器不可用。');
    }
  }

  Future<void> _pasteAddress() async {
    final recipient = widget.recipient;
    final origin = widget.directoryOrigin;
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text
          ?.trim();
      if (!mounted ||
          _busy ||
          widget.recipient != recipient ||
          widget.directoryOrigin != origin ||
          _address.text.isNotEmpty ||
          text == null ||
          text.isEmpty) {
        return;
      }
      setState(() {
        _address.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
        _resolveAddress();
      });
    } on PlatformException {
      _notice('无法读取剪贴板。');
    }
  }

  String get _trimmedAddress => _address.text.trim();

  void _resolveAddress() {
    _resolved = widget.resolveAddress(_address.text);
  }

  SessionTarget? get _addressTarget {
    final device = _resolved.device;
    return device == null ? null : recentTarget(device);
  }

  Map<SessionTarget, RecentDevice> get _recipients => {
    for (final item in widget.devices)
      if (item.canSelect && _selected.contains(item.target))
        item.target: item.device,
    ?_addressTarget: ?_resolved.device,
  };

  ({int added, int available, int connections, int slots}) _plan(
    Iterable<RecentDevice> devices,
  ) {
    // Only an authorized video viewer can bypass a new delivery session.
    final viewers = [
      for (final device in devices)
        _paths.isNotEmpty && _conflict == 'keep_both'
            ? widget.quickViewer?.call(device)
            : null,
    ];
    final uploads = widget.transfers.planUploads(_paths.keys, viewers);
    return (
      added: uploads.added,
      available: uploads.available,
      connections: viewers.where((viewer) => viewer == null).length,
      slots: widget.files.availableSessions,
    );
  }

  bool get _canSend =>
      !_busy &&
      widget.transfers.available &&
      _paths.isNotEmpty &&
      _resolved.issue == null &&
      (_selected.isNotEmpty || _resolved.device != null);

  Future<void> _send() async {
    if (!_canSend) return;
    final recipients = _recipients;
    final plan = _plan(recipients.values);
    if (plan.added == 0) {
      _notice('这些文件已在发送队列中，未重复添加。');
      return;
    }
    if (plan.added > plan.available) {
      _notice('预计新增 ${plan.added} 项，队列剩余 ${plan.available} 项。请减少文件或接收设备，分批发送。');
      return;
    }
    if (plan.connections > plan.slots) {
      _notice('需新建 ${plan.connections} 个文件连接，剩余 ${plan.slots} 个。请断开空闲连接或分批发送。');
      return;
    }
    final addressTarget = _addressTarget;
    final batch = (
      paths: Map<String, bool>.unmodifiable(_paths),
      conflict: _conflict,
    );
    final sessions = <FileSession>[];
    final manager = widget.files;
    setState(() => _sending = true);
    try {
      for (final MapEntry(key: target, value: device) in recipients.entries) {
        if (target == addressTarget && _resolved.issue != null) continue;
        final session = await widget.connectDevice(
          device,
          openWindow: false,
          batch: batch,
        );
        if (session != null) {
          if (session.target == target) {
            sessions.add(session);
          } else {
            manager.finishDispatch(session);
            _notice('接收设备已变化，请重新选择。');
          }
        }
        if (!mounted) return;
      }

      final ready = sessions
          .where(
            (session) =>
                manager.owns(session) &&
                widget.transfers.tracks(session.viewer) &&
                (session.quickAuthorization?.call() ??
                    isFileDelivery(session.capabilities)),
          )
          .toList();
      if (ready.isEmpty) {
        if (sessions.isNotEmpty) _notice('文件连接或接收权限已变化，未发送文件。');
        return;
      }

      widget.transfers.uploadPaths(
        batch.paths.keys,
        ready.map((session) => session.transferTarget),
        conflict: batch.conflict,
        quickGuards: {
          for (final session in ready)
            session.viewer: ?session.quickAuthorization,
        },
      );
      // Presence refreshes can uncheck a recipient while approval is pending.
      // Only the original batch can tell us whether every target is covered.
      final delivered = ready.map((session) => session.target).toSet();
      final remaining = recipients.length - delivered.length;
      setState(() {
        _selected.removeAll(delivered);
        if (delivered.contains(addressTarget)) {
          _address.clear();
          _resolveAddress();
        }
        if (remaining == 0) _paths.clear();
      });
      _notice(
        remaining == 0
            ? '已向 ${ready.length} 台设备添加发送任务。'
            : '已向 ${ready.length} 台设备添加任务，另有 $remaining 台未接收，已保留待发项目。',
        tone: remaining == 0 ? NdBadgeTone.green : NdBadgeTone.amber,
      );
    } on CollaborationIssue catch (error) {
      _notice(error.message, tone: NdBadgeTone.danger);
    } finally {
      for (final session in sessions) {
        manager.finishDispatch(session);
      }
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<bool> _confirmDisconnect(FileSession session) async =>
      await NdModal.show<bool>(
        context,
        builder: (context) => NdModal(
          title: '断开文件连接？',
          width: NdModal.sm,
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            NdButton(
              variant: NdButtonVariant.danger,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('断开'),
            ),
          ],
          child: Text('断开与 ${session.label} 的文件连接会中止该设备的活动传输。'),
        ),
      ) ==
      true;

  void _disconnect(FileCenterDevice item) {
    final session = widget.files.sessionFor(item.target);
    if (session == null) return;
    unawaited(
      widget.files.disconnect(
        session,
        confirm: () async =>
            !widget.transfers
                .tasksFor(session.viewer)
                .any((task) => !task.terminal) ||
            mounted && await _confirmDisconnect(session),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return ColoredBox(
      key: const ValueKey('file-center-workspace'),
      color: p.bgShell,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(),
          Expanded(
            child: _showHistory
                ? TransferHistoryView(history: _history)
                : _workbench(),
          ),
        ],
      ),
    );
  }

  Future<void> _openDownloads() async {
    final transfers = widget.transfers;
    await transfers.refreshDownloadRoot();
    if (mounted) {
      await openDownloadDirectory(context, transfers.downloadRoot.value ?? '');
    }
  }

  Widget _header() => LayoutBuilder(
    builder: (context, size) {
      const send = 'file-center-send';
      const history = 'file-center-history';
      final width = size.maxWidth;
      final inset = fileCenterInset(width);
      return Padding(
        padding: EdgeInsets.fromLTRB(inset, NdSpace.xl, inset, 0),
        child: Row(
          children: [
            if (width >= 360) ...[
              Semantics(
                header: true,
                child: Text(
                  '文件中心',
                  style: NdTextStyle.title.copyWith(color: context.nd.text),
                ),
              ),
              SizedBox(width: width < 480 ? NdSpace.md : NdSpace.xl),
            ],
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: NdSegmented<String>(
                  value: _showHistory ? history : send,
                  options: const {send: '发送文件', history: '传输记录'},
                  onChanged: (tab) => _selectView(tab == history),
                  optionBuilder: (tab, label) => tab == send
                      ? Text(label)
                      : ListenableBuilder(
                          listenable: _history,
                          builder: (_, _) => Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 6,
                            children: [
                              Text(label),
                              if (_history.countLabel case final count?)
                                NdBadge(
                                  count,
                                  tone: _showHistory
                                      ? NdBadgeTone.blue
                                      : NdBadgeTone.neutral,
                                ),
                            ],
                          ),
                        ),
                ),
              ),
            ),
            if (width >= 440)
              NdButton(
                variant: NdButtonVariant.ghost,
                size: NdButtonSize.sm,
                glyph: NdGlyph.folder,
                onPressed: _openDownloads,
                child: Text(_showHistory ? '打开本地下载目录' : '下载目录'),
              )
            else
              NdIconButton(
                glyph: NdGlyph.folder,
                tooltip: '下载目录',
                onPressed: _openDownloads,
              ),
          ],
        ),
      );
    },
  );

  Widget _workbench() => LayoutBuilder(
    builder: (context, size) {
      final width = size.maxWidth;
      final inset = fileCenterInset(width);
      final contentWidth = width - 2 * inset;
      final targetCount = _recipients.length;
      return ListenableBuilder(
        listenable: Listenable.merge([widget.transfers, widget.files]),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: inset),
          child: _compose(contentWidth, size.maxHeight),
        ),
        builder: (context, body) {
          final tasks = widget.transfers.tasks;
          final split = tasks.isNotEmpty
              ? contentWidth < 580
              : contentWidth < 440 && targetCount > 0;
          final footerHeight = split ? TransferPage.maxFooterHeight : 64.0;
          final queueVisible = _queueOpen && tasks.isNotEmpty;
          return Stack(
            fit: StackFit.expand,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: body!),
                  _footer(contentWidth, footerHeight, split, targetCount),
                ],
              ),
              if (queueVisible)
                Positioned(
                  left: inset,
                  right: inset,
                  bottom: footerHeight + 10,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: (size.maxHeight - footerHeight - 20).clamp(
                        0.0,
                        340.0,
                      ),
                    ),
                    child: TransferQueueDrawer(
                      transfers: widget.transfers,
                      onClose: () => setState(() => _queueOpen = false),
                      onHistory: () => _selectView(true),
                    ),
                  ),
                ),
            ],
          );
        },
      );
    },
  );

  Widget _compose(double width, double height) {
    final query = _search.text.trim().toLowerCase();
    final devices = widget.devices.where((item) {
      if (_filter == _DeviceFilter.online && item.online != true) return false;
      if (_filter == _DeviceFilter.connected && !item.connected) return false;
      return query.isEmpty ||
          [
            item.label,
            ?item.hostName,
            item.address,
            item.device.address,
          ].any((value) => value.toLowerCase().contains(query));
    }).toList();
    if (widget.recipient case final request?) {
      final index = devices.indexWhere((item) => item.target == request.target);
      if (index > 0 && _selected.contains(request.target)) {
        devices.insert(0, devices.removeAt(index));
      }
    }
    final gap = width >= 580 ? NdSpace.lg : NdSpace.md;
    final drop = WindowFileDrop(
      key: const ValueKey('file-center-drop'),
      enabled: widget.active && !_busy,
      onDrop: (paths) => unawaited(_drop(paths)),
      builder: (_, hovering) => _StagingBand(
        hovering: hovering,
        busy: _busy,
        paths: _paths,
        pick: _pick,
        remove: (path) => setState(() => _paths.remove(path)),
        clear: () => setState(_paths.clear),
      ),
    );
    final address = _QuickAddressCard(
      controller: _address,
      busy: _busy,
      duplicate: _selected.contains(_addressTarget),
      issue: _resolved.issue,
      onChanged: () => setState(_resolveAddress),
      onSubmitted: _send,
      onPaste: _pasteAddress,
    );
    final wide = width >= 680;
    final hero = wide
        ? IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: gap,
              children: [
                Expanded(flex: 58, child: drop),
                Expanded(flex: 42, child: address),
              ],
            ),
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: gap,
            children: [drop, address],
          );
    // Let the whole workbench scroll when the cards leave little room for devices.
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final compact = !wide || height < 440 + 180 * (scale - 1).clamp(0, 1);
    final content = _recipientsView(devices, nested: compact);
    final body = Padding(
      padding: EdgeInsets.symmetric(vertical: gap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: gap,
        children: [
          hero,
          _toolbar(),
          if (compact) content else Expanded(child: content),
        ],
      ),
    );
    return compact ? SingleChildScrollView(child: body) : body;
  }

  Widget _toolbar() => NdDeviceCollectionToolbar(
    filters: [
      for (final filter in _DeviceFilter.values)
        NdFilterPill(
          label: filter.label,
          count: filter == _DeviceFilter.all ? widget.devices.length : null,
          selected: _filter == filter,
          onPressed: _busy ? null : () => setState(() => _filter = filter),
        ),
    ],
    search: NdSearchInput(
      controller: _search,
      fieldKey: const ValueKey('file-center-device-search'),
      hint: '搜索设备或代码',
      onChanged: (_) => setState(() {}),
    ),
    viewMode: NdViewModeToggle(
      keyPrefix: 'file-center-view',
      listView: _listView,
      onChanged: (list) => setState(() => _listView = list),
    ),
  );

  Widget _recipientsView(
    List<FileCenterDevice> devices, {
    required bool nested,
  }) {
    final noDevices = widget.devices.isEmpty;
    final empty = NdEmptyState(
      glyph: noDevices ? NdGlyph.desktop : NdGlyph.search,
      title: noDevices ? '暂无设备' : '没有匹配的设备',
      description: noDevices
          ? '可在上方直接输入 9 位设备代码或局域网 IP 发送。'
          : '试试其他设备名称、代码或筛选条件。',
    );
    return NdDeviceCollection(
      itemCount: devices.length,
      listView: _listView,
      nested: nested,
      empty: nested
          ? empty
          : Center(child: SingleChildScrollView(child: empty)),
      itemBuilder: (context, index, listView) {
        final item = devices[index];
        final selected = _selected.contains(item.target);
        return _RecipientTile(
          key: ValueKey(item.target),
          item: item,
          list: listView,
          selected: selected,
          toggle: _busy || !item.canSelect
              ? null
              : () => setState(() {
                  if (selected) {
                    _selected.remove(item.target);
                  } else {
                    _selected.add(item.target);
                  }
                }),
          open: _busy
              ? null
              : () => unawaited(
                  widget.connectDevice(item.device, openWindow: true),
                ),
          disconnect: _busy ? null : () => _disconnect(item),
        );
      },
    );
  }

  Widget _footer(double width, double height, bool split, int targetCount) {
    final p = context.nd;
    final tasks = widget.transfers.tasks;
    final active = tasks.where((task) => !task.terminal);
    final bytes = active.fold(0, (total, task) => total + task.bytes);
    final size = active.fold(0, (total, task) => total + task.size);
    final progress = size > 0 ? (bytes / size).clamp(0.0, 1.0) : 0.0;
    final chip = tasks.isEmpty
        ? null
        : _LiveTransfers(
            tasks: tasks,
            count: active.length,
            progress: progress,
            expanded: _queueOpen,
            onPressed: () => setState(() => _queueOpen = !_queueOpen),
          );
    final showPolicyLabel = width >= (chip == null ? 500 : 700);
    final policy = Tooltip(
      message: '仅发送所选项目，不覆盖对方现有文件',
      child: NdSelect<String>(
        value: _conflict,
        width: !split && !showPolicyLabel ? 144 : 210,
        options: const {'keep_both': '保留两份', 'skip': '跳过'},
        onChanged: _busy
            ? null
            : (value) => setState(() => _conflict = value ?? 'keep_both'),
      ),
    );
    final plan = _plan(_recipients.values);
    final sessionsFull = plan.connections > plan.slots;
    final full = plan.added > plan.available || sessionsFull;
    final summary = Align(
      alignment: Alignment.centerRight,
      child: targetCount == 0
          ? null
          : FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '${_paths.length} 项 → $targetCount 台设备',
                    style: NdTextStyle.caption
                        .merge(NdTextStyle.tnum)
                        .copyWith(color: p.textSecondary),
                  ),
                  if (_paths.isNotEmpty)
                    Text(
                      sessionsFull && plan.added <= plan.available
                          ? '需连接 ${plan.connections} · 剩余 ${plan.slots} · 请分批发送'
                          : '新增 ${plan.added} · 剩余 ${plan.available}${full ? ' · 请分批发送' : ''}',
                      style: NdTextStyle.caption
                          .merge(NdTextStyle.tnum)
                          .copyWith(
                            color: full ? p.dangerText : p.textSecondary,
                          ),
                    ),
                ],
              ),
            ),
    );
    final send = NdButton(
      key: const ValueKey('file-center-confirm-send'),
      variant: NdButtonVariant.accent,
      size: NdButtonSize.lg,
      height: split ? NdButtonSize.lg.height : 40,
      padding: width >= 540
          ? const EdgeInsets.symmetric(horizontal: NdSpace.xl)
          : null,
      glyph: NdGlyph.upload,
      loading: _sending,
      onPressed: _canSend ? _send : null,
      child: const Text('确认发送'),
    );
    return SizedBox(
      height: height,
      child: Stack(
        children: [
          if (active.isNotEmpty)
            LinearProgressIndicator(
              key: const ValueKey('file-center-progress'),
              minHeight: 2,
              value: size > 0 ? progress : null,
              color: p.accent,
              backgroundColor: p.accentSoft,
            )
          else
            Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: width,
                child: Divider(height: 1, thickness: 1, color: p.border),
              ),
            ),
          Center(
            child: SizedBox(
              width: width,
              child: split
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: NdSpace.sm,
                      children: [
                        Row(
                          children: [
                            if (chip != null)
                              Expanded(
                                flex: 3,
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: chip,
                                ),
                              ),
                            Expanded(flex: 2, child: summary),
                          ],
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          spacing: NdSpace.sm,
                          children: [
                            Flexible(child: policy),
                            send,
                          ],
                        ),
                      ],
                    )
                  : Row(
                      spacing: width < 390 ? NdSpace.sm : NdSpace.md,
                      children: [
                        ?chip,
                        if (showPolicyLabel)
                          Text(
                            '同名时',
                            style: NdTextStyle.caption.copyWith(
                              color: p.textSecondary,
                            ),
                          ),
                        policy,
                        Expanded(child: summary),
                        send,
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
