import '../connection/video_quality.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/remote_surface.dart';
import '../lan/session_window.dart';
import '../preview/native_preview.dart';
import '../settings/workspace_preferences.dart';
import 'session_clipboard.dart';

/// State and operations owned by the active viewer, in either Flutter engine.
abstract interface class SessionDisplayController {
  SessionWindowLaunch get launch;
  int get viewer;
  DesktopInfo get info;
  PreviewState get frames;
  WorkspacePreferences get preferences;
  RemoteImeMode? get imeModeOverride;
  NativeCollaboration? get collaboration;
  SessionClipboard get clipboard;
  bool get ready;
  DateTime? get connectedAt;
  bool get displayAvailable;
  bool get switchingDisplay;
  bool get canControl;
  bool? get lockOnDisconnect;
  bool get settingLockOnDisconnect;
  Future<void> setLockOnDisconnect(bool enabled);
  int get volume;
  int get lastAudibleVolume;
  Future<void> setVolume(int level, {bool remember = true});
  bool allows(CollaborationCapability capability);
  bool get changingQuality;
  VideoQuality get preferredQuality;
  VideoQuality? get appliedQuality;
  SurfaceScale get scale;
  int? get zoomPercent;
  SurfaceMeasurements get measurements;
  bool setSharpness(int percent);
  Future<bool> setRenderingAcceleration(bool enabled);
  bool get liftShadows;
  bool get quickDisplays;
  void setQuickDisplays(bool value);
  bool get scaleCursor;
  bool setScaleCursor(bool value);
  void setScale(SurfaceScale scale, {int? percent});
  void setLiftShadows(bool value);
  void selectDisplay(String id);
  void release();
  Future<VideoQuality> changeQuality(VideoQuality value);
}

extension SessionFileAccess on SessionDisplayController {
  /// Opening the manager can ask the host for access. This is not a grant
  /// for clipboard, drag-and-drop, or any file operation on the desktop.
  bool get canOpenFileManager =>
      launch.videoEnabled &&
      displayAvailable &&
      collaboration != null &&
      (canControl || hasFileGrant);

  bool get canSendQuickFiles =>
      info.quickFiles & 1 != 0 && canControl && canOpenFileManager;
  bool get canReceiveCopiedFiles =>
      canSendQuickFiles &&
      info.quickFiles == 3 &&
      info.clipboardMediaSupported &&
      allows(CollaborationCapability.clipboard);

  bool get hasFileGrant =>
      allows(CollaborationCapability.fileRead) ||
      allows(CollaborationCapability.fileWrite);
}

extension SessionInputMode on SessionDisplayController {
  bool get canLocalIme =>
      canControl &&
      collaboration != null &&
      allows(CollaborationCapability.text) &&
      preferences.unicodeInput;

  RemoteImeMode get effectiveImeMode {
    final desired = imeModeOverride ?? preferences.remoteImeMode;
    return desired == RemoteImeMode.local && canLocalIme
        ? RemoteImeMode.local
        : RemoteImeMode.remote;
  }
}

enum SessionControlAction {
  pause('暂停操作', '可控制'),
  resume('恢复操作', '操作已暂停'),
  request('申请控制', '仅观看'),
  view('仅观看', '仅观看');

  const SessionControlAction(this.label, this.status);
  final String label, status;
}

extension SessionControlState on SessionDisplayController {
  SessionControlAction controlAction(bool paused) {
    if (info.canInput) {
      return paused ? SessionControlAction.resume : SessionControlAction.pause;
    }
    if (info.inputRestriction != null ||
        collaboration == null ||
        !launch.videoEnabled) {
      return SessionControlAction.view;
    }
    return SessionControlAction.request;
  }

  bool get controlAvailable =>
      displayAvailable && !switchingDisplay && !info.mediaInterrupted;

  bool get canRequestControl =>
      controlAvailable && controlAction(false) == SessionControlAction.request;
}

extension SessionDisplayMetrics on SessionDisplayController {
  // The host can adjust the cap without a new quality RPC. Only use the
  // rate for the active request, never for editing or saving a preference.
  VideoQuality? get effectiveQuality {
    final applied = appliedQuality;
    final rate = info.displayRate;
    if (applied == null ||
        rate == null ||
        rate.requested != preferredQuality.fps ||
        rate.effective == applied.fps) {
      return applied;
    }
    return applied.withCaps(fps: rate.effective);
  }

  String get engineLabel => switch (info.transportEngine) {
    'native-udp-v1' => 'Native UDP',
    'webrtc' => 'WebRTC',
    _ => '—',
  };

  String? get codecLabel => switch (info.videoCodec?.toLowerCase()) {
    'video/h264' => 'H.264',
    'video/h265' => info.chroma444 ? 'HEVC 4:4:4' : 'HEVC',
    'video/vp8' => 'VP8',
    'video/vp9' => 'VP9',
    'video/av1' => 'AV1',
    _ => null,
  };

  String get frameRateLabel =>
      '${(ready ? info.decodeFps?.round() : null) ?? '—'} fps';
  String get latencyLabel =>
      '${(ready ? info.rttMs?.round() : null) ?? '—'} ms';
  String get timing => '$frameRateLabel · $latencyLabel';

  String get receivedSummary {
    final size = ready && frames.width > 0 && frames.height > 0
        ? '${frames.width}×${frames.height}'
        : '—';
    final route = switch (info.route) {
      'relay' => '中继',
      'direct' => '直连',
      _ when ready && launch.origin == null => '直连',
      _ => '—',
    };
    return '实收 $size · $timing · $route';
  }
}

enum DisplayPreference {
  hardwareEncoder('hardware_encoder', '硬编优先', true),
  acceleratedRendering('accelerated_rendering', '渲染加速', true),
  sharpness('sharpness', '锐化调整', 100),
  scaleCursor(WorkspacePreferences.scaleCursorKey, '根据被控分辨率缩放鼠标大小', true);

  const DisplayPreference(this.key, this.label, this.fallback);
  final String key, label;
  final Object fallback;

  bool accepts(Object? value) => this == sharpness
      ? value is int && value >= 0 && value <= 300 && value % 10 == 0
      : value is bool;

  Object read(WorkspacePreferences prefs, bool softwareEncoding) =>
      this == hardwareEncoder
      ? !softwareEncoding
      : prefs.get<Object>(key) ?? fallback;
}
