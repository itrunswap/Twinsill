import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';

import '../connection/video_quality.dart';
import '../devices/device_history.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/remote_surface.dart';
import '../lan/session_window.dart';
import '../preview/native_preview.dart';
import '../settings/workspace_preferences.dart';
import '../session/session_clipboard.dart';
import '../session/session_controller.dart';
import '../session/session_display_controller.dart';
import '../session/session_display_modes.dart';
import '../session/virtual_display.dart';

enum WallPresentation { hidden, synchronized, thumbnail, full }

final class WallSession extends ChangeNotifier
    implements SessionDisplayController {
  WallSession(this.native, this.launch)
    : preferredQuality =
          launch.preset.quality ?? launch.preferences.videoQuality(),
      scale =
          SurfaceScale.values[launch.preset.scale?.clamp(
                0,
                SurfaceScale.values.length - 1,
              ) ??
              (launch.preferences.enabled('actual_pixels') ? 1 : 0)],
      zoomPercent = launch.preset.zoomPercent,
      liftShadows = launch.preset.liftShadows ?? false,
      controlPaused = launch.controlPaused,
      fullscreen =
          launch.preset.fullscreen ?? launch.preferences.enabled('fullscreen');

  static const _thumbnail = VideoQuality(
    profile: VideoProfile.smooth,
    fps: 10,
    resolution: StreamResolution.hd,
    maxMbps: 3,
  );

  final NativeDesktop native;
  @override
  final SessionWindowLaunch launch;
  @override
  int get viewer => launch.viewer;
  String get label => launch.label;
  SessionTarget get target =>
      sessionTarget(launch.origin, launch.address, launch.port);
  @override
  WorkspacePreferences get preferences =>
      _updatedPreferences ?? launch.preferences;
  WorkspacePreferences? _updatedPreferences;
  @override
  late RemoteImeMode? imeModeOverride = launch.imeModeOverride;
  @override
  late final clipboard = SessionClipboard(launch.syncClipboard);

  void applyImeSettings(WorkspacePreferences value) {
    final merged = preferences.withImeSettings(value);
    if (preferences.sameKeyboardSettings(merged)) return;
    _updatedPreferences = merged;
    notifyListeners();
  }

  @override
  NativeCollaboration? get collaboration => native.collaboration;

  @override
  PreviewState get frames => _session.frames;
  set frames(PreviewState value) => _session.frames = value;
  @override
  DesktopInfo get info => _session.info;
  set info(DesktopInfo value) => _session.info = value;
  late final _session = SessionController(native, byId: launch.origin != null)
    ..attach(
      viewer,
      connectedAt: launch.connectedAt,
      virtualStartup: launch.virtualStartup,
      connectionAttempt: launch.connectionAttempt,
    );
  @override
  VideoQuality preferredQuality;
  @override
  VideoQuality? appliedQuality;
  @override
  SurfaceScale scale;
  @override
  final measurements = SurfaceMeasurements();
  bool _initializedSharpness = false;
  @override
  bool setSharpness(int percent) =>
      !_disposed && !inDeck && native.preview.setSharpness(viewer, percent);
  @override
  int? zoomPercent;
  @override
  bool liftShadows;
  bool controlPaused, fullscreen;
  int? texture;
  int? get grant => _session.toolbar.grant;
  set grant(int? value) => _session.toolbar = (grant: value, volume: volume);
  @override
  int get volume => inDeck ? 0 : _session.toolbar.volume;
  @override
  int get lastAudibleVolume => _session.lastAudibleVolume;
  int _lastVolume = 100;
  bool _volumeInitialized = false;
  bool _disposed = false;
  bool _changingTexture = false;
  bool inDeck = false;
  late int? tabEpoch = launch.tabEpoch;
  bool inWall = true;
  bool externalWall = false;
  bool get localTile => inWall && !externalWall;

  void setDeck(bool active, {int? tabEpoch, SessionTabReturn? returned}) {
    if (_disposed || inDeck == active) return;
    if (active && localTile) {
      release();
      clipboard.cancelManual();
    }
    if (!active && localTile && returned != null) {
      // Keep input gated until the tile has sampled the current connection.
      // A missing snapshot (e.g. an engine exit) requires an explicit resume.
      poll(inspectHidden: true);
      final current =
          ready &&
          returned.viewer == viewer &&
          (returned.tabEpoch ?? 0) > 0 &&
          returned.tabEpoch == this.tabEpoch &&
          (returned.connectionAttempt ?? 0) > 0 &&
          returned.connectionAttempt == info.connectionAttempt;
      controlPaused =
          !current ||
          returned.controlPaused ||
          !info.canInput ||
          info.mediaInterrupted;
      if (returned.preferredQuality case final quality? when current) {
        preferredQuality = quality;
      }
    }
    this.tabEpoch = active ? tabEpoch : null;
    inDeck = active;
    _session.quality.changeOwner();
    _sentQuality = null;
    appliedQuality = null;
    if (!active && localTile) {
      if (returned == null) poll(inspectHidden: true);
      _syncQuality();
    }
    notifyListeners();
  }

  String? textureIssue;
  WallPresentation _presentation = WallPresentation.hidden;
  bool _visible = true;
  bool _qualitySyncPending = false;
  int _manualQualityRequests = 0;
  @override
  bool get changingQuality => _manualQualityRequests != 0;
  bool get canHandOff =>
      ready &&
      !switchingDisplay &&
      _session.virtualStartup != VirtualStartup.creating;

  // A reconnect can reuse both the viewer and the source generation.
  // Read the shared native viewer even when the other window owns polling.
  DesktopInfo? get liveWallInfo {
    if (!externalWall || native.preview.inspect(viewer).status != 2) {
      return null;
    }
    return native.inspect(viewer);
  }

  bool matchesSnapshot(SessionWindowLaunch snapshot) {
    if (viewer != snapshot.viewer ||
        target !=
            sessionTarget(snapshot.origin, snapshot.address, snapshot.port) ||
        snapshot.connectedAt == null ||
        snapshot.virtualStartup == null ||
        snapshot.virtualStartup == VirtualStartup.creating) {
      return false;
    }
    final current = liveWallInfo;
    return current != null &&
        (current.connectionAttempt ?? 0) > 0 &&
        current.connectionAttempt == snapshot.connectionAttempt &&
        current.generation == snapshot.sourceGeneration;
  }

  bool get deferPhysicalPreset => _session.deferPhysicalPreset;
  SessionDisplayModes? _displayModes;
  SessionDisplayModes get displayModes =>
      _displayModes ??= SessionDisplayModes(this);
  VideoQuality? _sentQuality;
  Future<void> _presetTail = Future.value();

  @override
  bool get ready => _session.ready;
  bool get reconnecting => _session.frames.status == 11;
  @override
  DateTime? get connectedAt => _session.connectedAt;
  @override
  bool quickDisplays = false;
  @override
  void setQuickDisplays(bool value) {
    quickDisplays = value;
    notifyListeners();
  }

  @override
  bool get scaleCursor => _scaleCursor;
  late bool _scaleCursor = preferences.scaleCursor;

  @override
  bool setScaleCursor(bool value) {
    if (_disposed) return false;
    if (_scaleCursor != value) {
      _scaleCursor = value;
      notifyListeners();
    }
    return true;
  }

  @override
  bool? get lockOnDisconnect => _session.lockOnDisconnect;
  @override
  bool get settingLockOnDisconnect => _session.settingLockOnDisconnect;
  @override
  Future<void> setLockOnDisconnect(bool enabled) =>
      _session.setLockOnDisconnect(enabled, () {
        if (!_disposed) notifyListeners();
      });

  @override
  bool get displayAvailable =>
      launch.videoEnabled && !_disposed && ready && !inDeck;

  @override
  void setLiftShadows(bool value) {
    if (!displayAvailable) return;
    liftShadows = value;
    remember();
    notifyListeners();
  }

  @override
  bool get switchingDisplay => _session.switchingDisplay;
  @override
  bool get canControl =>
      localTile &&
      !inDeck &&
      controlAvailable &&
      info.canInput &&
      !controlPaused;
  bool get acceptsWallInput =>
      canControl && _presentation != WallPresentation.hidden;
  @override
  bool allows(CollaborationCapability capability) =>
      !inDeck && ready && (grant ?? 0) & capability.bit != 0;
  String get routeLabel => switch (info.route) {
    'relay' => '中继',
    'direct' => '直连',
    _ when launch.origin == null && ready => '直连',
    _ => '—',
  };
  String get fpsLabel => ready && info.decodeFps != null
      ? '${info.decodeFps!.round()} fps'
      : '— fps';
  String get rttLabel =>
      ready && info.rttMs != null ? '${info.rttMs!.round()} ms' : '— ms';
  String? get issue => _session.issue;

  void poll({bool inspectHidden = false}) {
    if (!localTile || _disposed) return;
    final visible = _presentation != WallPresentation.hidden;
    final update = _session.refresh(
      details: visible || inspectHidden,
      autoVirtualDisplay:
          !inDeck &&
          !controlPaused &&
          launch.videoEnabled &&
          preferences.autoVirtualDisplay,
      enableDefaultLock:
          !inDeck && launch.videoEnabled && preferences.lockRemoteOnDisconnect,
    );
    if (update.reconnecting) _displayModes?.newConnection();
    if (update.lostReady) {
      _sentQuality = null;
      appliedQuality = null;
    }
    if (update.releaseInput) release();
    if (!visible) {
      if (update.changed) notifyListeners();
      return;
    }
    if (!inDeck && ready && grant != null) {
      final sourceChanged =
          _presentation == WallPresentation.full &&
          update.sourceChanged &&
          // Legacy hosts only re-evaluate the ceiling on an explicit request.
          info.displayRate == null &&
          (preferredQuality.fps == 0 || preferredQuality.fps > 60);
      if (update.gainedGrant || sourceChanged) {
        _session.quality.invalidate();
        _sentQuality = null;
        _syncQuality();
      }
      if (!_volumeInitialized && allows(CollaborationCapability.audio)) {
        _volumeInitialized = true;
        final initial =
            launch.preset.volume ??
            (preferences.enabled('play_sound', defaultValue: true)
                ? volume
                : 0);
        if (initial != volume) {
          unawaited(
            setVolume(
              initial,
              remember: false,
            ).onError<CollaborationIssue>((_, _) {}),
          );
        }
      }
    }
    if (update.changed) notifyListeners();
  }

  void present(WallPresentation mode) {
    if (_disposed || !localTile) return;
    if (_presentation == mode &&
        _visible == (mode != WallPresentation.hidden)) {
      return;
    }
    final wasFull = _presentation == WallPresentation.full;
    _session.quality.resetRetry();
    if (wasFull != (mode == WallPresentation.full)) {
      _session.quality.invalidate();
      _sentQuality = null;
      appliedQuality = null;
    }
    if (mode != WallPresentation.full) clipboard.cancelManual();
    _presentation = mode;
    if (wasFull && mode != WallPresentation.full) release();
    _setVisible(mode != WallPresentation.hidden);
    unawaited(_syncTexture());
    if (mode != WallPresentation.hidden) {
      poll();
      _syncQuality();
    }
  }

  void _setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    native.preview.setVideoVisible(viewer, visible);
  }

  // Keep the subscription while hidden so a false vote is not lost on detach.
  bool get _wantsTexture =>
      !_disposed &&
      localTile &&
      textureIssue == null &&
      (texture != null ||
          _presentation == WallPresentation.thumbnail ||
          _presentation == WallPresentation.full);

  Future<void> _syncTexture() async {
    if (_changingTexture) return;
    _changingTexture = true;
    try {
      while (_wantsTexture != (texture != null)) {
        if (_wantsTexture) {
          try {
            if (!_initializedSharpness) {
              final initial = preferences.get<int>('sharpness') ?? 100;
              if (initial != 100) setSharpness(initial);
              _initializedSharpness = true;
            }
            texture = await native.preview.attachTexture(
              viewer,
              accelerated: preferences.enabled(
                'accelerated_rendering',
                defaultValue: true,
              ),
              onFallback: (replacement) {
                if (!_disposed && _wantsTexture && texture != null) {
                  texture = replacement;
                  notifyListeners();
                }
              },
            );
          } on PlatformException {
            textureIssue = '无法创建远控视频纹理。';
          } on MissingPluginException {
            textureIssue = '当前桌面构建缺少视频纹理。';
          }
          if (texture == null) textureIssue ??= '无法创建远控视频纹理。';
        } else {
          texture = null;
          await native.preview.detachTexture(viewer);
        }
      }
    } finally {
      _changingTexture = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  Future<bool> setRenderingAcceleration(bool enabled) async {
    if (_disposed || !_wantsTexture || texture == null || _changingTexture) {
      return false;
    }
    _changingTexture = true;
    try {
      final replacement = await native.preview.setRenderingAcceleration(
        viewer,
        enabled,
      );
      if (_disposed || replacement == null) return false;
      texture = replacement;
      return true;
    } finally {
      _changingTexture = false;
      if (!_disposed) {
        notifyListeners();
        unawaited(_syncTexture());
      }
    }
  }

  void retryTexture() {
    textureIssue = null;
    unawaited(_syncTexture());
  }

  void _syncQuality() {
    if (_disposed ||
        _qualitySyncPending ||
        _session.quality.waiting ||
        grant == null ||
        !ready ||
        _presentation == WallPresentation.hidden ||
        inDeck) {
      return;
    }
    _qualitySyncPending = true;
    unawaited(
      _session.quality.run(() async {
        _qualitySyncPending = false;
        if (_disposed ||
            inDeck ||
            !ready ||
            _presentation == WallPresentation.hidden) {
          return;
        }
        final thumbnail = _presentation != WallPresentation.full;
        final requested = thumbnail ? _thumbnail : preferredQuality;
        if (_sentQuality?.matches(requested) == true) return;
        final revision = _session.quality.revision;
        try {
          final applied = await _requestQuality(requested);
          if (_disposed || revision != _session.quality.revision) return;
          _sentQuality = requested;
          _session.quality.resetRetry();
          if (!thumbnail) appliedQuality = applied;
        } on CollaborationIssue catch (error) {
          if (_disposed || revision != _session.quality.revision) return;
          _sentQuality = null;
          if (!inDeck &&
              _presentation != WallPresentation.hidden &&
              error.transient) {
            _session.quality.retry(_syncQuality);
          }
        }
        if (!_disposed) notifyListeners();
      }),
    );
  }

  Future<VideoQuality> _requestQuality(VideoQuality requested) async {
    final backend = collaboration;
    if (backend == null) throw const CollaborationIssue('unavailable');
    return backend.setQuality(viewer, requested);
  }

  @override
  Future<VideoQuality> changeQuality(VideoQuality requested) {
    if (!displayAvailable) {
      return Future.error(const CollaborationIssue('disconnected'));
    }
    final owner = _session.quality.owner;
    ++_manualQualityRequests;
    notifyListeners();
    return _session.quality
        .run(() async {
          if (!displayAvailable || !_session.ownsQuality(owner)) {
            throw const CollaborationIssue('disconnected');
          }
          final revision = _session.quality.revision;
          final applied = await _requestQuality(requested);
          if (!displayAvailable || !_session.ownsQuality(owner)) {
            throw const CollaborationIssue('disconnected');
          }
          _session.quality.resetRetry();
          preferredQuality = requested;
          if (revision == _session.quality.revision &&
              _presentation == WallPresentation.full) {
            _sentQuality = requested;
            appliedQuality = applied;
          } else {
            _sentQuality = null;
            _syncQuality();
          }
          remember();
          notifyListeners();
          return applied;
        })
        .whenComplete(() {
          --_manualQualityRequests;
          if (!_disposed) notifyListeners();
        });
  }

  @override
  Future<void> setVolume(int level, {bool remember = true}) async {
    final backend = collaboration;
    if (inDeck ||
        _disposed ||
        backend == null ||
        !allows(CollaborationCapability.audio)) {
      return;
    }
    if (volume > 0) _lastVolume = volume;
    await backend.request(viewer, {'operation': 'volume', 'level': level});
    if (_disposed || inDeck) return;
    updateVolume(level, remember: remember);
  }

  void updateVolume(int level, {bool remember = true}) {
    if (level > 0) _lastVolume = level;
    _session.setVolume(level);
    if (remember) this.remember();
    notifyListeners();
  }

  Future<void> toggleMute() => setVolume(volume == 0 ? _lastVolume : 0);

  @override
  void release() {
    if (launch.videoEnabled && localTile && !inDeck) _session.release();
  }

  @override
  void selectDisplay(String id) {
    if (_disposed || inDeck) return;
    _session.selectDisplay(id, notifyListeners);
  }

  void toggleControl() => setControlPaused(!controlPaused);

  void setControlPaused(bool paused) {
    if (controlPaused == paused || _disposed || inDeck) return;
    if (!paused) {
      poll(inspectHidden: true);
      if (!controlAvailable || !info.canInput) return;
    }
    release();
    controlPaused = paused;
    notifyListeners();
  }

  @override
  void setScale(SurfaceScale value, {int? percent}) {
    if (_disposed || inDeck) return;
    release();
    scale = value;
    zoomPercent = percent;
    remember();
    notifyListeners();
  }

  SavedSessionPreset get _preset => SavedSessionPreset(
    fullscreen: fullscreen,
    scale: scale.index,
    zoomPercent: zoomPercent,
    liftShadows: liftShadows,
    quality: preferredQuality,
    volume: _volumeInitialized && !inDeck ? volume : launch.preset.volume,
  );

  void remember() {
    final identity = launch.identity ?? info.identity;
    if (!preferences.rememberPresets || identity == null) return;
    final preset = _preset;
    _presetTail = _presetTail
        .then((_) => preset.save(native, launch.origin, identity))
        .onError<StateError>((_, _) {});
  }

  SessionWindowLaunch windowLaunch({
    bool? paused,
    ThemeMode? theme,
    WorkspacePreferences? workspace,
  }) {
    var windowPreferences = preferences.withValue(
      WorkspacePreferences.scaleCursorKey,
      scaleCursor,
    );
    if (workspace case final current?) {
      windowPreferences = windowPreferences
          .withValue(
            WorkspacePreferences.multiTabWindowKey,
            current.multiTabWindow,
          )
          .withValue(
            WorkspacePreferences.tabShowDeviceCodeKey,
            current.tabShowDeviceCode,
          )
          .withImeSettings(current)
          .withValue('save_passwords', current.savePasswords);
    }
    if (theme != null) {
      windowPreferences = windowPreferences.withThemeMode(theme);
    }
    return SessionWindowLaunch(
      viewer: viewer,
      address: launch.address,
      port: launch.port,
      origin: launch.origin,
      settings: launch.settings,
      preferences: windowPreferences,
      permissions: launch.permissions,
      saved: launch.saved,
      identity: launch.identity ?? info.identity,
      displayName: label,
      preset: _preset,
      fromWall: inWall,
      controlPaused: paused ?? controlPaused,
      syncClipboard: clipboard.enabled,
      imeModeOverride: imeModeOverride,
      connectedAt: connectedAt,
      virtualStartup: _session.virtualStartup,
      sourceGeneration: info.generation,
      connectionAttempt: info.connectionAttempt,
    );
  }

  void removeTile() {
    if (!localTile) return;
    release();
    inWall = false;
    _presentation = WallPresentation.hidden;
    _visible = true;
    textureIssue = null;
    texture = null;
    native.preview.release(viewer);
    _stopping = native.preview.detachTexture(viewer);
  }

  Future<void>? _stopping;
  Future<void> get stopped => _stopping ?? Future<void>.value();

  @override
  void dispose() {
    clipboard.dispose();
    _disposed = true;
    _displayModes?.dispose();
    removeTile();
    _session.clear();
    super.dispose();
  }
}
