import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/window_connection.dart';
import '../connection/video_quality.dart';
import '../preview/native_preview.dart';
import '../settings/workspace_preferences.dart';
import '../transfer/transfer_center.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'connection_password.dart';
import '../session/cascading_menu.dart';
import '../session/display_preview_bar.dart';
import '../session/floating_control_menu.dart';
import '../session/session_controller.dart';
import '../session/session_clipboard.dart';
import '../session/session_display_menu.dart';
import '../session/session_display_controller.dart';
import '../session/session_display_modes.dart';
import '../session/session_file_overlay.dart';
import '../session/session_popovers.dart';
import 'native_collaboration.dart';
import 'native_desktop.dart';
import 'remote_modifiers.dart';
import 'remote_surface.dart';
import 'session_status.dart';
import 'session_tools.dart';
import 'session_window.dart';

class LanSessionScreen extends StatefulWidget {
  const LanSessionScreen({
    super.key,
    required this.native,
    required this.launch,
    this.imeSettings,
    this.passwordPolicy,
    this.deckTab,
    this.transfers,
  });

  final NativeDesktop native;
  final SessionWindowLaunch launch;
  final WorkspacePreferences? imeSettings;
  final WindowPasswordPolicy? passwordPolicy;
  final SessionDeckTab? deckTab;
  final TransferCenter? transfers;

  @override
  State<LanSessionScreen> createState() => _LanSessionScreenState();
}

/// A deck owns the window and the active tab. Each tab still owns its viewer.
final class SessionDeckTab extends ChangeNotifier {
  SessionDeckTab({
    required this.popovers,
    required this.fullscreen,
    required this.setFullscreen,
    required this.onRemoved,
    this.onViewerChanged,
  });

  final SessionPopoverController popovers;
  final ValueListenable<bool> fullscreen;
  final Future<void> Function(bool) setFullscreen;
  final VoidCallback onRemoved;
  final ValueChanged<int>? onViewerChanged;
  _LanSessionScreenState? _screen;
  bool _active = false;
  final _carriedKeys = <PhysicalKeyboardKey>{};

  SessionDisplayController? get session => _screen;
  bool get paused => _screen?._controlPaused ?? false;
  bool ignoresShortcut(LogicalKeyboardKey key, int modifiers) {
    final screen = _screen;
    return screen != null &&
        screen._focus.hasFocus &&
        screen.canControl &&
        screen._preferences.ignoresShortcut(key, modifiers);
  }

  bool get forwardsKeyboardShortcuts {
    final screen = _screen;
    return screen != null &&
        screen._focus.hasFocus &&
        screen.canControl &&
        screen._preferences.forwardShortcuts;
  }

  bool hasSessionShortcut(LogicalKeyboardKey key, int modifiers) {
    final screen = _screen;
    return screen != null &&
        screen._focus.hasFocus &&
        screen._sessionShortcutFor(key, modifiers) != null;
  }

  VoidCallback? get pinToWall => switch (_screen) {
    final screen? when screen._canPin => screen._pinToWall,
    _ => null,
  };

  void setActive(bool active) {
    if (_active == active) return;
    _active = active;
    _carriedKeys.clear();
    if (active) {
      _carriedKeys.addAll(HardwareKeyboard.instance.physicalKeysPressed);
    }
    _screen?._activationChanged();
  }

  bool _ignoreCarriedKey(KeyEvent event) {
    final key = event.physicalKey;
    if (event is KeyDownEvent) {
      _carriedKeys.remove(key);
      return false;
    }
    if (event is KeyUpEvent) return _carriedKeys.remove(key);
    return _carriedKeys.contains(key);
  }

  void focusRemote() => _screen?._requestRemoteFocus();
  void toggleControl() => _screen?._toggleControl();
  Future<Object?> connectionPrompt(Map<Object?, Object?> data) async =>
      _screen?._connectionPrompt(data);

  Future<void> close({required bool confirmed}) async {
    await _screen?._confirmClose(confirmed: confirmed);
  }

  void _changed() => notifyListeners();

  @override
  void dispose() {
    _screen = null;
    super.dispose();
  }
}

class _LanSessionScreenState extends State<LanSessionScreen>
    with WidgetsBindingObserver
    implements SessionDisplayController {
  final _focus = FocusNode(debugLabel: 'remote desktop');
  final _controlMenu = NdMenuController();
  late final _popovers =
      widget.deckTab?.popovers ??
      SessionPopoverController(focusRemote: _requestRemoteFocus);
  final _surfaceKey = GlobalKey();
  late final _transfers = widget.transfers ?? TransferCenter(widget.native);
  int? _viewer, _texture;
  late int _tabViewer = widget.launch.viewer;
  Future<void>? _replacing;
  final _poller = SessionPoller();
  late final _session = SessionController(
    widget.native,
    byId: widget.launch.origin != null,
  );
  String? _issue;
  PreviewState get _frames => _session.frames;
  DesktopInfo get _info => _session.info;
  late final _passwords =
      widget.passwordPolicy ??
      WindowPasswordPolicy(
        widget.native,
        widget.launch.preferences.savePasswords,
      );
  late bool _canUseSaved = widget.launch.saved;
  bool _askingPassword = false;
  bool _qualityDefaultsDone = false;
  bool _qualityPending = false;
  Future<VideoQuality>? _defaultRequest;
  int _manualQualityRequests = 0;
  @override
  bool get changingQuality => _manualQualityRequests != 0;
  VideoQuality? _applied;
  ToolbarState get _toolbar => _session.toolbar;
  late SessionDisplayModes _modes;
  bool get _switching => _session.switchingDisplay;
  late SurfaceScale _scale =
      SurfaceScale.values[widget.launch.preset.scale?.clamp(
            0,
            SurfaceScale.values.length - 1,
          ) ??
          (_preferences.enabled('actual_pixels') ? 1 : 0)];
  late bool _liftShadows = widget.launch.preset.liftShadows ?? false;
  late int? _zoomPercent = widget.launch.preset.zoomPercent;
  @override
  final measurements = SurfaceMeasurements();
  @override
  bool setSharpness(int percent) =>
      mounted &&
      _viewer != null &&
      widget.native.preview.setSharpness(_viewer!, percent);
  late VideoQuality _videoQuality =
      widget.launch.preset.quality ?? _preferences.videoQuality();
  int? _volume;
  bool _volumeApplied = false;
  final _localShortcuts = <PhysicalKeyboardKey>{};
  Future<void> _presetWrites = Future.value();
  Future<void>? _fullscreenChange;
  bool _windowFullscreen = false;
  bool get _full => widget.deckTab?.fullscreen.value ?? _windowFullscreen;
  late bool _scaleCursor = _preferences.scaleCursor;
  bool _menuOpen = false;
  @override
  late final clipboard = SessionClipboard(widget.launch.syncClipboard);
  @override
  late RemoteImeMode? imeModeOverride = widget.launch.imeModeOverride;
  late bool _controlPaused = widget.launch.controlPaused;
  bool _appVisible = true, _appFocused = true;
  bool get _active => widget.deckTab?._active ?? true;
  bool get _videoVisible => _active && _appVisible;
  bool _confirmingClose = false;
  bool _closing = false;
  SessionTabReturn? _tabReturn;
  bool _pinning = false;
  static const _transitionTimeout = Duration(seconds: 3);
  bool _restoreFocus = false;
  ModalRoute<dynamic>? _route;
  bool get _acceptsInput =>
      mounted &&
      _active &&
      !_closing &&
      !_confirmingClose &&
      !_menuOpen &&
      _route?.isCurrent != false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Rebuild the surface and its clipboard binding whenever a local route
    // covers this session. Check the live route again in async callbacks.
    _route = ModalRoute.of(context);
  }

  void _requestRemoteFocus() {
    if (!_acceptsInput || !_appFocused) return;
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused != null &&
        (!focused.mounted ||
            focused.findAncestorWidgetOfExactType<EditableText>() != null)) {
      return;
    }
    _focus.requestFocus();
  }

  WorkspacePreferences? _updatedPreferences;
  WorkspacePreferences get _preferences =>
      _updatedPreferences ?? widget.launch.preferences;

  void _applyImeSettings(WorkspacePreferences? settings) {
    _updatedPreferences = settings == null
        ? null
        : _preferences.withImeSettings(settings);
  }

  @override
  void didUpdateWidget(LanSessionScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.imeSettings != oldWidget.imeSettings ||
        widget.launch.preferences != oldWidget.launch.preferences) {
      _applyImeSettings(widget.imeSettings);
    }
  }

  bool get _canPin =>
      !_closing && !_pinning && _viewer != null && _texture != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _applyImeSettings(widget.imeSettings);
    if (widget.deckTab case final tab?) {
      tab._screen = this;
      WidgetsBinding.instance.addPostFrameCallback((_) => _notifyDeck());
    } else {
      SessionWindow.onCloseRequested(
        _confirmClose,
        prompt: _connectionPrompt,
        onSavePasswords: _passwords.update,
        onImeSettings: (value) => setState(() => _applyImeSettings(value)),
        onFullscreenChanged: (enabled) {
          if (mounted && enabled != _full) {
            _setMenu(false);
            setState(() => _windowFullscreen = enabled);
          }
        },
      );
    }
    _viewer = widget.launch.viewer;
    _session.attach(
      widget.launch.viewer,
      connectedAt: widget.launch.connectedAt,
      virtualStartup: widget.launch.virtualStartup,
      connectionAttempt: widget.launch.connectionAttempt,
    );
    _startModes();
    unawaited(_attach(widget.launch.viewer));
    if (widget.deckTab == null &&
        (widget.launch.preset.fullscreen ??
            _preferences.enabled('fullscreen'))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _viewer != null) unawaited(_fullscreen(true));
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_appFocused && state != AppLifecycleState.resumed) {
      _restoreFocus = _acceptsInput && _focus.hasPrimaryFocus;
    }
    _appFocused = state == AppLifecycleState.resumed;
    if (!_closing && state != AppLifecycleState.resumed) {
      _focus.unfocus();
      _release();
    }
    final visible = switch (state) {
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
      _ => true,
    };
    if (_appVisible != visible) {
      _appVisible = visible;
      if (_active) _updateVideoVisibility();
    }
    if (_appFocused && _restoreFocus) {
      _restoreFocus = false;
      _requestRemoteFocus();
    }
  }

  void _activationChanged() {
    if (!_active) {
      clipboard.cancelManual();
      _focus.unfocus();
      _menuOpen = false;
      if (!_closing) {
        _release();
        if (_viewer != null) _modes.leaveView();
      }
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _requestRemoteFocus();
      });
    }
    _updateVideoVisibility();
  }

  void _updateVideoVisibility() {
    if (_viewer case final viewer? when !_closing) {
      widget.native.preview.setVideoVisible(viewer, _videoVisible);
      if (_texture != null) _pollSession(viewer);
    }
  }

  void _notifyDeck() {
    final tab = widget.deckTab;
    if (mounted && tab != null && tab._screen == this) {
      tab._changed();
    }
  }

  bool get _canReconnect =>
      _active &&
      !_closing &&
      !_confirmingClose &&
      _viewer == null &&
      _replacing == null;

  Future<void> _reconnect() async {
    if (!_canReconnect || _askingPassword) return;
    _askingPassword = true;
    final ConnectionPassword? password;
    try {
      await _passwords.refresh();
      if (!mounted || !_canReconnect) return;
      final entered = await askConnectionPassword(
        context,
        target: _targetLabel,
        saved: _canUseSaved,
        offersCollaboration: widget.native.collaboration != null,
        permissions:
            widget.launch.permissions ?? widget.launch.settings.permissions,
        passwordPolicy: _passwords,
      );
      if (!mounted || entered == null || !_canReconnect) return;
      await _passwords.refresh();
      if (!mounted || !_canReconnect) return;
      password = entered.withSavePolicy(_passwords.value);
    } finally {
      _askingPassword = false;
    }
    if (password == null) {
      setState(() => _issue = '已关闭保存密码，请重新连接并手动输入密码。');
      return;
    }
    final id = widget.native.connectTarget(
      widget.launch.address,
      widget.launch.port,
      widget.launch.origin,
      password,
      forceRelay: widget.launch.settings.forceRelay,
      transportEngine: widget.launch.transportEngine,
    );
    if (id == 0) {
      setState(() {
        _issue = widget.native.viewerPoolFull
            ? NativeDesktop.viewerLimitMessage
            : '请输入有效的连接密码。';
      });
      return;
    }
    try {
      await (_replacing = _replaceViewer(id));
    } finally {
      _replacing = null;
    }
  }

  Future<void> _replaceViewer(int id) async {
    final preview = widget.native.preview;
    final registered = await SessionWindow.replaceViewer(_tabViewer, id);
    if (!mounted || !registered) {
      preview.release(id);
      if (mounted) {
        setState(() => _issue = '当前窗口无法更新会话，请关闭此标签后重新连接。');
      }
      return;
    }
    _tabViewer = id;
    _tabReturn = null;
    widget.deckTab?.onViewerChanged?.call(id);
    setState(() {
      _viewer = id;
      _issue = null;
      _session.attach(id);
      _resetQualityDefaults();
      _volumeApplied = false;
    });
    _startModes();
    unawaited(_attach(id));
  }

  void _startModes() {
    _modes = SessionDisplayModes(this)..addListener(_modesChanged);
  }

  void _modesChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _attach(int id) async {
    final preview = widget.native.preview;
    final initial = _preferences.get<int>('sharpness') ?? 100;
    if (!widget.launch.fromWall && initial != 100) setSharpness(initial);
    preview.setVideoVisible(id, _videoVisible);
    try {
      final texture = await preview.attachTexture(
        id,
        accelerated: _preferences.enabled(
          'accelerated_rendering',
          defaultValue: true,
        ),
        onFallback: (texture) {
          if (mounted && _viewer == id && _texture != null) {
            setState(() => _texture = texture);
          }
        },
      );
      if (!mounted || _viewer != id) {
        await preview.detachTexture(id);
        return;
      }
      if (texture == null) {
        _attachmentFailed('无法创建远控视频纹理。');
        return;
      }
      setState(() => _texture = texture);
      _requestRemoteFocus();
      _notifyDeck();
      // Publish a new background tab's state before its slower polling starts.
      if (widget.deckTab != null && !_videoVisible) _refresh(id);
      if (_viewer == id) _pollSession(id);
    } on PlatformException {
      if (mounted && _viewer == id) _attachmentFailed('无法创建远控视频纹理。');
    } on MissingPluginException {
      if (mounted && _viewer == id) _attachmentFailed('当前桌面构建缺少视频纹理。');
    }
  }

  @override
  Future<bool> setRenderingAcceleration(bool enabled) async {
    final id = _viewer;
    if (id == null || _texture == null) return false;
    final texture = await widget.native.preview.setRenderingAcceleration(
      id,
      enabled,
    );
    if (!mounted || _viewer != id || texture == null) return false;
    setState(() => _texture = texture);
    return true;
  }

  void _attachmentFailed(String issue) {
    unawaited(_finishClose(issue: issue));
  }

  void _pollSession(int id) {
    final interval = _videoVisible
        ? const Duration(milliseconds: 100)
        : const Duration(seconds: 1);
    _poller.start(interval, () => _refresh(id));
  }

  void _refresh(int id) {
    if (_viewer != id) return;
    final update = _session.refresh(
      autoVirtualDisplay: !_controlPaused && _preferences.autoVirtualDisplay,
      enableDefaultLock: _preferences.lockRemoteOnDisconnect,
    );
    if (update.reconnecting || update.lostReady) {
      _resetQualityDefaults();
      _defaultRequest = null;
      _applied = null;
    }
    if (update.reconnecting) _modes.newConnection();
    if (_session.issue case final error?) {
      if (_frames.status == 14) _canUseSaved = false;
      // Keep the tab registered for a manual reconnect. Only an explicit
      // disconnect ends all views of a shared viewer.
      unawaited(_stop(issue: error));
      return;
    }
    if (_session.ready) {
      if (_info.savedCredentials case final saved?) {
        _canUseSaved = saved;
      }
      if (!_qualityDefaultsDone || !_volumeApplied) {
        _applySessionDefaults(id, _toolbar);
      }
    }
    if (update.releaseInput) _release();
    if (update.changed) {
      setState(() {});
      _notifyDeck();
    }
    if (_active) {
      _modes.checkStartup(
        View.of(context).display.size,
        defer: _session.deferPhysicalPreset,
      );
    }
  }

  void _applySessionDefaults(int viewer, ToolbarState toolbar) {
    final native = widget.native.collaboration;
    if (native == null) {
      _qualityDefaultsDone = true;
      _volumeApplied = true;
      return;
    }
    final capabilities = toolbar.grant;
    if (capabilities == null) return;
    if (!_volumeApplied) {
      _volumeApplied = true;
      final level =
          _volume ??
          widget.launch.preset.volume ??
          (_preferences.enabled('play_sound', defaultValue: true)
              ? toolbar.volume
              : 0);
      if (capabilities & CollaborationCapability.audio.bit != 0 &&
          level != toolbar.volume) {
        unawaited(
          native
              .request(viewer, {'operation': 'volume', 'level': level})
              .then<void>((_) {})
              .onError<CollaborationIssue>((_, _) {}),
        );
      }
    }
    if (_qualityDefaultsDone ||
        _qualityPending ||
        _session.quality.waiting ||
        _menuOpen) {
      return;
    }
    _qualityPending = true;
    final epoch = _session.quality.revision;
    final quality = _videoQuality;
    bool current() => _viewer == viewer && epoch == _session.quality.revision;
    final request = _defaultRequest = native.setQuality(viewer, quality);
    unawaited(
      request
          .then<void>((applied) {
            if (!mounted || !current()) return;
            setState(() {
              _qualityDefaultsDone = true;
              _applied = applied;
            });
            if (!quality.accepts(applied)) {
              NdToastOverlay.show(context, '被控端只应用了部分画质设置。');
            }
          })
          .onError<CollaborationIssue>((error, _) {
            if (!mounted || !current()) return;
            if (error.transient &&
                _session.quality.retry(() {
                  if (mounted && current() && _session.ready) {
                    _applySessionDefaults(viewer, _toolbar);
                  }
                }, limit: 3)) {
              return;
            }
            _qualityDefaultsDone = true;
            NdToastOverlay.show(context, '被控端未确认默认画质。${error.message}');
          })
          .whenComplete(() {
            if (identical(_defaultRequest, request)) _defaultRequest = null;
            if (mounted && current()) _qualityPending = false;
          }),
    );
  }

  void _resetQualityDefaults({bool confirmed = false}) {
    _session.quality.invalidate();
    _qualityPending = false;
    _qualityDefaultsDone = confirmed;
  }

  void _rememberSession() {
    final identity = widget.launch.identity ?? _info.identity;
    if (!_preferences.rememberPresets || identity == null) return;
    final preset = SavedSessionPreset(
      fullscreen: _full,
      scale: _scale.index,
      zoomPercent: _zoomPercent,
      liftShadows: _liftShadows,
      quality: _videoQuality,
      volume: _volume ?? widget.launch.preset.volume,
    );
    final native = widget.native;
    final origin = widget.launch.origin;
    _presetWrites = _presetWrites.then((_) async {
      try {
        await preset.save(native, origin, identity);
      } on StateError {
        if (mounted) {
          NdToastOverlay.show(context, '无法保存此设备的连接预设。');
        }
      }
    });
  }

  void _release() {
    _localShortcuts.clear();
    _session.release();
  }

  Future<Object?> _connectionPrompt(Map<Object?, Object?> data) async {
    if (!mounted || !_active || _closing || _confirmingClose) return null;
    _popovers.closeAll();
    if (_controlMenu.isOpen) {
      // Closing the floating menu synchronously releases input via _setMenu.
      _controlMenu.close();
    } else {
      _release();
    }
    return showConnectionPrompt(context, data, passwordPolicy: _passwords);
  }

  Future<void> _stop({String? issue, bool disconnect = false}) async {
    if (widget.deckTab == null) _popovers.closeAll();
    _resetQualityDefaults();
    if (_viewer != null) {
      _modes.removeListener(_modesChanged);
      _modes.dispose();
    }
    _poller.stop();
    _release();
    if (widget.deckTab == null && _full && !_closing) {
      unawaited(_fullscreen(false));
    }
    final viewer = _viewer;
    setState(() {
      _viewer = null;
      _texture = null;
      _applied = null;
      _session.clear();
      _issue = issue;
      _menuOpen = false;
    });
    _notifyDeck();
    if (viewer != null) {
      if (disconnect) {
        widget.native.preview.forceDisconnect(viewer);
        unawaited(SessionWindow.viewerEnded(_tabViewer));
      } else {
        widget.native.preview.release(viewer);
      }
      await widget.native.preview.detachTexture(viewer);
    }
  }

  Future<void> _confirmClose({
    bool confirmed = false,
    bool disconnect = false,
  }) async {
    if (_confirmingClose && !confirmed) return;
    if (_closing) return;
    _confirmingClose = true;
    _focus.unfocus();
    _release();
    try {
      if (_replacing case final pending?) {
        await pending;
        if (!mounted || _closing) return;
      }
      final viewer = _viewer;
      if (!confirmed &&
          viewer != null &&
          sessionError(
                widget.native.preview.inspect(viewer).status,
                byId: widget.launch.origin != null,
              ) ==
              null) {
        final agreed = await confirmSessionEnd(
          context,
          _targetLabel,
          closingView: !disconnect,
        );
        if (!mounted || agreed != true || _closing || _viewer != viewer) return;
      }
      await _finishClose(disconnect: disconnect);
    } finally {
      _confirmingClose = false;
    }
  }

  Future<void> _finishClose({String? issue, bool disconnect = false}) async {
    if (_closing) return;
    _closing = true;
    // _stop clears the controller before the runner can remove the tab.
    // A failed close can be retried after the viewer has been released.
    final returned = _tabReturn ??= SessionTabReturn(
      _tabViewer,
      tabEpoch: launch.tabEpoch,
      connectionAttempt: _session.ready ? _info.connectionAttempt : null,
      // The host may cap an accepted request. Only return its original
      // preference, never the negotiated cap or an outstanding choice.
      preferredQuality: _applied == null ? null : _videoQuality,
      controlPaused:
          _controlPaused || !_info.canInput || _info.mediaInterrupted,
    );
    try {
      await _stop(
        issue: issue,
        disconnect: disconnect,
      ).timeout(_transitionTimeout);
    } catch (_) {
      // The reference was released synchronously. The runner may be exiting.
    }
    if (!mounted) return;
    final tab = widget.deckTab;
    var closed = false;
    try {
      final close = tab == null
          ? SessionWindow.close(returned)
          : SessionWindow.tabClosed(returned);
      closed = await close.timeout(_transitionTimeout);
    } catch (_) {
      // Leave the close action available for a retry.
    }
    if (!mounted) return;
    if (closed) {
      tab?.onRemoved();
    } else {
      _closing = false;
      setState(() => _issue = '会话已结束，无法关闭此标签，请重试。');
      _notifyDeck();
    }
  }

  Future<void> _pinToWall() async {
    final id = _viewer;
    if (id == null || !_canPin || _confirmingClose) return;
    _pinning = true;
    try {
      final shown = await SessionWindow.pinToWall(_tabViewer);
      if (!shown && mounted && _viewer == id && !_closing) {
        NdToastOverlay.show(context, '未能在屏幕墙中显示，当前远控不受影响。');
      }
    } finally {
      _pinning = false;
    }
  }

  void _selectDisplay(String? display) {
    if (display == null ||
        _viewer == null ||
        _modes.preview != null ||
        _modes.busy) {
      return;
    }
    _localShortcuts.clear();
    _session.selectDisplay(display, () {
      if (mounted) setState(() {});
    });
  }

  void _shortcut(List<int> keys) {
    final viewer = _viewer;
    if (viewer == null || !canControl) {
      return;
    }
    final sent = sendRemoteChord(
      keys,
      (key, down) => widget.native.send(
        viewer,
        DesktopAction.key,
        generation: _info.generation,
        code: key,
        down: down,
      ),
    );
    if (!sent) _release();
  }

  Future<void> _fullscreen(bool enabled, {bool remember = false}) =>
      _fullscreenChange ??= _applyFullscreen(
        enabled,
        remember: remember,
      ).whenComplete(() => _fullscreenChange = null);

  Future<void> _applyFullscreen(bool enabled, {required bool remember}) async {
    _release();
    try {
      if (widget.deckTab case final tab?) {
        await tab.setFullscreen(enabled);
      } else {
        await widget.native.preview.setFullscreen(enabled);
      }
      if (mounted) {
        if (widget.deckTab == null) {
          setState(() => _windowFullscreen = enabled);
        }
        if (remember) _rememberSession();
      }
    } on PlatformException {
      if (mounted) {
        NdToastOverlay.show(context, '无法切换全屏。');
      }
    } on MissingPluginException {
      if (mounted) {
        NdToastOverlay.show(context, '当前构建缺少全屏支持。');
      }
    }
  }

  @override
  void dispose() {
    _resetQualityDefaults();
    if (widget.passwordPolicy == null) _passwords.dispose();
    clipboard.dispose();
    WidgetsBinding.instance.removeObserver(this);
    if (widget.deckTab case final tab?) {
      if (tab._screen == this) tab._screen = null;
    } else {
      SessionWindow.onCloseRequested(null);
    }
    if (_viewer != null) {
      _modes.removeListener(_modesChanged);
      _modes.dispose();
    }
    _poller.stop();
    if (!_closing) _release();
    _session.clear();
    if (widget.deckTab == null && _full) {
      unawaited(
        widget.native.preview.setFullscreen(false).catchError((Object _) {}),
      );
    }
    if (_viewer case final viewer?) {
      widget.native.preview.release(viewer);
      unawaited(widget.native.preview.detachTexture(viewer));
    }
    _focus.dispose();
    if (widget.transfers == null) _transfers.dispose();
    super.dispose();
  }

  String get _targetLabel => widget.launch.label;
  bool get _controlling =>
      _info.canInput && !_info.mediaInterrupted && !_controlPaused;

  @override
  Widget build(BuildContext context) {
    if (!_active) return const SizedBox.expand();
    final viewer = _viewer;
    final texture = _texture;
    final active = _frames.status == 2;
    return TransferScope(
      center: _transfers,
      child: Scaffold(
        body: SafeArea(
          child: viewer == null
              ? _login()
              : Focus(
                  autofocus: true,
                  skipTraversal: true,
                  onKeyEvent: (_, event) => _onShortcut(event)
                      ? KeyEventResult.handled
                      : KeyEventResult.ignored,
                  child: SessionDisplayMenu(
                    session: this,
                    modes: _modes,
                    onOpenChanged: _setMenu,
                    layout: (context, _, displayBranch) {
                      final surface = active && texture != null
                          ? _surface(viewer, texture)
                          : _waiting(viewer);
                      final pin = _canPin ? _pinToWall : null;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_modes.preview != null) DisplayPreviewBar(_modes),
                          Expanded(
                            child: _withPopovers(
                              SessionFileArea(
                                session: this,
                                preview: widget.native.preview,
                                active: active,
                                child: FloatingControlMenu(
                                  controller: _controlMenu,
                                  session: this,
                                  modes: _modes,
                                  popovers: _popovers,
                                  displayBranch: displayBranch,
                                  paused: _controlPaused,
                                  fullscreen: _full,
                                  onOpenChanged: _setMenu,
                                  onFullscreen: _toggleFullscreen,
                                  onKeys: _shortcut,
                                  onImeChanged: _changeIme,
                                  onEnd: () => _confirmClose(disconnect: true),
                                  onToggleControl: _toggleControl,
                                  onPinToWall: pin,
                                  surface: surface,
                                ),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
        ),
      ),
    );
  }

  Widget _withPopovers(Widget child) => widget.deckTab != null
      ? child
      : SessionPopovers(
          controller: _popovers,
          session: this,
          paused: _controlPaused,
          onToggleControl: _toggleControl,
          topInset: FloatingControlMenu.anchorClearance,
          child: child,
        );

  void _changeIme(RemoteImeMode mode) {
    if (mode == RemoteImeMode.local && !canLocalIme) return;
    _release();
    setState(() => imeModeOverride = mode);
    _requestRemoteFocus();
  }

  void _toggleControl() {
    final id = _viewer;
    if (id == null || !_active || !controlAvailable || !_info.canInput) return;
    if (_controlPaused) {
      _refresh(id);
      if (_viewer != id ||
          !controlAvailable ||
          !_info.canInput ||
          _modes.busy ||
          _modes.preview != null) {
        return;
      }
    }
    _release();
    setState(() => _controlPaused = !_controlPaused);
    _notifyDeck();
    if (!_controlPaused) _requestRemoteFocus();
  }

  void _setMenu(bool open) {
    if (!mounted || _closing || _viewer == null || open == _menuOpen) return;
    if (open) _focus.unfocus();
    _release();
    setState(() => _menuOpen = open);
  }

  void _toggleFullscreen() {
    if (_closing) return;
    _setMenu(false);
    unawaited(_fullscreen(!_full, remember: true));
  }

  SessionShortcut? _sessionShortcutFor(LogicalKeyboardKey key, int modifiers) {
    if (!_active || _menuOpen || _closing) return null;
    if (_preferences.ignoresShortcut(key, modifiers)) return null;
    for (final action in [
      SessionShortcut.fullscreen,
      SessionShortcut.windowsSecurity,
      SessionShortcut.nextDisplay,
      if (_canPin) SessionShortcut.wall,
    ]) {
      final binding = _preferences.shortcut(action);
      if (binding.modifiers == modifiers && binding.key == key.keyId) {
        return action;
      }
    }
    return null;
  }

  bool _onShortcut(KeyEvent event) {
    if (!_acceptsInput || !_appFocused) return false;
    if (widget.deckTab?._ignoreCarriedKey(event) == true) return true;
    if (_popovers.handleEscape(event)) {
      if (event is KeyDownEvent) _release();
      return true;
    }
    if (event is KeyUpEvent) return _localShortcuts.remove(event.physicalKey);
    if (event is! KeyDownEvent) {
      return _localShortcuts.contains(event.physicalKey);
    }
    _localShortcuts.remove(event.physicalKey);
    final action = _sessionShortcutFor(
      event.logicalKey,
      SessionHotkey.activeModifiers(),
    );
    if (action == null) return false;
    _release();
    switch (action) {
      case SessionShortcut.fullscreen:
        _toggleFullscreen();
      case SessionShortcut.windowsSecurity:
        _shortcut(windowsSecurityKeys);
      case SessionShortcut.nextDisplay:
        if (_frames.status == 2 && _info.displays.length > 1) {
          final current = _info.displays.indexWhere(
            (display) => display.id == _info.selected,
          );
          _selectDisplay(
            _info.displays[(current + 1) % _info.displays.length].id,
          );
        }
      case SessionShortcut.wall:
        unawaited(_pinToWall());
      case SessionShortcut.synchronize:
        break;
    }
    _localShortcuts.add(event.physicalKey);
    return true;
  }

  Widget _surface(int viewer, int texture) {
    final notice =
        _switching ||
        _info.mediaInterrupted ||
        !_info.canInput ||
        _controlPaused ||
        const {
          'display_changed',
          'capture_unavailable',
          'input_unavailable',
        }.contains(_info.notice);
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(
          color: NexDeskPalette.videoBackdrop,
          child: SessionClipboardBinding(
            session: this,
            focus: _focus,
            active: _acceptsInput,
            child: RemoteSurface(
              key: _surfaceKey,
              send: _sendSurfaceInput,
              cursorChanges: widget.native.cursorChanges,
              viewer: viewer,
              texture: texture,
              focus: _focus,
              frameWidth: _frames.width,
              frameHeight: _frames.height,
              generation: _info.generation,
              canInput: _acceptsInput && canControl,
              imeMode: effectiveImeMode,
              onCommitText: SessionToolActions(context, this).imeSender(),
              scale: _scale,
              measurements: measurements,
              zoomPercent: _zoomPercent,
              liftShadows: _liftShadows,
              wheelSpeed: _preferences.wheelSpeed,
              invertWheel: _preferences.enabled('invert_wheel'),
              swapButtons: _preferences.enabled('swap_buttons'),
              forwardShortcuts: _preferences.forwardShortcuts,
              scaleCursor: scaleCursor,
              remoteOs: _info.remoteOs,
              modifierMapping: _preferences.modifierMapping,
              ignoredShortcuts: _preferences.ignoredShortcuts,
              beforePaste: clipboard.beforePaste,
              afterCopy: clipboard.afterCopy,
              onShortcut: _onShortcut,
            ),
          ),
        ),
        if (notice)
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: Align(
              alignment: Alignment.centerLeft,
              child: IgnorePointer(
                child: Semantics(
                  liveRegion: true,
                  child: NdGlassChip(label: _currentStatus),
                ),
              ),
            ),
          ),
      ],
    );
  }

  bool _sendSurfaceInput(
    int viewer,
    DesktopAction action, {
    int generation = 0,
    int x = 0,
    int y = 0,
    int code = 0,
    bool down = false,
    String display = '',
  }) =>
      (action == DesktopAction.release ||
          viewer == _viewer && _acceptsInput && _appFocused && canControl) &&
      widget.native.send(
        viewer,
        action,
        generation: generation,
        x: x,
        y: y,
        code: code,
        down: down,
        display: display,
      );

  Widget _waiting(int viewer) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(NdSpace.xxl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_targetLabel, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: NdSpace.md),
          Semantics(liveRegion: true, child: Text(_currentStatus)),
          const SizedBox(height: NdSpace.md),
          if (_frames.status == 12) ...[
            const Text('请与被控端核对设备指纹。'),
            const SizedBox(height: NdSpace.md),
            SelectableText(_info.identity ?? '', textAlign: TextAlign.center),
            const SizedBox(height: NdSpace.md),
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => widget.native.trust(viewer),
              child: const Text('指纹一致，继续连接'),
            ),
          ] else
            const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
    ),
  );

  @override
  SessionWindowLaunch get launch => widget.launch;
  @override
  int get viewer => _viewer ?? 0;
  @override
  DesktopInfo get info => _info;
  @override
  PreviewState get frames => _frames;
  @override
  WorkspacePreferences get preferences => _preferences;
  @override
  NativeCollaboration? get collaboration => widget.native.collaboration;
  @override
  bool get ready => _viewer != null && _frames.status == 2;
  @override
  DateTime? get connectedAt => _session.connectedAt;
  @override
  bool get displayAvailable => ready && !_closing;
  @override
  bool get switchingDisplay => _switching;
  @override
  bool get canControl =>
      _active &&
      displayAvailable &&
      _controlling &&
      !_switching &&
      !_modes.busy &&
      _modes.preview == null;
  @override
  bool allows(CollaborationCapability c) =>
      displayAvailable && (_toolbar.grant ?? 0) & c.bit != 0;
  @override
  VideoQuality get preferredQuality => _videoQuality;
  @override
  VideoQuality? get appliedQuality => _applied;
  @override
  SurfaceScale get scale => _scale;
  @override
  int? get zoomPercent => _zoomPercent;
  @override
  bool get liftShadows => _liftShadows;
  @override
  bool quickDisplays = false;
  @override
  void setQuickDisplays(bool value) => setState(() => quickDisplays = value);

  @override
  bool get scaleCursor => _scaleCursor;
  @override
  bool setScaleCursor(bool value) {
    if (!mounted || _closing) return false;
    if (value != _scaleCursor) setState(() => _scaleCursor = value);
    return true;
  }

  @override
  bool? get lockOnDisconnect => _session.lockOnDisconnect;
  @override
  bool get settingLockOnDisconnect => _session.settingLockOnDisconnect;
  @override
  Future<void> setLockOnDisconnect(bool enabled) =>
      _session.setLockOnDisconnect(enabled, () {
        if (!mounted || _closing) return;
        setState(() {});
        _notifyDeck();
      });
  @override
  void release() => _release();
  @override
  void selectDisplay(String id) => _selectDisplay(id);
  @override
  void setScale(SurfaceScale value, {int? percent}) {
    if (!displayAvailable) return;
    _release();
    setState(() {
      _scale = value;
      _zoomPercent = percent;
    });
    _rememberSession();
  }

  @override
  void setLiftShadows(bool value) {
    setState(() => _liftShadows = value);
    _rememberSession();
  }

  @override
  int get volume => _toolbar.volume;
  @override
  int get lastAudibleVolume => _session.lastAudibleVolume;
  @override
  Future<void> setVolume(int level, {bool remember = true}) async {
    if (!allows(CollaborationCapability.audio)) return;
    final id = viewer;
    await collaboration!.request(id, {'operation': 'volume', 'level': level});
    if (mounted && viewer == id) {
      setState(() {
        _volume = level;
        _session.setVolume(level);
      });
      _notifyDeck();
      if (remember) _rememberSession();
    }
  }

  @override
  Future<VideoQuality> changeQuality(VideoQuality quality) {
    if (!displayAvailable) {
      return Future.error(const CollaborationIssue('disconnected'));
    }
    final id = viewer;
    final owner = _session.quality.owner;
    setState(() => ++_manualQualityRequests);
    _notifyDeck();
    final task = _session.quality.run(() async {
      final backend = collaboration;
      if (!mounted ||
          viewer != id ||
          !displayAvailable ||
          backend == null ||
          owner != _session.quality.owner) {
        throw const CollaborationIssue('disconnected');
      }
      // A launch/default request already sent to the host must finish before a manual change.
      final pending = _defaultRequest;
      _resetQualityDefaults(confirmed: true);
      final epoch = _session.quality.revision;
      if (pending != null) {
        try {
          final applied = await pending;
          if (mounted && viewer == id && epoch == _session.quality.revision) {
            setState(() => _applied = applied);
          }
        } on CollaborationIssue {
          // The explicit request still gets its own attempt.
        }
      }
      if (!mounted ||
          epoch != _session.quality.revision ||
          viewer != id ||
          !displayAvailable ||
          !_session.ownsQuality(owner)) {
        throw const CollaborationIssue('disconnected');
      }
      try {
        final applied = await backend.setQuality(id, quality);
        if (!mounted ||
            epoch != _session.quality.revision ||
            viewer != id ||
            !_session.ownsQuality(owner)) {
          throw const CollaborationIssue('disconnected');
        }
        setState(() {
          _videoQuality = quality;
          _applied = applied;
        });
        _rememberSession();
        return applied;
      } on CollaborationIssue {
        if (mounted && epoch == _session.quality.revision && _applied == null) {
          _resetQualityDefaults();
        }
        rethrow;
      }
    });
    return task.whenComplete(() {
      if (mounted) {
        setState(() => --_manualQualityRequests);
        _notifyDeck();
      }
    });
  }

  String get _currentStatus => switch (_frames.status) {
    2 when _info.mediaInterrupted => mediaRecoveryNotice,
    2 when _switching => '正在切换显示器…',
    2 when _info.notice == 'display_changed' => '显示器发生变化，已切换到可用来源',
    2 when _info.notice == 'capture_unavailable' => '无法切换到该显示器',
    2 when !_info.canInput && _info.inputRestriction != null =>
      '仅观看 · ${_info.inputRestriction}',
    2 => '已连接 · ${controlAction(_controlPaused).status}',
    _ => sessionProgress(_frames.status),
  };

  Widget _login() => Center(
    child: Padding(
      padding: const EdgeInsets.all(NdSpace.xxl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_targetLabel, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: NdSpace.md),
          if (_issue case final issue?) ...[
            Semantics(
              liveRegion: true,
              child: Text(issue, textAlign: TextAlign.center),
            ),
            const SizedBox(height: NdSpace.lg),
          ],
          OverflowBar(
            alignment: MainAxisAlignment.center,
            spacing: NdSpace.sm,
            overflowSpacing: 6,
            children: [
              NdButton(
                variant: NdButtonVariant.ghost,
                onPressed: _confirmClose,
                child: const Text('关闭窗口'),
              ),
              NdButton(
                variant: NdButtonVariant.accent,
                onPressed: _reconnect,
                child: const Text('重新连接'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
