import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';

import '../connection/add_device_dialogs.dart';
import '../connection/target_validator.dart';
import '../connection/window_connection.dart';
import '../devices/device_history.dart';
import '../lan/native_desktop.dart';
import '../lan/session_status.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../ui/window_title_bar.dart';
import 'dual_pane_file_browser.dart';
import 'file_transfer_panel.dart';
import 'file_transfer_window.dart';
import 'transfer_center.dart';

class FileTransferDeckScreen extends StatefulWidget {
  const FileTransferDeckScreen({
    super.key,
    required this.native,
    required this.initial,
    this.validator,
    this.transfers,
  });

  final NativeDesktop? native;
  final TargetValidator? validator;
  final FileTransferWindowLaunch initial;
  final TransferCenter? transfers;

  @override
  State<FileTransferDeckScreen> createState() => _FileTransferDeckScreenState();
}

class _FileTransferDeckScreenState extends State<FileTransferDeckScreen> {
  late final _center = widget.transfers ?? TransferCenter(widget.native);
  late final _history = DeviceHistory(widget.native);
  late final _passwords = WindowPasswordPolicy(
    widget.native,
    widget.initial.session.preferences.savePasswords,
  );
  late final _validator = widget.validator ?? RustTargetValidator.tryLoad();
  final _tabs = <FileTransferWindowLaunch>[];
  final _anchors = <int, GlobalKey>{};
  final _log = ValueNotifier<List<FileTransferEvent>>([]);
  final _phases = <TransferTask, String>{};
  final _pendingCloses = <int>{};
  late int _active;
  late bool _showDeviceCode =
      widget.initial.session.preferences.tabShowDeviceCode;
  bool _closing = false;
  ConnectionAttempt? _adding;
  final _tabsChanged = ValueNotifier(0);
  Set<SessionTarget> get _opened => {
    for (final tab in _tabs)
      sessionTarget(tab.session.origin, tab.session.address, tab.session.port),
  };

  @override
  void initState() {
    super.initState();
    _tabs.add(widget.initial);
    _active = widget.initial.viewer;
    _center.addListener(_trackTransfers);
    _sync();
    _record(widget.initial.session.label, '建立文件连接');
    FileTransferWindow.onDeckEvents(
      prompt: (data) async {
        if (!mounted || _closing || _tabs.isEmpty) return null;
        return showConnectionPrompt(context, data, passwordPolicy: _passwords);
      },
      onSavePasswords: _passwords.update,
      add: _add,
      select: _select,
      closeTab: (viewer) => _close([viewer]),
      closeWindow: () =>
          _close(_tabs.map((item) => item.viewer).toList(), window: true),
      onTabLabelsChanged: (enabled) {
        if (_showDeviceCode != enabled) {
          setState(() => _showDeviceCode = enabled);
        }
      },
    );
    unawaited(FileTransferWindow.ready());
  }

  @override
  void dispose() {
    FileTransferWindow.onDeckEvents();
    _center.removeListener(_trackTransfers);
    _center.setSessions(this, []);
    if (widget.transfers == null) _center.dispose();
    _history.dispose();
    _tabsChanged.dispose();
    _passwords.dispose();
    _log.dispose();
    super.dispose();
  }

  void _sync() => _center.setSessions(this, [
    for (final launch in _tabs)
      (viewer: launch.viewer, label: launch.session.label),
  ]);

  void _record(String device, String action) {
    _log.value = [
      FileTransferEvent(DateTime.now(), device, action),
      ..._log.value.take(499),
    ];
  }

  void _trackTransfers() {
    final tasks = _center.tasks;
    _phases.removeWhere((task, _) => !tasks.contains(task));
    for (final task in tasks) {
      final previous = _phases[task];
      final state = task.needsReview ? 'unconfirmed' : task.phase;
      if (previous == state) continue;
      _phases[task] = state;
      final direction = task.downloading ? '下载' : '上传';
      final result = switch (state) {
        'unconfirmed' => '结果待核对',
        'skipped' => '已跳过',
        'complete' when task.skipped > 0 || task.omitted > 0 =>
          '完成（${TransferTask.exclusions(task.skipped, task.omitted)}）',
        'complete' => '完成',
        'failed' when task.omitted > 0 => '失败（遗漏 ${task.omitted} 项）',
        'failed' => '失败',
        'canceled' => '已取消',
        _ when previous == null => '开始',
        _ => null,
      };
      if (result != null) {
        _record(task.target.label, '$direction$result · ${task.name}');
      }
    }
  }

  void _add(FileTransferWindowLaunch launch) {
    if (_tabs.any((tab) => tab.viewer == launch.viewer)) {
      _select(launch.viewer);
      return;
    }
    setState(() {
      _tabs.add(launch);
      _active = launch.viewer;
    });
    _sync();
    _tabsChanged.value++;
    _record(launch.session.label, '建立文件连接');
    _scrollToActive();
  }

  void _select(int viewer) {
    if (viewer == _active || !_tabs.any((item) => item.viewer == viewer)) {
      return;
    }
    setState(() => _active = viewer);
    _scrollToActive();
  }

  void _scrollToActive() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_anchors[_active]?.currentContext case final anchor?) {
        unawaited(
          Scrollable.ensureVisible(
            anchor,
            duration: NdMotion.feedback,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    });
  }

  int _running(Set<int> viewers) => _center.tasks
      .where((task) => viewers.contains(task.target.viewer) && !task.terminal)
      .length;

  Future<void> _quickConnect() async {
    if (_closing || _adding?.active == true || _tabs.isEmpty) return;
    final source = _active;
    final attempt = _adding = ConnectionAttempt(source);
    bool active() =>
        attempt.active && !_closing && _tabs.any((tab) => tab.viewer == source);
    try {
      await loadDeviceChoices(_history);
      if (!mounted || !active()) return;
      final selected = await showAddDeviceFlow(
        context,
        attempt: attempt,
        destination: AddDeviceDestination.files,
        initial: _history.devices.isEmpty
            ? AddDeviceEntry.id
            : AddDeviceEntry.recent,
        validator: _validator,
        changes: Listenable.merge([_history, _tabsChanged]),
        choices: () => recentDeviceChoices(_history, opened: _opened),
      );
      if (_adding == attempt) _history.cancelChecks();
      if (!mounted ||
          selected == null ||
          !active() ||
          selected.overlaps(_opened)) {
        return;
      }
      final recent = selected.recent.singleOrNull;
      final input = selected.input;
      final issue = await FileTransferWindow.quickConnect(
        source,
        address: recent?.address ?? input!.address,
        port: recent?.port ?? int.parse(input!.port),
        origin: recent?.origin,
      );
      if (mounted && active() && issue != null) {
        NdToastOverlay.show(context, issue);
      }
    } finally {
      if (_adding == attempt) _adding = null;
    }
  }

  Future<void> _close(List<int> viewers, {bool window = false}) async {
    if (!mounted || viewers.isEmpty) return;
    if (_closing) {
      _pendingCloses.addAll(viewers);
      return;
    }
    _closing = true;
    if (viewers.contains(_adding?.tab) || _adding?.showing == false) {
      _adding?.cancel();
    }
    try {
      final tabs = [
        for (final viewer in viewers)
          ?_tabs.where((tab) => tab.viewer == viewer).firstOrNull,
      ];
      final wholeWindow = tabs.length == _tabs.length;
      final live = <int>{};
      for (final tab in tabs) {
        final status = widget.native?.preview.inspect(tab.viewer).status;
        if (status != null &&
            sessionError(status, byId: tab.session.origin != null) == null) {
          live.add(tab.viewer);
        } else {
          await _closeTab(tab);
          if (!mounted) return;
        }
      }
      var running = _running(live);
      var changed = false;
      while (running > 0 || changed) {
        if (!mounted) return;
        final accepted = await NdModal.show<bool>(
          context,
          builder: (context) => NdModal(
            title: wholeWindow ? '关闭文件传输窗口？' : '关闭文件传输标签页？',
            actions: [
              NdButton(
                variant: NdButtonVariant.ghost,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              NdButton(
                variant: NdButtonVariant.danger,
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认关闭'),
              ),
            ],
            child: Text(
              changed
                  ? '窗口中新增了文件标签。确认关闭当前 ${live.length} 个标签并中断 $running 项文件任务？'
                  : '当前还有 $running 项文件任务。关闭将中断这些任务，远程协助窗口继续运行。',
            ),
          ),
        );
        if (accepted != true || !mounted) return;
        if (!window) break;
        final added = _tabs.where((tab) => !tabs.contains(tab)).toList();
        if (added.isEmpty) break;
        tabs.addAll(added);
        live.addAll(added.map((tab) => tab.viewer));
        running = _running(live);
        changed = true;
      }
      for (final tab in tabs.where((tab) => live.contains(tab.viewer))) {
        await _closeTab(tab);
        if (!mounted) return;
      }
    } finally {
      _closing = false;
      final pending = _pendingCloses.toList();
      _pendingCloses.clear();
      await _close(pending);
    }
  }

  Future<void> _closeTab(FileTransferWindowLaunch tab) async {
    final closed = await FileTransferWindow.tabClosed(tab.viewer);
    if (!mounted) return;
    if (!closed) {
      NdToastOverlay.show(context, '未能关闭文件连接，请重试。');
      return;
    }
    final index = _tabs.indexOf(tab);
    setState(() {
      _tabs.removeAt(index);
      _anchors.remove(tab.viewer);
      if (_active == tab.viewer && _tabs.isNotEmpty) {
        _active = _tabs[math.min(index, _tabs.length - 1)].viewer;
      }
    });
    _record(tab.session.label, '断开文件连接');
    _tabsChanged.value++;
    _sync();
    _scrollToActive();
  }

  @override
  Widget build(BuildContext context) {
    final selected = _tabs.indexWhere((tab) => tab.viewer == _active);
    final collaboration = widget.native?.collaboration;
    return Scaffold(
      backgroundColor: context.nd.bgCard,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(context),
          Expanded(
            child: LayoutBuilder(
              builder: (context, bounds) {
                if (selected < 0 || collaboration == null) {
                  return const Center(
                    child: NdEmptyState(
                      glyph: NdGlyph.transfer,
                      title: '没有可用的文件连接',
                    ),
                  );
                }
                return Column(
                  children: [
                    Expanded(
                      child: ListenableBuilder(
                        listenable: _center,
                        builder: (context, _) => IndexedStack(
                          index: selected,
                          sizing: StackFit.expand,
                          children: [
                            for (final tab in _tabs)
                              ExcludeFocus(
                                key: ValueKey(tab.viewer),
                                excluding: tab.viewer != _active,
                                child: DualPaneFileBrowser(
                                  native: collaboration,
                                  transfers: _center,
                                  target: (
                                    viewer: tab.viewer,
                                    label: tab.session.label,
                                  ),
                                  capabilities:
                                      collaboration
                                          .toolbarState(tab.viewer)
                                          .grant ??
                                      0,
                                  visible: tab.viewer == _active,
                                  localName: tab.localName,
                                  localDeviceCode: tab.localDeviceCode,
                                  remoteDeviceCode: tab.session.deviceCode,
                                  remotePeer: switch (tab.session.identity) {
                                    final identity? when identity.isNotEmpty =>
                                      (
                                        identity: identity,
                                        origin: tab.session.origin,
                                      ),
                                    _ => null,
                                  },
                                  onFileEvent: (event) =>
                                      _record(tab.session.label, event),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    FileTransferPanel(
                      transfers: _center,
                      events: _log,
                      maxHeight: bounds.maxHeight * .55,
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    const height = 38.0;
    final p = context.nd;
    final platform = Theme.of(context).platform;
    final mac = platform == TargetPlatform.macOS;
    final windows = platform == TargetPlatform.windows;
    const tabWidth = 176.0;
    return SizedBox(
      key: const ValueKey('file-deck-header'),
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            key: const ValueKey('file-deck-tab-strip'),
            color: p.fileTabStrip,
          ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            height: NexDeskPalette.line,
            child: ColoredBox(color: p.border),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (mac) const SizedBox(width: 76),
              const SizedBox(width: NdSpace.xs),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, bounds) => Row(
                    children: [
                      SizedBox(
                        width: math.min(
                          tabWidth * _tabs.length,
                          math.max(0, bounds.maxWidth - 76),
                        ),
                        child: ScrollConfiguration(
                          behavior: ScrollConfiguration.of(context).copyWith(
                            dragDevices: {
                              PointerDeviceKind.mouse,
                              PointerDeviceKind.touch,
                              PointerDeviceKind.trackpad,
                            },
                          ),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (final (index, tab) in _tabs.indexed)
                                  SizedBox(
                                    key: _anchors.putIfAbsent(
                                      tab.viewer,
                                      GlobalKey.new,
                                    ),
                                    width: tabWidth,
                                    child: _tab(
                                      tab,
                                      separator:
                                          index + 1 < _tabs.length &&
                                          tab.viewer != _active &&
                                          _tabs[index + 1].viewer != _active,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      NdIconButton(
                        key: const ValueKey('file-deck-add'),
                        glyph: NdGlyph.add,
                        tooltip: '新建文件传输标签页',
                        size: NdButtonSize.sm,
                        onPressed: _tabs.isEmpty ? null : _quickConnect,
                      ),
                      const Expanded(
                        child: WindowDragRegion(child: SizedBox.expand()),
                      ),
                    ],
                  ),
                ),
              ),
              if (windows) const WindowCaptionButtons(height: height),
            ],
          ),
        ],
      ),
    );
  }

  Widget _tab(FileTransferWindowLaunch tab, {required bool separator}) {
    final p = context.nd;
    final active = tab.viewer == _active;
    const radius = BorderRadius.vertical(top: Radius.circular(NdRadius.md));
    const inset = NexDeskPalette.line;
    return Stack(
      fit: StackFit.expand,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            NdSpace.xs / 2,
            NdSpace.xs,
            NdSpace.xs / 2,
            active ? 0 : NdSpace.xs,
          ),
          child: Tooltip(
            message: tab.session.tabTooltip,
            child: NdTappable(
              key: ValueKey('file-deck-tab-${tab.viewer}'),
              selected: active,
              inMutuallyExclusiveGroup: true,
              onPressed: () => _select(tab.viewer),
              builder: (_, states) {
                final content = Padding(
                  padding: const EdgeInsets.only(
                    left: NdSpace.sm,
                    right: NdSpace.xs,
                  ),
                  child: Row(
                    spacing: NdSpace.xs,
                    children: [
                      NdStatusDot(color: p.green),
                      Expanded(
                        child: Text(
                          tab.session.tabLabel(_showDeviceCode),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyle.label.copyWith(
                            color: active ? p.text : p.textSecondary,
                            fontWeight: active
                                ? FontWeight.w600
                                : FontWeight.w400,
                          ),
                        ),
                      ),
                      NdIconButton(
                        key: ValueKey('file-deck-close-${tab.viewer}'),
                        glyph: NdGlyph.close,
                        tooltip: '关闭 ${tab.session.label} 的文件连接',
                        size: NdButtonSize.sm,
                        onPressed: () => _close([tab.viewer]),
                      ),
                    ],
                  ),
                );
                final focus = p.keyboardFocusShadow(
                  states.contains(WidgetState.focused),
                );
                if (!active) {
                  return AnimatedContainer(
                    duration: NdMotion.feedback,
                    curve: NdMotion.ease,
                    decoration: BoxDecoration(
                      color: states.contains(WidgetState.hovered)
                          ? p.bgHover
                          : p.bgHover.withValues(alpha: 0),
                      borderRadius: BorderRadius.circular(NdRadius.md),
                      boxShadow: [focus],
                    ),
                    child: content,
                  );
                }
                return DecoratedBox(
                  key: ValueKey('file-deck-active-frame-${tab.viewer}'),
                  decoration: BoxDecoration(
                    color: p.borderStrong,
                    borderRadius: radius,
                    boxShadow: [focus],
                  ),
                  child: Padding(
                    padding: const EdgeInsets.only(
                      left: inset,
                      top: inset,
                      right: inset,
                    ),
                    child: DecoratedBox(
                      key: ValueKey('file-deck-active-surface-${tab.viewer}'),
                      decoration: BoxDecoration(
                        color: p.bgCard,
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(NdRadius.md - inset),
                        ),
                      ),
                      child: content,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        if (separator)
          Align(
            alignment: Alignment.centerRight,
            child: SizedBox(
              key: ValueKey('file-deck-separator-${tab.viewer}'),
              width: inset,
              height: 14,
              child: ColoredBox(color: p.borderStrong),
            ),
          ),
      ],
    );
  }
}
