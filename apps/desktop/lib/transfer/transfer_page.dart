import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/device_id.dart';
import '../devices/device_history.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../preview/native_preview.dart';
import '../ui/anchored_popover.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'file_session_manager.dart';
import 'transfer_center.dart';
import 'transfer_conflicts.dart';
import 'transfer_history.dart';
import 'transfer_queue_drawer.dart';
import 'window_file_drop.dart';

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
  String get label =>
      device.label.trim().isEmpty ? address : formatDeviceId(device.label);
  String get address =>
      device.origin == null ? device.endpoint : formatDeviceId(device.address);
  bool get canSelect => writable != false && online != false;
  String get status => connected
      ? '文件已连'
      : switch (online) {
          true => '在线',
          false => '离线',
          null => '状态未知',
        };
}

typedef FileCenterConnect = Future<FileSession?> Function(
  RecentDevice device, {
  required bool openWindow,
});

enum _SendMode { devices, address }

class TransferPage extends StatefulWidget {
  const TransferPage({
    super.key,
    required this.files,
    required this.transfers,
    required this.devices,
    required this.connectDevice,
    required this.connectAddress,
    this.active = true,
    this.connecting = false,
  });

  final FileSessionManager files;
  final TransferCenter transfers;
  final List<FileCenterDevice> devices;
  final FileCenterConnect connectDevice;
  final Future<FileSession?> Function(String) connectAddress;
  final bool active, connecting;

  @override
  State<TransferPage> createState() => _TransferPageState();
}

class _TransferPageState extends State<TransferPage> {
  final _search = TextEditingController();
  final _address = TextEditingController();
  final _paths = <String, bool>{};
  final _selected = <SessionTarget>{};
  late final _history = TransferHistory(widget.files.native);
  _SendMode _mode = _SendMode.devices;
  String _conflict = 'keep_both';
  bool _showHistory = false;
  bool _sending = false;

  bool get _busy => _sending || widget.connecting;

  @override
  void initState() {
    super.initState();
    unawaited(_history.refresh());
  }

  @override
  void didUpdateWidget(TransferPage oldWidget) {
    super.didUpdateWidget(oldWidget);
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
    setState(() => _showHistory = showHistory);
    if (showHistory) unawaited(_history.refresh());
  }

  void _notice(String text, {NdBadgeTone tone = NdBadgeTone.neutral}) {
    if (mounted) NdToastOverlay.show(context, text, tone: tone);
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

  Iterable<FileCenterDevice> get _recipients =>
      widget.devices.where((item) => _selected.contains(item.target));

  bool get _canSend =>
      !_busy &&
      widget.transfers.available &&
      _paths.isNotEmpty &&
      (_mode == _SendMode.address
          ? _address.text.trim().isNotEmpty
          : _recipients.any((item) => item.canSelect));

  Future<void> _send() async {
    if (!_canSend) return;
    final deviceMode = _mode == _SendMode.devices;
    final recipients = _recipients.where((item) => item.canSelect).toList();
    final expected = deviceMode ? recipients.length : 1;
    setState(() => _sending = true);
    try {
      final sessions = <FileSession>[];
      if (deviceMode) {
        for (final item in recipients) {
          final session = await widget.connectDevice(
            item.device,
            openWindow: false,
          );
          if (!mounted) return;
          if (session != null) sessions.add(session);
        }
      } else {
        final session = await widget.connectAddress(_address.text.trim());
        if (!mounted) return;
        if (session != null) sessions.add(session);
      }

      _selected.removeAll(
        sessions
            .where((session) => !canWriteFiles(session.capabilities))
            .map((session) => session.target),
      );
      final ready = sessions
          .where(
            (session) =>
                widget.files.sessionFor(session.target) == session &&
                widget.transfers.tracks(session.viewer) &&
                canWriteFiles(session.capabilities),
          )
          .toList();
      if (ready.isEmpty) {
        if (sessions.isNotEmpty) _notice('接收设备尚未授权写入文件。');
        return;
      }

      widget.transfers.uploadPaths(
        _paths.keys,
        ready.map((session) => session.transferTarget),
        conflict: _conflict,
      );
      setState(() {
        if (deviceMode) {
          _selected.removeAll(ready.map((session) => session.target));
        } else {
          _address.clear();
        }
        if (!deviceMode || _selected.isEmpty) _paths.clear();
      });
      final remaining = expected - ready.length;
      _notice(
        remaining == 0
            ? '已向 ${ready.length} 台设备添加发送任务。'
            : '已向 ${ready.length} 台设备添加任务，另有 $remaining 台未建立可写文件连接。',
        tone: remaining == 0 ? NdBadgeTone.green : NdBadgeTone.amber,
      );
    } on CollaborationIssue catch (error) {
      _notice(error.message, tone: NdBadgeTone.danger);
    } finally {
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
    final query = _search.text.trim().toLowerCase();
    final devices = widget.devices
        .where(
          (item) => [
            item.label,
            item.address,
            item.device.address,
          ].any((value) => value.toLowerCase().contains(query)),
        )
        .toList();
    final mine = devices.where((item) => item.online == true || item.connected);
    final recent = devices.where(
      (item) => item.online != true && !item.connected,
    );
    return LayoutBuilder(
      builder: (context, size) {
        final compact = size.maxWidth < 560;
        final search = NdInput(
          controller: _search,
          fieldKey: const ValueKey('file-center-device-search'),
          hint: '搜索设备',
          prefixGlyph: NdGlyph.search,
          onChanged: (_) => setState(() {}),
        );
        final send = _navigation(
          '发送文件',
          NdGlyph.upload,
          false,
          expand: !compact,
        );
        final history = ListenableBuilder(
          listenable: _history,
          builder: (_, _) => _navigation(
            '传输记录',
            NdGlyph.transfer,
            true,
            count: _history.countLabel,
            expand: !compact,
          ),
        );
        final deviceList = [
          _deviceGroup('我的设备', mine),
          _deviceGroup('最近设备', recent),
          if (devices.isEmpty)
            Text(
              query.isEmpty ? '暂无设备' : '没有匹配的设备',
              style: NdTextStyle.caption.copyWith(color: p.textMuted),
            ),
        ];
        final content = SingleChildScrollView(
          key: ValueKey(_showHistory),
          padding: const EdgeInsets.all(NdSpace.lg),
          child: _showHistory
              ? TransferHistoryView(
                  history: _history,
                  transfers: widget.transfers,
                )
              : _compose(devices),
        );
        if (compact) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(NdSpace.sm),
                decoration: BoxDecoration(
                  color: p.bgSurface,
                  border: Border(bottom: BorderSide(color: p.border)),
                ),
                child: Wrap(
                  spacing: NdSpace.xs,
                  runSpacing: NdSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    send,
                    history,
                    AnchoredPopover(
                      width: 300,
                      anchor: (_, menu) => NdButton(
                        glyph: NdGlyph.desktop,
                        variant: NdButtonVariant.ghost,
                        onPressed: () =>
                            menu.isOpen ? menu.close() : menu.open(),
                        child: const Text('设备列表'),
                      ),
                      panel: (_, _) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: NdSpace.sm,
                        children: [search, ...deviceList],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(child: content),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: (size.maxWidth * .33).clamp(104.0, 212.0),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: p.bgSurface,
                  border: Border(right: BorderSide(color: p.border)),
                ),
                child: ListView(
                  padding: const EdgeInsets.all(NdSpace.md),
                  children: [
                    search,
                    const SizedBox(height: NdSpace.md),
                    send,
                    history,
                    const SizedBox(height: NdSpace.lg),
                    ...deviceList,
                  ],
                ),
              ),
            ),
            Expanded(child: content),
          ],
        );
      },
    );
  }

  Widget _navigation(
    String label,
    NdGlyph glyph,
    bool history, {
    required bool expand,
    String? count,
  }) => NdButton(
    key: ValueKey(history ? 'file-center-history' : 'file-center-send'),
    glyph: glyph,
    variant: NdButtonVariant.navigation,
    expand: expand,
    active: _showHistory == history,
    onPressed: () => _selectView(history),
    child: Row(
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      spacing: NdSpace.xs,
      children: [
        Flexible(
          fit: expand ? FlexFit.tight : FlexFit.loose,
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        if (count != null) NdBadge(count),
      ],
    ),
  );

  Widget _deviceGroup(String title, Iterable<FileCenterDevice> devices) {
    if (devices.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: NdSpace.xs,
      children: [
        Text(
          title,
          style: NdTextStyle.caption.copyWith(color: context.nd.textMuted),
        ),
        for (final item in devices)
          Row(
            children: [
              Expanded(child: _deviceLink(item)),
              if (item.connected)
                NdIconButton(
                  glyph: NdGlyph.linkOff,
                  size: NdButtonSize.sm,
                  tooltip: '断开 ${item.label} 的文件连接',
                  onPressed: _busy ? null : () => _disconnect(item),
                ),
            ],
          ),
        const SizedBox(height: NdSpace.sm),
      ],
    );
  }

  Widget _deviceLink(FileCenterDevice item) {
    final p = context.nd;
    return Tooltip(
      message: '${item.label} · ${item.address} · 打开文件窗口',
      child: NdTappable(
        key: ValueKey(('file-center-open', item.target)),
        onPressed: _busy
            ? null
            : () => unawaited(
                widget.connectDevice(item.device, openWindow: true),
              ),
        builder: (_, states) => Container(
          decoration: BoxDecoration(
            color: states.contains(WidgetState.hovered) ? p.bgHover : null,
            borderRadius: BorderRadius.circular(NdRadius.sm),
            boxShadow: [
              p.keyboardFocusShadow(states.contains(WidgetState.focused)),
            ],
          ),
          padding: const EdgeInsets.all(NdSpace.xs),
          child: Row(
            spacing: NdSpace.xs,
            children: [
              NdStatusDot(
                color: item.online == true || item.connected
                    ? p.green
                    : p.textMuted,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      item.status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyle.caption.copyWith(color: p.textMuted),
                    ),
                  ],
                ),
              ),
              NdIcon(
                NdGlyph.external,
                size: NdSpace.lg,
                color: p.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _compose(List<FileCenterDevice> devices) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: NdSpace.lg,
    children: [
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: NdSpace.sm,
        runSpacing: NdSpace.sm,
        children: [
          const Text('发送文件', style: NdTextStyle.title),
          NdButton(
            size: NdButtonSize.sm,
            variant: NdButtonVariant.ghost,
            onPressed: () => _selectView(true),
            child: const Text('查看发送记录'),
          ),
        ],
      ),
      WindowFileDrop(
        key: const ValueKey('file-center-drop'),
        enabled: widget.active && !_busy,
        onDrop: (paths) => unawaited(_drop(paths)),
        builder: (_, hovering) => NdDropZone.inline(
          label: '将文件或文件夹拖到这里',
          highlighted: hovering,
          actions: [
            NdButton(
              glyph: NdGlyph.add,
              onPressed: _busy ? null : () => _pick(directory: false),
              child: const Text('添加文件'),
            ),
            NdButton(
              glyph: NdGlyph.folderPlus,
              onPressed: _busy ? null : () => _pick(directory: true),
              child: const Text('添加文件夹'),
            ),
          ],
        ),
      ),
      if (_paths.isNotEmpty)
        Wrap(
          spacing: NdSpace.xs,
          runSpacing: NdSpace.xs,
          children: [
            for (final MapEntry(key: path, value: directory) in _paths.entries)
              NdButton(
                key: ValueKey(('file-center-path', path)),
                size: NdButtonSize.sm,
                variant: NdButtonVariant.subtle,
                glyph: directory ? NdGlyph.folder : NdGlyph.file,
                trailing: const NdIcon(NdGlyph.close, size: NdSpace.md),
                onPressed: _busy
                    ? null
                    : () => setState(() => _paths.remove(path)),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 160),
                  child: Tooltip(
                    message: '移除 ${fileName(path)}',
                    child: Text(
                      fileName(path),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ),
              ),
          ],
        ),
      Align(
        alignment: Alignment.centerLeft,
        child: NdSegmented<_SendMode>(
          value: _mode,
          options: const {
            _SendMode.devices: '通过设备列表发送',
            _SendMode.address: '通过设备代码/别名发送',
          },
          onChanged: _busy ? null : (value) => setState(() => _mode = value),
        ),
      ),
      if (_mode == _SendMode.address)
        NdInput(
          controller: _address,
          fieldKey: const ValueKey('file-center-target'),
          label: '接收设备',
          hint: '9 位设备代码、设备别名或局域网地址',
          enabled: !_busy,
          autocorrect: false,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => unawaited(_send()),
        )
      else
        _recipientCards(devices),
      Align(
        alignment: Alignment.centerLeft,
        child: NdSelect<String>(
          value: _conflict,
          options: transferConflictChoices,
          label: '遇到同名项目',
          onChanged: _busy
              ? null
              : (value) => setState(() => _conflict = value ?? 'keep_both'),
        ),
      ),
      Center(
        child: NdButton(
          key: const ValueKey('file-center-confirm-send'),
          variant: NdButtonVariant.accent,
          size: NdButtonSize.lg,
          glyph: NdGlyph.upload,
          loading: _sending,
          onPressed: _canSend ? _send : null,
          child: const Text('确认发送'),
        ),
      ),
      ListenableBuilder(
        listenable: widget.transfers,
        builder: (_, _) => widget.transfers.tasks.isEmpty
            ? const SizedBox.shrink()
            : TransferQueueDrawer(transfers: widget.transfers),
      ),
    ],
  );

  Widget _recipientCards(List<FileCenterDevice> devices) {
    final p = context.nd;
    final selected = _recipients.toList();
    final available = NdCard(
      header: const Text('选择接收设备', style: NdTextStyle.heading),
      padding: const EdgeInsets.all(NdSpace.md),
      child: devices.isEmpty
          ? Text(
              '没有可选设备，可通过设备代码或局域网地址发送。',
              style: NdTextStyle.caption.copyWith(color: p.textMuted),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: NdSpace.xs,
              children: [
                for (final item in devices)
                  NdCheckbox(
                    key: ValueKey(('file-center-select', item.target)),
                    label: item.label,
                    subtitle: switch (item.writable) {
                      false => '仅只读',
                      _ when item.online == false => '离线',
                      true => item.status,
                      null => '连接后校验写入权限',
                    },
                    value: _selected.contains(item.target),
                    onChanged: _busy || !item.canSelect
                        ? null
                        : (value) => setState(() {
                            if (value) {
                              _selected.add(item.target);
                            } else {
                              _selected.remove(item.target);
                            }
                          }),
                  ),
              ],
            ),
    );
    final chosen = NdCard(
      filled: true,
      header: Text('已选中 ${selected.length} 项', style: NdTextStyle.heading),
      padding: const EdgeInsets.all(NdSpace.md),
      child: selected.isEmpty
          ? Text(
              '尚未选择设备',
              style: NdTextStyle.caption.copyWith(color: p.textMuted),
            )
          : Column(
              children: [
                for (final item in selected)
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          item.label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      NdIconButton(
                        size: NdButtonSize.sm,
                        glyph: NdGlyph.close,
                        tooltip: '移除接收设备 ${item.label}',
                        onPressed: _busy
                            ? null
                            : () =>
                                  setState(() => _selected.remove(item.target)),
                      ),
                    ],
                  ),
              ],
            ),
    );
    return LayoutBuilder(
      builder: (_, box) => box.maxWidth >= 428
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: NdSpace.md,
              children: [
                Expanded(child: available),
                Expanded(child: chosen),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: NdSpace.md,
              children: [available, chosen],
            ),
    );
  }
}
