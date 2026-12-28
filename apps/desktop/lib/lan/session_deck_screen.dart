import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';

import '../connection/add_device_dialogs.dart';
import '../connection/target_validator.dart';
import '../connection/window_connection.dart';
import '../devices/device_history.dart';
import '../session/cascading_menu.dart';
import '../session/floating_control_menu.dart';
import '../session/session_popovers.dart';
import '../settings/workspace_preferences.dart';
import '../transfer/transfer_center.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../ui/window_title_bar.dart';
import 'native_collaboration.dart';
import 'native_desktop.dart';
import 'remote_local_ime.dart';
import 'session_deck_header.dart';
import 'session_screen.dart';
import 'session_tools.dart';
import 'session_window.dart';

class SessionDeckScreen extends StatefulWidget {
  const SessionDeckScreen({
    super.key,
    required this.native,
    required this.initial,
    this.validator,
  });

  static const titleBarHeight = SessionWindow.deckTitleBarHeight;
  final NativeDesktop? native;
  final TargetValidator? validator;
  final SessionWindowLaunch initial;

  @override
  State<SessionDeckScreen> createState() => _SessionDeckScreenState();
}

class _SessionDeckScreenState extends State<SessionDeckScreen> {
  final _tabs = <_Tab>[];
  late final _history = DeviceHistory(widget.native);
  late final _passwords = WindowPasswordPolicy(
    widget.native,
    widget.initial.preferences.savePasswords,
  );
  late final _validator = widget.validator ?? RustTargetValidator.tryLoad();
  ConnectionAttempt? _adding;
  final _tabsChanged = ValueNotifier(0);
  Set<SessionTarget> get _opened => {
    for (final tab in _tabs)
      sessionTarget(tab.launch.origin, tab.launch.address, tab.launch.port),
  };
  late final _transfers = TransferCenter(widget.native);
  final _fullscreen = ValueNotifier(false);
  final _deckFocus = FocusNode(debugLabel: 'remote session deck');
  final _localKeys = <PhysicalKeyboardKey>{};
  final _tabMenu = NdMenuController();
  final _barAnchor = GlobalKey();
  late final _popovers = SessionPopoverController(
    focusRemote: () => _active?.controller.focusRemote(),
  );
  _Tab? _active;
  _Tab? _menuTarget;
  Future<void>? _fullscreenChange;
  bool _confirmingClose = false;
  bool _contextMenuOpen = false;
  late bool _showDeviceCode = widget.initial.preferences.tabShowDeviceCode;
  WorkspacePreferences? _imeSettings;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_onDeckKey);
    final initial = _newTab(widget.initial);
    _tabs.add(initial);
    _active = initial;
    initial.controller.setActive(true);
    SessionWindow.onDeckEvents(
      prompt: (data) async {
        final tab = _active;
        if (!mounted || _confirmingClose || tab == null) return null;
        _tabMenu.close();
        return tab.controller.connectionPrompt(data);
      },
      addTab: _addTab,
      selectTab: _selectId,
      requestCloseTab: _requestCloseTab,
      removeTab: (id) async {
        if (_find(id) case final tab?) await _close(tab, confirmed: true);
      },
      requestCloseWindow: _requestCloseWindow,
      onFullscreenChanged: _windowModeChanged,
      onImeSettings: (value) => setState(() => _imeSettings = value),
      onSavePasswords: _passwords.update,
      onTabLabelsChanged: (enabled) {
        if (_showDeviceCode != enabled) {
          setState(() => _showDeviceCode = enabled);
        }
      },
    );
    unawaited(SessionWindow.deckReady());
    if (widget.initial.preset.fullscreen ??
        widget.initial.preferences.enabled('fullscreen')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_setFullscreen(true));
      });
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onDeckKey);
    _deckFocus.dispose();
    SessionWindow.onDeckEvents();
    for (final tab in _tabs) {
      tab.controller.dispose();
    }
    _fullscreen.dispose();
    _history.dispose();
    _tabsChanged.dispose();
    _passwords.dispose();
    _transfers.dispose();
    super.dispose();
  }

  _Tab _newTab(SessionWindowLaunch launch) {
    late final _Tab tab;
    tab = _Tab(
      launch,
      SessionDeckTab(
        popovers: _popovers,
        fullscreen: _fullscreen,
        setFullscreen: _setFullscreen,
        onRemoved: () => _removeTab(tab.id),
        onViewerChanged: (viewer) {
          if (_adding?.tab == tab.id) _adding?.cancel();
          setState(() => tab.launch = tab.launch.reconnected(viewer));
          _tabsChanged.value++;
        },
      ),
    );
    return tab;
  }

  _Tab? _find(int id) => _tabs.where((tab) => tab.id == id).firstOrNull;

  void _addTab(SessionWindowLaunch launch) {
    if (_find(launch.viewer) case final existing?) {
      _select(existing);
      return;
    }
    final tab = _newTab(launch);
    setState(() => _tabs.add(tab));
    _tabsChanged.value++;
    _select(tab);
  }

  void _selectId(int id) {
    if (_find(id) case final tab?) _select(tab);
  }

  void _select(_Tab tab) {
    _tabMenu.close();
    if (_active != tab) {
      _popovers.sessionChanged();
      _active?.controller.setActive(false);
      setState(() => _active = tab);
      tab.controller.setActive(true);
    }
  }

  void _removeTab(int id) {
    final index = _tabs.indexWhere((tab) => tab.id == id);
    if (!mounted || index < 0) return;
    final removed = _tabs[index];
    if (_adding?.tab == id) _adding?.cancel();
    if (_menuTarget == removed) _tabMenu.close();
    setState(() {
      _tabs.removeAt(index);
      if (removed == _active) {
        _popovers.sessionChanged();
        _active = _tabs.isEmpty
            ? null
            : _tabs[math.min(index, _tabs.length - 1)];
        _active?.controller.setActive(true);
      }
      if (_tabs.isEmpty) _popovers.closeAll();
    });
    removed.controller.dispose();
    _tabsChanged.value++;
  }

  Future<void> _close(_Tab tab, {required bool confirmed}) async {
    if (tab.controller.session != null) {
      await tab.controller.close(confirmed: confirmed);
    } else if (await SessionWindow.tabClosed(
          SessionTabReturn(tab.id, tabEpoch: tab.launch.tabEpoch),
        ) &&
        mounted &&
        _find(tab.id) == tab) {
      // A queued close can beat the first frame that mounts the session.
      if (tab.controller.session == null) {
        widget.native?.preview.release(tab.id);
      }
      _removeTab(tab.id);
    }
  }

  Future<void> _requestCloseTab(int id) async {
    final tab = _find(id);
    if (_confirmingClose || tab == null) return;
    if (_adding?.tab == id || _adding?.showing == false) _adding?.cancel();
    _tabMenu.close();
    _confirmingClose = true;
    try {
      await _close(tab, confirmed: false);
    } finally {
      _confirmingClose = false;
    }
  }

  Future<void> _requestCloseWindow() {
    return _confirmCloseTabs(
      closing: List.of(_tabs),
      title: '关闭远控窗口？',
      action: '关闭全部标签',
    );
  }

  Future<void> _requestCloseOthers(_Tab keep) => _confirmCloseTabs(
    closing: _tabs.where((tab) => tab != keep).toList(),
    title: '关闭其他标签？',
    action: '关闭其他标签',
    keep: keep,
  );

  Future<void> _confirmCloseTabs({
    required List<_Tab> closing,
    required String title,
    required String action,
    _Tab? keep,
  }) async {
    if (_confirmingClose || closing.isEmpty) return;
    _adding?.cancel();
    _tabMenu.close();
    _confirmingClose = true;
    _active?.controller.session?.release();
    try {
      var remaining = closing;
      while (remaining.isNotEmpty) {
        if (!mounted) return;
        final scope = remaining;
        final confirmed = await NdModal.show<bool>(
          context,
          builder: (context) => NdModal(
            title: title,
            actions: [
              NdButton(
                variant: NdButtonVariant.ghost,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('继续会话'),
              ),
              NdButton(
                variant: NdButtonVariant.danger,
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
            child: Text(
              keep == null
                  ? '将关闭此窗口中的 ${scope.length} 个标签。屏幕墙中的连接会保留。'
                  : '保留 ${keep.launch.label}，关闭另外 ${scope.length} 个标签。屏幕墙中的连接会保留。',
            ),
          ),
        );
        if (confirmed != true || !mounted) return;
        if (keep != null && !_tabs.contains(keep)) return;
        final current = _tabs.where((tab) => tab != keep).toList();
        if (current.any((tab) => !scope.contains(tab))) {
          remaining = current;
          continue;
        }
        if (keep != null && _tabs.contains(keep)) _select(keep);
        for (final tab in scope) {
          if (mounted && _tabs.contains(tab)) {
            await _close(tab, confirmed: true);
          }
        }
        // A new tab can also arrive while closing the confirmed ones.
        remaining = _tabs
            .where((tab) => tab != keep && !scope.contains(tab))
            .toList();
      }
    } finally {
      _confirmingClose = false;
    }
  }

  Future<void> _quickConnect() async {
    final tab = _active;
    if (tab == null || _confirmingClose || _adding?.active == true) return;
    final attempt = _adding = ConnectionAttempt(tab.id);
    bool active() => attempt.active && !_confirmingClose && _tabs.contains(tab);
    _tabMenu.close();
    tab.controller.session?.release();
    try {
      await Future.wait([loadDeviceChoices(_history), _passwords.refresh()]);
      if (!mounted || !active()) return;
      final selection = await showAddDeviceFlow(
        context,
        attempt: attempt,
        destination: AddDeviceDestination.session,
        initial: _history.devices.isEmpty
            ? AddDeviceEntry.id
            : AddDeviceEntry.recent,
        validator: _validator,
        passwordPolicy: _passwords,
        changes: Listenable.merge([_history, _tabsChanged]),
        choices: () => recentDeviceChoices(_history, opened: _opened),
      );
      if (_adding == attempt) _history.cancelChecks();
      if (!mounted ||
          selection == null ||
          !active() ||
          selection.overlaps(_opened)) {
        return;
      }
      final requests = await prepareDeviceRequests(
        context,
        selection,
        attempt: attempt,
        passwordPolicy: _passwords,
      );
      if (!mounted ||
          requests == null ||
          !active() ||
          selection.overlaps(_opened)) {
        return;
      }
      final issue = await SessionWindow.quickConnectTarget(
        tab.id,
        requests.single,
      );
      if (mounted && active() && issue != null) {
        NdToastOverlay.show(context, issue);
      }
    } finally {
      if (_adding == attempt) _adding = null;
    }
  }

  Future<void> _setFullscreen(bool enabled) =>
      _fullscreenChange ??= _applyFullscreen(enabled)
          .whenComplete(() => _fullscreenChange = null);

  Future<void> _applyFullscreen(bool enabled) async {
    final native = widget.native;
    if (native == null || _fullscreen.value == enabled) return;
    try {
      await native.preview.setFullscreen(enabled);
      _windowModeChanged(enabled);
    } on PlatformException {
      if (mounted) NdToastOverlay.show(context, '无法切换全屏。');
    } on MissingPluginException {
      if (mounted) NdToastOverlay.show(context, '当前构建缺少全屏支持。');
    }
  }

  void _windowModeChanged(bool enabled) {
    if (!mounted || _fullscreen.value == enabled) return;
    _popovers.sessionChanged();
    _tabMenu.close();
    setState(() => _fullscreen.value = enabled);
  }

  KeyEventResult _onDeckKey(KeyEvent event) {
    if (RemoteLocalIme.composing) return KeyEventResult.ignored;
    final key = event.physicalKey;
    if (event is KeyUpEvent) {
      return _localKeys.remove(key)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent) {
      return _localKeys.contains(key)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    _localKeys.remove(key);
    final tab = _active;
    if (event.synthesized ||
        !_deckFocus.hasFocus ||
        tab == null ||
        _confirmingClose ||
        ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    final logical = event.logicalKey;
    final modifiers = SessionHotkey.activeModifiers();
    if (tab.controller.ignoresShortcut(logical, modifiers) ||
        tab.controller.forwardsKeyboardShortcuts ||
        tab.controller.hasSessionShortcut(logical, modifiers)) {
      return KeyEventResult.ignored;
    }
    final commandModifier = Theme.of(context).platform == TargetPlatform.macOS
        ? 8
        : 1;
    if (logical == LogicalKeyboardKey.tab &&
        (modifiers == 1 || modifiers == 5)) {
      if (_tabs.length <= 1) return KeyEventResult.ignored;
      final step = modifiers == 1 ? 1 : -1;
      _select(_tabs[(_tabs.indexOf(tab) + step) % _tabs.length]);
    } else if (modifiers == commandModifier &&
        logical == LogicalKeyboardKey.keyW) {
      unawaited(_requestCloseTab(tab.id));
    } else if (modifiers == commandModifier) {
      final index = logical.keyId - LogicalKeyboardKey.digit1.keyId;
      if (index < 0 || index >= 9 || index >= _tabs.length) {
        return KeyEventResult.ignored;
      }
      _select(_tabs[index]);
    } else {
      return KeyEventResult.ignored;
    }
    _localKeys.add(key);
    return KeyEventResult.handled;
  }

  void _openTabMenu(_Tab tab, Offset globalPosition) {
    final anchor = _barAnchor.currentContext?.findRenderObject();
    if (anchor is! RenderBox || !anchor.hasSize || _confirmingClose) return;
    _active?.controller.session?.release();
    setState(() => _menuTarget = tab);
    _tabMenu.openAt(anchor.globalToLocal(globalPosition));
  }

  List<Widget> _tabMenuItems(BuildContext context) {
    final tab = _menuTarget;
    if (tab == null || !_tabs.contains(tab)) return const [];
    final session = tab.controller.session;
    return [
      NdMenuItem(
        '在屏幕墙中显示',
        glyph: NdGlyph.wall,
        onPressed: tab.controller.pinToWall,
      ),
      NdMenuItem(
        '复制被控信息',
        glyph: NdGlyph.copy,
        onPressed: session?.ready == true
            ? SessionToolActions(context, session!).copyRemoteInfo
            : null,
      ),
      menuDivider,
      NdMenuItem(
        '关闭当前标签',
        glyph: NdGlyph.close,
        onPressed: () => _requestCloseTab(tab.id),
      ),
      NdMenuItem(
        '关闭其他标签',
        glyph: NdGlyph.columns,
        onPressed: _tabs.length > 1 ? () => _requestCloseOthers(tab) : null,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final active = _active?.controller;
    final native = widget.native;
    final fullscreen = _fullscreen.value;
    return Scaffold(
      body: Focus(
        focusNode: _deckFocus,
        autofocus: true,
        skipTraversal: true,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Padding(
              padding: EdgeInsets.only(
                top: fullscreen ? 0 : SessionDeckScreen.titleBarHeight,
              ),
              child: ListenableBuilder(
                listenable: active ?? const AlwaysStoppedAnimation(null),
                child: native == null
                    ? const Center(child: Text('远控核心不可用。'))
                    : Stack(
                        fit: StackFit.expand,
                        children: [
                          for (final tab in _tabs)
                            Offstage(
                              key: ObjectKey(tab),
                              offstage: tab != _active,
                              child: LanSessionScreen(
                                native: native,
                                launch: tab.launch,
                                passwordPolicy: _passwords,
                                imeSettings: _imeSettings,
                                deckTab: tab.controller,
                                transfers: _transfers,
                              ),
                            ),
                        ],
                      ),
                builder: (context, child) => SessionPopovers(
                  controller: _popovers,
                  session: active?.session,
                  paused: active?.paused ?? false,
                  onToggleControl: () => active?.toggleControl(),
                  topInset: FloatingControlMenu.anchorClearance,
                  child: child!,
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: SessionDeckScreen.titleBarHeight,
              child: SessionDeckHeader(
                fullscreen: fullscreen,
                menuOpen: _contextMenuOpen,
                child: NdMenu(
                  controller: _tabMenu,
                  width: 208,
                  items: _tabMenuItems(context),
                  onOpenChanged: (open) =>
                      setState(() => _contextMenuOpen = open),
                  anchor: (_) => _DeckBar(
                    key: _barAnchor,
                    tabs: List.unmodifiable(_tabs),
                    active: _active,
                    popovers: _popovers,
                    fullscreen: fullscreen,
                    showDeviceCode: _showDeviceCode,
                    onSelect: _select,
                    onTabMenu: _openTabMenu,
                    closeTabMenu: _tabMenu.close,
                    onCloseTab: _requestCloseTab,
                    onNewTab: _active == null ? null : _quickConnect,
                    onExitFullscreen: () => _setFullscreen(false),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Tab {
  _Tab(this.launch, this.controller);

  SessionWindowLaunch launch;
  final SessionDeckTab controller;
  final anchor = GlobalKey();

  int get id => launch.viewer;
}

class _DeckBar extends StatefulWidget {
  const _DeckBar({
    super.key,
    required this.tabs,
    required this.active,
    required this.popovers,
    required this.fullscreen,
    required this.showDeviceCode,
    required this.onSelect,
    required this.onTabMenu,
    required this.closeTabMenu,
    required this.onCloseTab,
    required this.onNewTab,
    required this.onExitFullscreen,
  });

  final List<_Tab> tabs;
  final _Tab? active;
  final SessionPopoverController popovers;
  final bool fullscreen, showDeviceCode;
  final ValueChanged<_Tab> onSelect;
  final void Function(_Tab, Offset) onTabMenu;
  final ValueChanged<int> onCloseTab;
  final VoidCallback? onNewTab;
  final VoidCallback closeTabMenu, onExitFullscreen;

  @override
  State<_DeckBar> createState() => _DeckBarState();
}

class _DeckBarState extends State<_DeckBar> {
  final _scroll = ScrollController();
  double? _scrollTarget, _stripWidth;

  void _scrollTo(double offset) {
    final position = _scroll.position;
    final target = offset.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (target == (_scrollTarget ?? position.pixels)) return;
    _scrollTarget = target;
    unawaited(
      _scroll
          .animateTo(target, duration: NdMotion.feedback, curve: NdMotion.slide)
          .whenComplete(() {
            if (_scrollTarget == target) _scrollTarget = null;
          }),
    );
  }

  void _revealActive() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final tab = widget.active?.anchor.currentContext?.findRenderObject();
      if (tab == null || !tab.attached) return;
      final viewport = RenderAbstractViewport.of(tab);
      final start = viewport.getOffsetToReveal(tab, 0).offset;
      final end = viewport.getOffsetToReveal(tab, 1).offset;
      final offset = _scrollTarget ?? _scroll.offset;
      if (offset > start || start < end) {
        _scrollTo(start);
      } else if (offset < end) {
        _scrollTo(end);
      }
    });
  }

  @override
  void didUpdateWidget(_DeckBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active ||
        oldWidget.tabs.length != widget.tabs.length) {
      _revealActive();
    }
  }

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_scroll.hasClients) return;
    final delta = event.scrollDelta.dx == 0
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0 || _scroll.position.maxScrollExtent == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      widget.closeTabMenu();
      _scrollTo((_scrollTarget ?? _scroll.offset) + delta);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final tabs = widget.tabs;
    final active = widget.active;
    final fullscreen = widget.fullscreen;
    final platform = Theme.of(context).platform;
    const height = SessionDeckScreen.titleBarHeight;
    final controls = Row(
      children: [
        if (!fullscreen && platform == TargetPlatform.macOS)
          const SizedBox(
            key: ValueKey('session-deck-traffic-lights'),
            width: 76,
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, bounds) {
              final maxStrip = math.max(
                0.0,
                bounds.maxWidth -
                    NdButtonSize.sm.height * (fullscreen ? 2 : 1) -
                    48,
              );
              if (_stripWidth != maxStrip) {
                _stripWidth = maxStrip;
                _revealActive();
              }
              final activeWidth = maxStrip.clamp(208.0, 264.0);
              final compactWidth = maxStrip.clamp(72.0, 132.0);
              final totalWidth =
                  (active == null ? 0.0 : activeWidth) +
                  math.max(0, tabs.length - 1) * compactWidth +
                  NdSpace.xs;
              final scrollBehavior = ScrollConfiguration.of(context);
              return Row(
                children: [
                  SizedBox(
                    width: math.min(maxStrip, totalWidth),
                    height: height,
                    child: ScrollConfiguration(
                      behavior: scrollBehavior.copyWith(
                        dragDevices: {
                          ...scrollBehavior.dragDevices,
                          PointerDeviceKind.mouse,
                        },
                      ),
                      child: SingleChildScrollView(
                        key: const ValueKey('session-deck-tabs-scroll'),
                        controller: _scroll,
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.only(left: NdSpace.xs),
                        child: Listener(
                          onPointerSignal: _wheel,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final (index, tab) in tabs.indexed)
                                SizedBox(
                                  key: tab.anchor,
                                  width: tab == active
                                      ? activeWidth
                                      : compactWidth,
                                  child: GestureDetector(
                                    onSecondaryTapUp: (event) => widget
                                        .onTabMenu(tab, event.globalPosition),
                                    child: _DeckLabel(
                                      tab: tab,
                                      active: tab == active,
                                      separator:
                                          index + 1 < tabs.length &&
                                          tab != active &&
                                          tabs[index + 1] != active,
                                      showDeviceCode: widget.showDeviceCode,
                                      popovers: widget.popovers,
                                      onSelect: () => widget.onSelect(tab),
                                      onClose: () => widget.onCloseTab(tab.id),
                                      closeTabMenu: widget.closeTabMenu,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  NdIconButton(
                    tooltip: '快速连接新设备',
                    glyph: NdGlyph.add,
                    size: NdButtonSize.sm,
                    onPressed: widget.onNewTab,
                  ),
                  if (fullscreen) ...[
                    const Spacer(),
                    NdIconButton(
                      tooltip: '退出全屏',
                      glyph: NdGlyph.fullscreenExit,
                      size: NdButtonSize.sm,
                      onPressed: widget.onExitFullscreen,
                    ),
                  ] else
                    const Expanded(
                      child: WindowDragRegion(child: SizedBox.expand()),
                    ),
                ],
              );
            },
          ),
        ),
        if (!fullscreen && platform == TargetPlatform.windows)
          const WindowCaptionButtons(height: height),
      ],
    );
    return SizedBox(
      key: const ValueKey('session-deck-bar'),
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            key: const ValueKey('session-deck-tab-strip'),
            color: p.fileTabStrip,
          ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            height: NexDeskPalette.line,
            child: ColoredBox(color: p.border),
          ),
          controls,
        ],
      ),
    );
  }
}

class _DeckLabel extends StatelessWidget {
  const _DeckLabel({
    required this.tab,
    required this.active,
    required this.separator,
    required this.showDeviceCode,
    required this.popovers,
    required this.onSelect,
    required this.onClose,
    required this.closeTabMenu,
  });

  final _Tab tab;
  final bool active, separator, showDeviceCode;
  final SessionPopoverController popovers;
  final VoidCallback onSelect, onClose, closeTabMenu;

  Future<void> _toggleMute(BuildContext context) async {
    final controller = tab.controller.session;
    if (controller == null) return;
    final notice = NdToastOverlay.notifier(context);
    try {
      await controller.setVolume(
        controller.volume == 0 ? controller.lastAudibleVolume : 0,
      );
    } on CollaborationIssue catch (issue) {
      notice(issue.message);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: tab.controller,
    builder: (context, _) {
      final p = context.nd;
      final session = tab.controller.session;
      final ready = session?.ready == true;
      final available = session?.displayAvailable == true;
      final label = tab.launch.label;
      final rtt = ready ? session?.info.rttMs : null;
      final color = switch (rtt) {
        null => p.textMuted,
        < 40 => p.greenText,
        <= 100 => p.amberText,
        _ => p.dangerText,
      };
      final sound = session?.volume ?? 0;
      final content = Row(
        children: [
          Expanded(
            child: Row(
              spacing: NdSpace.xs,
              children: [
                if (active)
                  NdIcon(NdGlyph.desktop, size: 14, color: p.accent)
                else
                  NdStatusDot(color: ready ? p.green : p.iconMuted),
                Expanded(
                  child: Text(
                    tab.launch.tabLabel(showDeviceCode),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyle.caption.copyWith(
                      color: active ? p.text : p.textSecondary,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (active) ...[
            TapRegion(
              groupId: popovers.tapGroup,
              child: Tooltip(
                message: '网络诊断',
                child: SizedBox(
                  width: 64,
                  child: Builder(
                    builder: (anchor) => NdButton(
                      variant: NdButtonVariant.ghost,
                      size: NdButtonSize.sm,
                      padding: const EdgeInsets.symmetric(
                        horizontal: NdSpace.xs,
                      ),
                      onPressed: available
                          ? () {
                              closeTabMenu();
                              popovers.toggleDiagnostics(
                                anchor: SessionPopoverController.anchorOf(
                                  anchor,
                                ),
                              );
                            }
                          : null,
                      child: Row(
                        spacing: NdSpace.xs,
                        children: [
                          NdIcon(NdGlyph.signal, size: 14, color: color),
                          Expanded(
                            child: Text(
                              rtt == null ? '—' : '${rtt.round()}ms',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: NdTextStyle.caption
                                  .merge(NdTextStyle.tnum)
                                  .copyWith(color: color),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            TapRegion(
              groupId: popovers.tapGroup,
              child: Builder(
                builder: (anchor) => NdIconButton(
                  tooltip: '隐私与安全',
                  glyph: NdGlyph.shield,
                  size: NdButtonSize.sm,
                  onPressed: available
                      ? () {
                          closeTabMenu();
                          popovers.toggleSecurity(
                            anchor: SessionPopoverController.anchorOf(anchor),
                          );
                        }
                      : null,
                ),
              ),
            ),
            NdIconButton(
              tooltip: sound == 0 ? '恢复远端声音' : '静音远端声音',
              glyph: sound == 0 ? NdGlyph.mute : NdGlyph.audio,
              size: NdButtonSize.sm,
              onPressed: session?.allows(CollaborationCapability.audio) == true
                  ? () {
                      closeTabMenu();
                      unawaited(_toggleMute(context));
                    }
                  : null,
            ),
          ],
          NdIconButton(
            tooltip: '关闭 $label',
            glyph: NdGlyph.close,
            size: NdButtonSize.sm,
            onPressed: onClose,
          ),
        ],
      );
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
              message: tab.launch.tabTooltip,
              child: NdTappable(
                key: ValueKey('session-deck-tab-${tab.id}'),
                selected: active,
                inMutuallyExclusiveGroup: true,
                requestFocusOnTap: true,
                onPressed: onSelect,
                builder: (context, states) {
                  final focus = p.keyboardFocusShadow(
                    states.contains(WidgetState.focused),
                  );
                  final label = Padding(
                    padding: const EdgeInsetsDirectional.only(
                      start: NdSpace.sm,
                    ),
                    child: content,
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
                      child: label,
                    );
                  }
                  return DecoratedBox(
                    decoration: BoxDecoration(
                      color: p.borderStrong,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(NdRadius.md),
                      ),
                      boxShadow: [focus],
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        inset,
                        inset,
                        inset,
                        0,
                      ),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: p.bgCard,
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(NdRadius.md - inset),
                          ),
                        ),
                        child: label,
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
                key: ValueKey('session-deck-separator-${tab.id}'),
                width: inset,
                height: 14,
                child: ColoredBox(color: p.borderStrong),
              ),
            ),
        ],
      );
    },
  );
}
