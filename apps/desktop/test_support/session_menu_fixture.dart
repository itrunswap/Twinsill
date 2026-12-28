import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/connection/video_quality.dart';
import 'package:twinsill_desktop/lan/native_collaboration.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/lan/physical_display_mode.dart';
import 'package:twinsill_desktop/preview/native_preview.dart';

// An unmocked platform call can outlive a fake-async widget test. Deliver
// the same missing-plugin reply as a runner without a standalone wall.
void useEmbeddedWall() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('dev.nexdesk/wall_window'),
        (_) async => throw MissingPluginException(),
      );
}

const slowMode = PhysicalDisplayMode(1920, 1080, 24000);
const fastMode = PhysicalDisplayMode(1920, 1080, 144000);
final modePreviewReply = <String, Object?>{
  'ok': {'token': 17, 'mode': fastMode.toJson(), 'expires_ms': 15000},
};

const menuLocalSystem = {
  'cpu': 'Apple M2',
  'gpu': 'Apple M2',
  'memory_bytes': 8589934592,
  'os': 'macOS',
  'version': '0.1.15',
};
const menuRemoteSystem = {
  'cpu': 'Intel Core i7-12700',
  'gpu': 'NVIDIA GeForce RTX 3060',
  'memory_bytes': 17072495002,
  'os': 'Windows',
  'version': '0.1.14',
};

class MenuDesktopFixture extends Fake implements NativeDesktop {
  @override
  int? infoRevision(int viewer) => null;

  @override
  bool get viewerPoolFull => false;

  MenuDesktopFixture({
    bool control = false,
    bool sessionSecuritySupported = false,
    bool powerActionsSupported = false,
    MenuPreviewFixture? preview,
    MenuCollaborationFixture? collaboration,
  }) : preview = preview ?? MenuPreviewFixture(),
       collaboration = collaboration ?? MenuCollaborationFixture(),
       info = DesktopInfo(
         canInput: control,
         sessionSecuritySupported: sessionSecuritySupported,
         powerActionsSupported: powerActionsSupported,
         selected: 'first',
         generation: 1,
         connectionAttempt: 1,
         sourceWidth: 1920,
         sourceHeight: 1080,
         displays: const [
           DisplayChoice('first', '显示器 1'),
           DisplayChoice('second', '显示器 2'),
         ],
       );
  final localCalls = <Map<String, Object?>>[];
  @override
  Future<Object?> local(Map<String, Object?> request) async {
    localCalls.add(request);
    return {};
  }

  @override
  Stream<int> cursorChanges(int viewer) => const Stream.empty();

  @override
  Stream<String> downloadRootChanges() => const Stream.empty();

  @override
  Stream<int> transferHistoryChanges() => const Stream.empty();

  DesktopInfo info;
  @override
  final MenuPreviewFixture preview;
  @override
  final MenuCollaborationFixture collaboration;
  final actions =
      <
        ({
          int viewer,
          DesktopAction action,
          int generation,
          int code,
          String display,
          bool down,
        })
      >[];
  @override
  DesktopInfo inspect(int viewer) => info;
  @override
  bool send(
    int viewer,
    DesktopAction action, {
    int generation = 0,
    int x = 0,
    int y = 0,
    int code = 0,
    bool down = false,
    String display = '',
  }) {
    actions.add((
      viewer: viewer,
      action: action,
      generation: generation,
      code: code,
      display: display,
      down: down,
    ));
    return true;
  }
}

class MenuPreviewFixture extends Fake implements NativePreview {
  final sharpened = <int>[];
  final acceleration = <bool>[];
  final attached = <int>[];
  final detached = <int>[];
  final stopped = <int>[];
  final retained = <int>[], released = <int>[], forced = <int>[];
  final refs = <int, int>{};

  @override
  bool retain(int viewer) {
    retained.add(viewer);
    refs[viewer] = (refs[viewer] ?? 1) + 1;
    return true;
  }

  @override
  bool release(int viewer) {
    released.add(viewer);
    final count = refs[viewer] ?? 1;
    if (count == 0) return false;
    refs[viewer] = count - 1;
    if (count == 1) stopped.add(viewer);
    return count == 1;
  }

  @override
  void forceDisconnect(int viewer) {
    if (refs[viewer] == 0) return;
    forced.add(viewer);
    refs[viewer] = 0;
    stopped.add(viewer);
  }

  void Function(int)? textureFallback;
  @override
  bool setSharpness(int viewer, int percent) {
    sharpened.add(percent);
    return true;
  }

  final fullscreen = <bool>[];
  PreviewState state = const PreviewState(status: 2, width: 1920, height: 1080);
  @override
  PreviewState inspect(int viewer) => state;
  @override
  Future<int?> attachTexture(
    int viewer, {
    bool accelerated = true,
    void Function(int)? onFallback,
  }) async {
    attached.add(viewer);
    textureFallback = onFallback;
    return viewer;
  }

  @override
  Future<int?> setRenderingAcceleration(int viewer, bool enabled) async {
    acceleration.add(enabled);
    return viewer + 1;
  }

  @override
  Future<void> detachTexture(int viewer) async => detached.add(viewer);
  @override
  Future<void> stop(int viewer) async => stopped.add(viewer);
  @override
  void setVideoVisible(int viewer, bool visible) {}
  @override
  Future<void> setFullscreen(bool enabled) async => fullscreen.add(enabled);
}

class MenuCollaborationFixture extends Fake implements NativeCollaboration {
  MenuCollaborationFixture({bool systemDetails = false}) {
    if (!systemDetails) return;
    mediaSample = const {
      'system': menuLocalSystem,
      'session': {
        'media': {
          'codec_implementation': 'VideoToolbox',
          'color_conversion': 'NV12 · BT.709 Full (0–255)',
        },
      },
    };
    diagnosticMedia = {
      ...diagnosticMedia,
      'video_codec': 'video/H264',
      'codec_implementation': 'Media Foundation H.264 High',
      'capture_backend': 'DXGI Desktop Duplication',
      'hdr': false,
      'display_scale_percent': 125,
      'system': menuRemoteSystem,
    };
  }

  Map<String, Object?> mediaSample = const {};
  Map<String, Object?> diagnosticMedia = const {
    'source_size': {'width': 1920, 'height': 1080},
    'frame_size': {'width': 1920, 'height': 1080},
    'bitrate_ceiling_bps': 16000000,
  };
  @override
  Map<String, Object?> inspect(int viewer) => mediaSample;
  final calls = <String>[];
  final lockRequests = <(int, bool, bool)>[];
  final virtualRequests = <(String, Map<String, Object?>)>[];
  final privacyRequests = <(int, String, bool)>[];
  final powerRequests = <(int, String)>[];
  final textRequests = <(int, int, String)>[];
  final lockOnDisconnect = <int, bool>{};
  int deviceProbes = 0;
  Map<String, String> devices = const {
    'speaker': 'Fixture Speakers',
    'camera': 'Fixture Camera',
  };
  Completer<void>? pendingLock;
  final rolledBack = <int>[];
  final qualityErrors = <String>[];
  int qualityCalls = 0;
  final qualities = <VideoQuality>[];
  final requests = <Map<String, Object?>>[];
  int grant = CollaborationCapability.display.bit;
  int volume = 0;
  @override
  Future<Map<String, Object?>> request(
    int viewer,
    Map<String, Object?> request,
  ) async {
    requests.add(request);
    if (request case {'operation': 'volume', 'level': final int level}) {
      volume = level;
    }
    return const {};
  }

  Completer<Map<String, Object?>>? pendingApply,
      pendingConfirm,
      pendingRollback;
  Completer<VideoQuality>? pendingQuality;
  bool remembered = false;
  bool failVirtual = false;
  int busyModes = 0;
  PhysicalDisplayMode? savedMode;
  @override
  ToolbarState toolbarState(int viewer) => (grant: grant, volume: volume);
  @override
  Future<VideoQuality> setQuality(int viewer, VideoQuality settings) async {
    qualityCalls++;
    qualities.add(settings);
    final pending = pendingQuality;
    pendingQuality = null;
    if (pending != null) return pending.future;
    if (qualityErrors.isNotEmpty) {
      throw CollaborationIssue(qualityErrors.removeAt(0));
    }
    return settings;
  }

  @override
  Future<Map<String, Object?>> remote(
    int viewer,
    String kind, {
    Map<String, Object?> fields = const {},
    bool remember = false,
  }) async {
    calls.add(kind);
    switch (kind) {
      case 'text':
        textRequests.add((
          viewer,
          fields['generation'] as int,
          fields['text'] as String,
        ));
        return const {
          'ok': {'kind': 'ok'},
        };
      case 'power_action':
        powerRequests.add((viewer, fields['action'] as String));
        return const {
          'ok': {'kind': 'ok'},
        };
      case 'diagnostics':
        final includeDevices = fields['include_devices'] == true;
        if (includeDevices) deviceProbes++;
        return {
          'ok': {
            'media': {
              ...diagnosticMedia,
              if (includeDevices) 'devices': devices,
            },
          },
        };
      case 'create_virtual_display':
      case 'remove_virtual_display':
        virtualRequests.add((kind, fields));
        if (failVirtual) throw const CollaborationIssue('busy');
        return const {
          'ok': {'kind': 'ok'},
        };
      case 'set_privacy_control':
        final feature = fields['feature'] as String;
        final enabled = fields['enabled'] as bool;
        privacyRequests.add((viewer, feature, enabled));
        final bit = PrivacyFeature.values
            .singleWhere((f) => f.key == feature)
            .bit;
        return {
          'ok': {'kind': 'privacy_control', 'active': enabled ? bit : 0},
        };
      case 'set_lock_on_disconnect':
        final enabled = fields['enabled'] as bool;
        final onlyIfUnset = fields['only_if_unset'] == true;
        lockRequests.add((viewer, enabled, onlyIfUnset));
        final pending = pendingLock;
        if (pending != null) await pending.future;
        if (!onlyIfUnset || !lockOnDisconnect.containsKey(viewer)) {
          lockOnDisconnect[viewer] = enabled;
        }
        return {
          'ok': {
            'kind': 'lock_on_disconnect',
            'enabled': lockOnDisconnect[viewer],
          },
        };
      case 'modes':
        if (busyModes > 0) {
          busyModes--;
          throw const CollaborationIssue('busy');
        }
        return {
          'remembered': ?savedMode?.toJson(),
          'ok': {
            'current': slowMode.toJson(),
            'choices': [
              slowMode.toJson(),
              const PhysicalDisplayMode(1920, 1080, 60000).toJson(),
              fastMode.toJson(),
              const PhysicalDisplayMode(1280, 720, 60000).toJson(),
            ],
          },
        };
      case 'apply':
        return pendingApply == null
            ? modePreviewReply
            : await pendingApply!.future;
      case 'confirm':
        remembered = remember;
        return pendingConfirm == null
            ? const {'ok': {}}
            : await pendingConfirm!.future;
      case 'rollback':
        rolledBack.add(fields['token'] as int);
        return pendingRollback == null
            ? const {'ok': {}}
            : await pendingRollback!.future;
      default:
        throw StateError('Unexpected display operation $kind');
    }
  }
}
