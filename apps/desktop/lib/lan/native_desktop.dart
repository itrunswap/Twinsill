import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, listEquals, TargetPlatform;

import '../preview/native_preview.dart';
import 'connection_password.dart';
import '../connection/password_policy.dart';
import '../connection/transport_engine.dart';
import '../connection/video_quality.dart';
import 'local_requests.dart';
import 'native_collaboration.dart';
import 'native_json.dart';

typedef _CursorPort = bool Function(int, int, ffi.Pointer<NativePost>);
typedef _DownloadPort = bool Function(int, ffi.Pointer<NativePost>);

typedef _Connect = int Function(
  ffi.Pointer<ffi.Uint8>,
  int,
  int,
  ffi.Pointer<ffi.Uint8>,
  int,
  int,
);
typedef _Action = bool Function(
  int,
  int,
  int,
  int,
  int,
  int,
  bool,
  ffi.Pointer<ffi.Uint8>,
  int,
);
typedef _Read = int Function(int, ffi.Pointer<ffi.Uint8>, int);
typedef _DirectoryConnect = int Function(ffi.Pointer<ffi.Uint8>, int);
typedef _Local = int Function(
  ffi.Pointer<ffi.Uint8>,
  int,
  ffi.Pointer<ffi.Uint8>,
  int,
);

enum DesktopAction {
  move(1),
  button(2),
  wheel(3),
  key(4),
  release(5),
  select(6);

  const DesktopAction(this.code);
  final int code;
}

interface class NativeDesktop {
  static bool get supportsPreventSleep =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS;

  static const _autoConfirmIdentity = 16;
  static const _filesOnly = 512;
  static const _rendersSystemCursor = 64;
  static int _transportFlags(TransportEnginePreference? engine) =>
      switch (engine) {
        TransportEnginePreference.nativeUdp => 128,
        TransportEnginePreference.webRtc => 256,
        TransportEnginePreference.automatic || null => 0,
      };

  NativeDesktop._(this.preview, ffi.DynamicLibrary library)
    : _cursorPort = _loadCursorPort(library),
      _downloadDirectoryPort = _loadDownloadPort(
        library,
        'nexdesk_m3_download_directory_port',
      ),
      _downloadRootPort = _loadDownloadPort(
        library,
        'nexdesk_m3_download_root_port',
      ),
      _transferHistoryPort = _loadDownloadPort(
        library,
        'nexdesk_m3_transfer_history_port',
      ),
      _json = NativeJson.tryLoad(library),
      collaboration = NativeCollaboration.tryLoad(library),
      _directory = _loadDirectory(library),
      _connectFiles = _loadConnectFiles(library, 'nexdesk_m4_connect_files'),
      _requestFiles = _loadConnectFiles(library, 'nexdesk_m4_request_files'),
      _viewersFull = library.providesSymbol('nexdesk_m2_viewers_full')
          ? library.lookupFunction<ffi.Bool Function(), bool Function()>(
              'nexdesk_m2_viewers_full',
            )
          : null,
      _connect = library
          .lookupFunction<
            ffi.Uint64 Function(
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
              ffi.Uint16,
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
              ffi.Uint32,
            ),
            _Connect
          >('nexdesk_m2_connect'),
      _trust = library
          .lookupFunction<ffi.Bool Function(ffi.Uint64), bool Function(int)>(
            'nexdesk_m2_trust',
          ),
      _action = library
          .lookupFunction<
            ffi.Bool Function(
              ffi.Uint64,
              ffi.Int32,
              ffi.Uint64,
              ffi.Int32,
              ffi.Int32,
              ffi.Uint32,
              ffi.Bool,
              ffi.Pointer<ffi.Uint8>,
              ffi.Size,
            ),
            _Action
          >('nexdesk_m2_action'),
      _info = library
          .lookupFunction<
            ffi.Size Function(ffi.Uint64, ffi.Pointer<ffi.Uint8>, ffi.Size),
            _Read
          >('nexdesk_m2_info') {
    _snapshot = _json?.open('nexdesk_m2_info_snapshot');
    const symbol = 'nexdesk_m2_info_revision';
    _revision = library.providesSymbol(symbol)
        ? library.lookupFunction<
            ffi.Uint64 Function(ffi.Uint64),
            int Function(int)
          >(symbol)
        : null;
  }

  final NativePreview preview;
  final NativeCollaboration? collaboration;
  final _DirectoryConnect? _directory;
  final int Function(int)? _connectFiles;
  final int Function(int)? _requestFiles;
  final bool Function()? _viewersFull;
  bool get viewerPoolFull => _viewersFull?.call() ?? false;
  static const viewerLimitMessage = '远控和文件连接总数已达上限，请先断开一项。';
  final _CursorPort? _cursorPort;
  final _DownloadPort? _downloadDirectoryPort;
  final _DownloadPort? _downloadRootPort;
  final _DownloadPort? _transferHistoryPort;
  final _Connect _connect;

  static int Function(int)? _loadConnectFiles(
    ffi.DynamicLibrary library,
    String symbol,
  ) {
    try {
      return library
          .lookupFunction<ffi.Uint64 Function(ffi.Uint64), int Function(int)>(
            symbol,
          );
    } on ArgumentError {
      return null;
    }
  }

  int connectCompanionFiles(int viewer) => _connectFiles?.call(viewer) ?? 0;

  /// Explicit user action only. A missing symbol means an older local core.
  int? requestCompanionFiles(int viewer) => _requestFiles?.call(viewer);

  static _CursorPort? _loadCursorPort(ffi.DynamicLibrary library) {
    if (!library.providesSymbol('nexdesk_m2_cursor_port')) return null;
    return library.lookupFunction<
      ffi.Bool Function(ffi.Uint64, ffi.Int64, ffi.Pointer<NativePost>),
      _CursorPort
    >('nexdesk_m2_cursor_port');
  }

  static _DownloadPort? _loadDownloadPort(
    ffi.DynamicLibrary library,
    String symbol,
  ) {
    return library.providesSymbol(symbol)
        ? library.lookupFunction<
            ffi.Bool Function(ffi.Int64, ffi.Pointer<NativePost>),
            _DownloadPort
          >(symbol)
        : null;
  }

  Stream<String> completedDownloadDirectories() {
    final register = _downloadDirectoryPort;
    return register == null ? const Stream.empty() : _portEvents(register);
  }

  Stream<String> downloadRootChanges() {
    final register = _downloadRootPort;
    return register == null ? const Stream.empty() : _portEvents(register);
  }

  Stream<int> transferHistoryChanges() {
    final register = _transferHistoryPort;
    return register == null ? const Stream.empty() : _portEvents(register);
  }

  /// VM-owned native ports stay safe across widget disposal and isolate shutdown.
  Stream<int> cursorChanges(int viewer) {
    final register = _cursorPort;
    if (register == null) return const Stream.empty();
    return _portEvents((port, post) => register(viewer, port, post));
  }

  static Stream<T> _portEvents<T>(
    bool Function(int, ffi.Pointer<NativePost>) register,
  ) {
    late final ReceivePort port;
    late final StreamController<T> changes;
    late final int portId;
    changes = StreamController<T>(
      onListen: () {
        port = ReceivePort();
        portId = port.sendPort.nativePort;
        port.listen((value) {
          if (value is T) changes.add(value);
        });
        if (!register(portId, ffi.NativeApi.postCObject.cast())) {
          port.close();
          changes.close();
        }
      },
      onCancel: () {
        register(portId, ffi.nullptr);
        port.close();
      },
    );
    return changes.stream;
  }

  final bool Function(int) _trust;
  final _Action _action;
  final _Read _info;
  final NativeJson? _json;
  late final JsonOpen? _snapshot;
  late final int Function(int)? _revision;

  int? infoRevision(int viewer) => _revision?.call(viewer);

  bool get supportsDirectory => _directory != null;

  static _DirectoryConnect? _loadDirectory(ffi.DynamicLibrary library) {
    try {
      return library.lookupFunction<
        ffi.Uint64 Function(ffi.Pointer<ffi.Uint8>, ffi.Size),
        _DirectoryConnect
      >('nexdesk_m4_connect');
    } on ArgumentError {
      return null;
    }
  }

  static NativeDesktop? tryLoad(NativePreview? preview) {
    if (preview == null) return null;
    try {
      return NativeDesktop._(
        preview,
        ffi.DynamicLibrary.open(preview.libraryPath),
      );
    } on ArgumentError {
      return null;
    }
  }

  int connectTarget(
    String address,
    int port,
    String? origin,
    ConnectionPassword password, {
    bool forceRelay = false,
    TransportEnginePreference? transportEngine,
    bool videoEnabled = true,
    List<(String, int?)> delivery = const [],
  }) => origin == null && delivery.isEmpty
      ? connect(
          address,
          port,
          password.code,
          control: password.control,
          remember: password.remember,
          stored: password.stored,
          capabilities: password.capabilities,
          deviceAuthorization: password.deviceAuthorization,
          autoConfirmIdentity: true,
          transportEngine: transportEngine,
          videoEnabled: videoEnabled,
        )
      : connectDirectory(
          origin ?? '',
          address,
          password.code,
          lanPort: origin == null ? port : null,
          cloudTicket: password.cloudTicket,
          delivery: delivery,
          control: password.control,
          remember: password.remember,
          stored: password.stored,
          capabilities: password.capabilities,
          deviceAuthorization: password.deviceAuthorization,
          autoConfirmIdentity: true,
          forceRelay: origin != null && forceRelay,
          transportEngine: transportEngine,
          videoEnabled: videoEnabled,
        );

  int connectDirectory(
    String origin,
    String device,
    String code, {
    int? lanPort,
    int? cloudTicket,
    List<(String, int?)> delivery = const [],
    required bool control,
    required bool remember,
    required bool stored,
    required int capabilities,
    bool deviceAuthorization = false,
    bool autoConfirmIdentity = false,
    bool forceRelay = false,
    TransportEnginePreference? transportEngine,
    bool videoEnabled = true,
  }) {
    final connect = _directory;
    if (connect == null ||
        (cloudTicket == null && !stored && !isConnectionPassword(code))) {
      return 0;
    }
    final data = utf8.encode(
      jsonEncode({
        'origin': origin,
        'device': device,
        'lan_port': ?lanPort,
        'cloud_ticket': ?cloudTicket,
        if (delivery.isNotEmpty)
          'delivery': [
            for (final item in delivery) [item.$1, item.$2],
          ],
        'code': code,
        'flags':
            (control ? 1 : 0) |
            (remember ? 2 : 0) |
            (stored ? 4 : 0) |
            (deviceAuthorization ? 8 : 0) |
            (autoConfirmIdentity ? _autoConfirmIdentity : 0) |
            (_cursorPort == null ? 0 : _rendersSystemCursor) |
            (videoEnabled ? 0 : _filesOnly) |
            _transportFlags(transportEngine),
        'capabilities': capabilities,
        if (forceRelay) 'force_relay': true,
      }),
    );
    try {
      return using((arena) {
        final payload = _bytes(arena, data);
        try {
          return connect(payload, data.length);
        } finally {
          payload.asTypedList(data.length).fillRange(0, data.length, 0);
        }
      });
    } finally {
      data.fillRange(0, data.length, 0);
    }
  }

  int connect(
    String address,
    int port,
    String code, {
    required bool control,
    required bool remember,
    required bool stored,
    int? capabilities,
    bool deviceAuthorization = false,
    bool autoConfirmIdentity = false,
    TransportEnginePreference? transportEngine,
    bool videoEnabled = true,
  }) {
    final endpoint = utf8.encode(address);
    final secret = utf8.encode(code);
    try {
      if (endpoint.length > 128 ||
          port < 1 ||
          port > 65535 ||
          (!stored && !isConnectionPassword(code))) {
        return 0;
      }
      return using((arena) {
        final temporary = _bytes(arena, secret);
        try {
          final flags =
              (control ? 1 : 0) |
              (remember ? 2 : 0) |
              (stored ? 4 : 0) |
              (deviceAuthorization ? 8 : 0) |
              (autoConfirmIdentity ? _autoConfirmIdentity : 0) |
              (_cursorPort == null ? 0 : _rendersSystemCursor) |
              (videoEnabled ? 0 : _filesOnly) |
              _transportFlags(transportEngine);
          if (capabilities != null && collaboration != null) {
            return collaboration!.connect(
              _bytes(arena, endpoint),
              endpoint.length,
              port,
              temporary,
              secret.length,
              flags,
              capabilities,
            );
          }
          return _connect(
            _bytes(arena, endpoint),
            endpoint.length,
            port,
            temporary,
            secret.length,
            flags,
          );
        } finally {
          if (secret.isNotEmpty) {
            temporary.asTypedList(secret.length).fillRange(0, secret.length, 0);
          }
        }
      });
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  bool trust(int viewer) => _trust(viewer);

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
    if (display.isEmpty) {
      return _action(
        viewer,
        action.code,
        generation,
        x,
        y,
        code,
        down,
        ffi.nullptr,
        0,
      );
    }
    final bytes = utf8.encode(display);
    return using(
      (arena) => _action(
        viewer,
        action.code,
        generation,
        x,
        y,
        code,
        down,
        _bytes(arena, bytes),
        bytes.length,
      ),
    );
  }

  DesktopInfo inspect(int viewer) {
    final snapshot = _snapshot;
    final value = snapshot != null
        ? _json?.read(snapshot(viewer))
        : using((arena) {
            const capacity = 64 * 1024;
            final output = arena<ffi.Uint8>(capacity);
            final count = _info(viewer, output, capacity);
            return count == 0 ? null : decodeNativeJson(output, count);
          });
    return value == null ? const DesktopInfo() : DesktopInfo.fromJson(value);
  }

  Future<Object?> local(Map<String, Object?> request) {
    final path = preview.libraryPath;
    // The existing native ABI names the set_recent_group operation recent_group.
    final wire = request['operation'] == 'set_recent_group'
        ? {...request, 'operation': 'recent_group'}
        : request;
    return _LocalWorker.forPath(path).request(wire);
  }
}

extension NativeDesktopPower on NativeDesktop {
  Future<bool> setPreventSleep(bool enabled) async {
    try {
      return await local({
            'operation': 'set_prevent_sleep',
            'enabled': enabled,
          }) ==
          true;
    } on StateError {
      return false;
    }
  }
}

extension NativeDesktopTransferHistory on NativeDesktop {
  Future<int> appendTransferHistory(Map<String, Object?> entry) async =>
      await local({'operation': 'append_transfer_history', 'entry': entry})
          as int;

  Future<List<Map<String, Object?>>> listTransferHistory({
    int? beforeId,
    int limit = 16,
  }) async {
    final result = await local({
      'operation': 'list_transfer_history',
      'before_id': ?beforeId,
      'limit': limit,
    });
    if (result is! List) throw StateError('Transfer history is unavailable.');
    return result.map((item) => (item as Map).cast<String, Object?>()).toList();
  }

  Future<int?> transferHistoryCount() async {
    try {
      final result = await local({'operation': 'transfer_history_count'});
      return result is int ? result : null;
    } on StateError {
      return null; // Older native libraries still support paging the history.
    }
  }

  Future<void> clearTransferHistory() async {
    await local({'operation': 'clear_transfer_history'});
  }
}

// Workers and their scheduling policy are shared per library and Flutter
// engine. No native handles or credential buffers cross isolates.
final class _LocalWorker {
  static final _queues = <String, LocalRequests>{};
  static final _workers = <(String, int), _LocalWorker>{};
  static LocalRequests forPath(String path) => _queues.putIfAbsent(
    path,
    () => LocalRequests(
      (lane, request) => _workers
          .putIfAbsent((path, lane), () => _LocalWorker(path, lane))
          .request(request),
    ),
  );

  final _ready = Completer<SendPort>();
  final _pending = <int, Completer<Object?>>{};
  final _events = ReceivePort();
  int _next = 0;
  bool _closed = false;

  _LocalWorker(String path, int lane) {
    void close() {
      if (_closed) return;
      _closed = true;
      _workers.remove((path, lane));
      _events.close();
      final error = LocalSettingsIssue('unavailable');
      if (!_ready.isCompleted) _ready.completeError(error);
      for (final reply in _pending.values) {
        reply.completeError(error);
      }
      _pending.clear();
    }

    _events.listen((message) {
      switch (message) {
        case final SendPort port:
          _ready.complete(port);
        case (final int id, final String? error, final Object? value):
          final reply = _pending.remove(id);
          if (error == null) {
            reply?.complete(value);
          } else {
            reply?.completeError(LocalSettingsIssue(error));
          }
        default:
          close();
      }
    });
    unawaited(
      Isolate.spawn(
        _run,
        (path, _events.sendPort),
        onExit: _events.sendPort,
        onError: _events.sendPort,
        debugName: 'twinsill-local-$lane',
      ).then<void>((_) {}, onError: (Object _) => close()),
    );
  }

  Future<Object?> request(Map<String, Object?> request) async {
    final port = await _ready.future;
    if (_closed) throw LocalSettingsIssue('unavailable');
    final id = ++_next;
    final reply = _pending[id] = Completer<Object?>();
    try {
      port.send((id, request));
      return await reply.future;
    } finally {
      _pending.remove(id);
    }
  }

  static Future<void> _run((String, SendPort) start) async {
    final (path, reply) = start;
    final library = ffi.DynamicLibrary.open(path);
    final requests = ReceivePort();
    try {
      final execute = _bindLocal(library);
      reply.send(requests.sendPort);
      await for (final message in requests) {
        final (id, request) = message as (int, Map<String, Object?>);
        try {
          reply.send((id, null, execute(request)));
        } on LocalSettingsIssue catch (error) {
          reply.send((id, error.code, null));
        } catch (_) {
          reply.send((id, 'invalid_request', null));
        }
      }
    } finally {
      requests.close();
      library.close();
    }
  }
}

Object? Function(Map<String, Object?>) _bindLocal(ffi.DynamicLibrary library) {
  final json = NativeJson.tryLoad(library);
  final snapshot = json?.exchange('nexdesk_m2_local_snapshot');
  final exchange = snapshot != null
      ? null
      : library.lookupFunction<
          ffi.Size Function(
            ffi.Pointer<ffi.Uint8>,
            ffi.Size,
            ffi.Pointer<ffi.Uint8>,
            ffi.Size,
          ),
          _Local
        >('nexdesk_m2_local');
  return (request) {
    final bytes = utf8.encode(jsonEncode(request));
    return using((arena) {
      final input = _bytes(arena, bytes);
      try {
        Map<String, Object?>? reply;
        if (snapshot != null) {
          reply = json?.read(snapshot(input, bytes.length));
        } else if (exchange != null) {
          const capacity = 64 * 1024;
          final result = arena<ffi.Uint8>(capacity);
          final count = exchange(input, bytes.length, result, capacity);
          if (count != 0) reply = decodeNativeJson(result, count);
        }
        if (reply == null) throw LocalSettingsIssue('invalid_request');
        if (reply['error'] case final String code) {
          throw LocalSettingsIssue(code);
        }
        return reply['ok'];
      } finally {
        if (bytes.isNotEmpty) {
          input.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
          bytes.fillRange(0, bytes.length, 0);
        }
      }
    });
  };
}

ffi.Pointer<ffi.Uint8> _bytes(Arena arena, List<int> bytes) {
  if (bytes.isEmpty) return ffi.nullptr;
  final data = arena<ffi.Uint8>(bytes.length);
  data.asTypedList(bytes.length).setAll(0, bytes);
  return data;
}

final class LocalSettingsIssue extends StateError {
  LocalSettingsIssue(this.code) : super(_message(code));
  final String code;

  static String _message(String code) => switch (code) {
    'data_directory_unavailable' => '无法打开 邻窗 Twinsill 数据目录。',
    'database_unavailable' => '本机设置数据库暂时不可用。',
    'credentials_unavailable' => '无法访问系统凭据库。',
    'credential_lock_unavailable' => '无法锁定本机凭据，请稍后重试。',
    'invalid_settings' => '设置内容无效。',
    'invalid_request' => '本机设置请求无效。',
    'invalid_pairing' => '已保存的配对信息无效。',
    'invalid_controller' => '控制端身份无效或凭据不可用。',
    'limit' => '设置结果超过可读取的大小。',
    _ => '无法访问本机设置或系统凭据。',
  };

  @override
  String toString() => message;
}

String? _optionalText(Object? value) {
  final text = value is String ? value.trim() : '';
  return text.isEmpty ? null : text;
}

enum PrivacyAvailabilityReason {
  unsupported('unsupported'),
  deniedByHost('denied_by_host'),
  escapedLocally('escaped_locally'),
  captureUnfiltered('capture_unfiltered'),
  available('available');

  const PrivacyAvailabilityReason(this.wire);
  final String wire;

  static PrivacyAvailabilityReason? tryParse(Object? value) =>
      values.where((reason) => reason.wire == value).firstOrNull;
}

enum DisplayRateCapReason {
  none('none'),
  monitorRefresh('monitor_refresh'),
  lowPowerMode('low_power_mode'),
  bandwidthLimit('bandwidth_limit'),
  platformLimit('platform_limit'),
  unknownRefresh('unknown_refresh');

  const DisplayRateCapReason(this.wire);
  final String wire;

  static DisplayRateCapReason? tryParse(Object? value) =>
      values.where((reason) => reason.wire == value).firstOrNull;
}

final class DesktopInfo {
  const DesktopInfo({
    this.identity,
    this.generation = 0,
    this.canInput = false,
    this.canRequestControl,
    this.sessionSecuritySupported = false,
    this.lockOnDisconnect,
    this.virtualDisplaySupported,
    this.virtualDisplayActive,
    this.virtualDisplayStatus,
    this.privacyCapabilities,
    this.privacyScreenReason,
    this.localMuteReason,
    this.privacyActive = 0,
    this.wolRelay = false,
    this.powerActionsSupported = false,
    this.clipboardSyncSupported = false,
    this.clipboardMediaSupported = false,
    this.clipboardTextVariantSupported = false,
    this.quickFiles = 0,
    this.canRequestQuickFiles = false,
    this.mediaInterrupted = false,
    this.selected = '',
    this.displays = const [],
    this.notice = '',
    this.sourceWidth = 0,
    this.sourceHeight = 0,
    this.displayRate,
    this.route,
    this.transportEngine,
    this.connectionAttempt,
    this.attemptedEngine,
    this.nativeDiagnosticCode,
    this.nativeStartupStage,
    this.fecRecoveredShards,
    this.rttMs,
    this.decodeFps,
    this.receiveKbps,
    this.videoCodec,
    this.chroma444 = false,
    this.chroma444Available = false,
    this.hardwareEncoding,
    this.captureZeroCopy,
    this.h264Profile,
    this.renderBackend,
    this.decodeMs,
    this.renderMs,
    this.os = '',
    this.remoteOs,
    this.hostName,
    this.appVersion = '',
    this.storageFailed = false,
    this.savedCredentials,
  });

  factory DesktopInfo.fromJson(Map<String, Object?> json) {
    final data = json['desktop'] as Map? ?? const {};
    final displays = data['displays'] as List? ?? const [];
    final security = data['security'];
    int? privacyMask(String key) {
      final bits = security is Map ? security[key] : null;
      return bits is int && bits >= 0 ? bits & 7 : null;
    }

    return DesktopInfo(
      identity: json['identity'] as String?,
      generation: data['generation'] as int? ?? 0,
      canInput: data['can_input'] == true,
      canRequestControl: json['can_request_control'] as bool?,
      sessionSecuritySupported: security is Map,
      lockOnDisconnect:
          security is Map && security['lock_on_disconnect'] is bool
          ? security['lock_on_disconnect'] as bool
          : null,
      virtualDisplaySupported:
          security is Map && security['virtual_display_supported'] is bool
          ? security['virtual_display_supported'] as bool
          : null,
      virtualDisplayStatus:
          security is Map && security['virtual_display_status'] is String
          ? security['virtual_display_status'] as String
          : null,
      virtualDisplayActive:
          security is Map &&
              security['virtual_display_active'] is String &&
              security['virtual_display_active'] != ''
          ? security['virtual_display_active'] as String
          : null,
      privacyCapabilities: privacyMask('privacy_capabilities'),
      privacyScreenReason: PrivacyAvailabilityReason.tryParse(
        security is Map ? security['privacy_screen_reason'] : null,
      ),
      localMuteReason: PrivacyAvailabilityReason.tryParse(
        security is Map ? security['local_mute_reason'] : null,
      ),
      privacyActive: privacyMask('privacy_active') ?? 0,
      wolRelay: security is Map && security['wol_relay'] == true,
      powerActionsSupported:
          security is Map && security['power_actions'] == true,
      clipboardSyncSupported:
          security is Map && security['clipboard_sync'] == true,
      clipboardMediaSupported:
          security is Map &&
          security['clipboard_sync'] == true &&
          security['clipboard_media'] == true,
      canRequestQuickFiles:
          security is Map &&
          data['can_input'] == true &&
          security['quick_files'] == 0,
      quickFiles: security is Map && data['can_input'] == true
          ? switch (security['quick_files']) {
              1 => 1,
              3
                  when security['clipboard_media'] == true &&
                      security['clipboard_sync'] == true =>
                3,
              _ => 0,
            }
          : 0,
      clipboardTextVariantSupported:
          security is Map &&
          security['clipboard_sync'] == true &&
          security['clipboard_media'] == true &&
          security['clipboard_text_variant'] == true,
      mediaInterrupted: json['media_interrupted'] == true,
      selected: data['selected'] as String? ?? '',
      displays: displays
          .whereType<Map>()
          .map(
            (display) => DisplayChoice(
              display['id'] as String,
              display['label'] as String,
            ),
          )
          .toList(growable: false),
      notice: data['notice'] as String? ?? '',
      sourceWidth: data['width'] as int? ?? 0,
      sourceHeight: data['height'] as int? ?? 0,
      displayRate: switch (data['display_rate']) {
        {'requested': final int requested, 'effective': final int effective}
            when (requested == 0 ||
                    requested >= 10 && requested <= VideoQuality.maxFps) &&
                effective >= 10 &&
                effective <= VideoQuality.maxFps &&
                (requested == 0 || effective <= requested) =>
          (
            requested: requested,
            effective: effective,
            capReason: DisplayRateCapReason.tryParse(
              data['display_rate']['cap_reason'],
            ),
          ),
        _ => null,
      },
      route: json['route'] as String?,
      transportEngine: json['transport_engine'] as String?,
      connectionAttempt: json['connection_attempt'] as int?,
      attemptedEngine: json['attempted_engine'] as String?,
      nativeDiagnosticCode: json['native_diagnostic_code'] as String?,
      nativeStartupStage:
          json['native_startup_stage'] as String? ??
          (json['transport_engine'] == 'webrtc' ? 'accepted' : null),
      fecRecoveredShards: json['fec_recovered_shards'] as int?,
      rttMs: (json['rtt_ms'] as num?)?.toDouble(),
      decodeFps: (json['decode_fps'] as num?)?.toDouble(),
      receiveKbps: (json['receive_kbps'] as num?)?.toDouble(),
      videoCodec: json['video_codec'] as String?,
      chroma444: json['chroma_444'] == true,
      chroma444Available: json['chroma_444_available'] == true,
      hardwareEncoding: data['hardware_encoding'] as bool?,
      captureZeroCopy: data['capture_zero_copy'] as bool?,
      h264Profile: data['h264_profile_idc'] as int?,
      renderBackend: json['render_backend'] as String?,
      decodeMs: (json['decode_ms'] as num?)?.toDouble(),
      renderMs: (json['render_ms'] as num?)?.toDouble(),
      os: json['os'] as String? ?? '',
      hostName: _optionalText(data['host_name']),
      remoteOs: switch ((_optionalText(data['host_os']) ??
              _optionalText(data['os']) ??
              _optionalText(json['os']))
          ?.toLowerCase()) {
        'macos' => 'macOS',
        'windows' => 'Windows',
        'linux' => 'Linux',
        _ => null,
      },
      appVersion: json['app_version'] as String? ?? '',
      storageFailed: json['storage_failed'] == true,
      savedCredentials: json['saved_credentials'] as bool?,
    );
  }

  final String? identity;
  final int generation;
  final int sourceWidth, sourceHeight;
  final ({int requested, int effective, DisplayRateCapReason? capReason})?
  displayRate;
  final String? route, transportEngine, nativeDiagnosticCode;
  final int? connectionAttempt;
  final String? attemptedEngine;
  final String? nativeStartupStage;
  final int? fecRecoveredShards;
  final double? rttMs, decodeFps;
  final double? receiveKbps;
  final String? videoCodec;
  final bool chroma444, chroma444Available;
  final bool? hardwareEncoding;
  final bool? captureZeroCopy;
  final int? h264Profile;
  final String? renderBackend;
  final double? decodeMs, renderMs;
  final String os, appVersion;
  final String? remoteOs, hostName;
  final bool canInput, storageFailed, mediaInterrupted;
  final bool? canRequestControl;

  String? get inputRestriction => switch (notice) {
    'input_disabled' => '对方已关闭键鼠控制',
    'input_view_only' => '对方仅允许此设备观看',
    'input_requires_screen' => '当前共享来源仅支持观看',
    'input_unavailable' when remoteOs == 'macOS' =>
      '可以看画面，暂时不能操作。请对方在 Mac 的「隐私与安全性 → 辅助功能」中检查邻窗的权限。',
    'input_unavailable' => '对方电脑暂时无法接受键鼠操作',
    _ => canRequestControl == false && !canInput ? '当前会话无法申请控制' : null,
  };
  final bool sessionSecuritySupported;
  final bool? lockOnDisconnect;
  final bool? virtualDisplaySupported;
  final String? virtualDisplayActive, virtualDisplayStatus;
  final int? privacyCapabilities;
  final PrivacyAvailabilityReason? privacyScreenReason, localMuteReason;
  final int privacyActive;
  final bool wolRelay;
  final bool powerActionsSupported;
  final bool clipboardSyncSupported;
  final bool clipboardMediaSupported;
  final bool clipboardTextVariantSupported;
  final int quickFiles;
  final bool canRequestQuickFiles;
  final bool? savedCredentials;
  final String selected, notice;
  final List<DisplayChoice> displays;

  bool matches(DesktopInfo other) =>
      identity == other.identity &&
      generation == other.generation &&
      canInput == other.canInput &&
      canRequestControl == other.canRequestControl &&
      sessionSecuritySupported == other.sessionSecuritySupported &&
      lockOnDisconnect == other.lockOnDisconnect &&
      virtualDisplaySupported == other.virtualDisplaySupported &&
      virtualDisplayActive == other.virtualDisplayActive &&
      virtualDisplayStatus == other.virtualDisplayStatus &&
      privacyCapabilities == other.privacyCapabilities &&
      privacyScreenReason == other.privacyScreenReason &&
      localMuteReason == other.localMuteReason &&
      privacyActive == other.privacyActive &&
      wolRelay == other.wolRelay &&
      powerActionsSupported == other.powerActionsSupported &&
      clipboardSyncSupported == other.clipboardSyncSupported &&
      clipboardMediaSupported == other.clipboardMediaSupported &&
      quickFiles == other.quickFiles &&
      canRequestQuickFiles == other.canRequestQuickFiles &&
      clipboardTextVariantSupported == other.clipboardTextVariantSupported &&
      mediaInterrupted == other.mediaInterrupted &&
      storageFailed == other.storageFailed &&
      savedCredentials == other.savedCredentials &&
      selected == other.selected &&
      notice == other.notice &&
      sourceWidth == other.sourceWidth &&
      sourceHeight == other.sourceHeight &&
      displayRate == other.displayRate &&
      route == other.route &&
      transportEngine == other.transportEngine &&
      connectionAttempt == other.connectionAttempt &&
      attemptedEngine == other.attemptedEngine &&
      nativeDiagnosticCode == other.nativeDiagnosticCode &&
      nativeStartupStage == other.nativeStartupStage &&
      fecRecoveredShards == other.fecRecoveredShards &&
      rttMs == other.rttMs &&
      decodeFps == other.decodeFps &&
      receiveKbps == other.receiveKbps &&
      videoCodec == other.videoCodec &&
      chroma444 == other.chroma444 &&
      chroma444Available == other.chroma444Available &&
      hardwareEncoding == other.hardwareEncoding &&
      captureZeroCopy == other.captureZeroCopy &&
      h264Profile == other.h264Profile &&
      renderBackend == other.renderBackend &&
      decodeMs == other.decodeMs &&
      renderMs == other.renderMs &&
      os == other.os &&
      remoteOs == other.remoteOs &&
      hostName == other.hostName &&
      appVersion == other.appVersion &&
      listEquals(displays, other.displays);
}

final class DisplayChoice {
  const DisplayChoice(this.id, this.label);
  final String id, label;

  @override
  bool operator ==(Object other) =>
      other is DisplayChoice && id == other.id && label == other.label;

  @override
  int get hashCode => Object.hash(id, label);
}

final class RecentDevice {
  const RecentDevice({
    required this.endpoint,
    required this.address,
    required this.port,
    required this.label,
    required this.remembered,
    this.group = '',
    this.origin,
    this.connectedAt,
    this.identity,
    this.hostName,
    this.hostOs,
    this.macAddress,
  });
  factory RecentDevice.fromJson(Map json) => RecentDevice(
    hostName: _optionalText(json['host_name']),
    hostOs: _optionalText(json['host_os']),
    macAddress: _optionalText(json['mac_address']),
    endpoint: json['endpoint'] as String,
    address: json['address'] as String,
    port: json['port'] as int,
    label: json['label'] as String,
    remembered: json['remembered'] == true,
    group: json['group'] as String? ?? '',
    connectedAt: json['connected_at'] as int?,
    identity: json['identity'] as String?,
  );
  factory RecentDevice.fromDirectory(Map json) => RecentDevice(
    hostName: _optionalText(json['host_name']),
    hostOs: _optionalText(json['host_os']),
    macAddress: _optionalText(json['mac_address']),
    endpoint: "${json['device']} · ${json['origin']}",
    address: json['device'] as String,
    port: 0,
    label: json['label'] as String,
    remembered: json['remembered'] == true,
    group: json['group'] as String? ?? '',
    origin: json['origin'] as String,
    connectedAt: json['connected_at'] as int?,
    identity: json['identity'] as String?,
  );
  final String endpoint, address, label, group;
  final String? origin, identity, hostName, hostOs, macAddress;
  final int port;
  final int? connectedAt;
  final bool remembered;

  RecentDevice withHostMetadata(String? name, String? os) {
    if (name == hostName && os == hostOs) return this;
    return RecentDevice(
      endpoint: endpoint,
      address: address,
      port: port,
      label: label,
      remembered: remembered,
      group: group,
      origin: origin,
      identity: identity,
      connectedAt: connectedAt,
      hostName: name,
      hostOs: os,
      macAddress: macAddress,
    );
  }
}
