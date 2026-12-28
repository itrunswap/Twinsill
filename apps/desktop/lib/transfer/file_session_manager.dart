import 'dart:async';

import 'package:flutter/widgets.dart';

import '../devices/device_history.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/session_status.dart';
import '../lan/session_window.dart';
import 'file_transfer_window.dart';
import 'transfer_center.dart';

final class FileSession {
  FileSession(this.launch, this.capabilities);

  final SessionWindowLaunch launch;
  DesktopInfo info = const DesktopInfo();
  int capabilities;
  bool inWindow = false;
  bool _dispatched = false;
  bool Function()? quickAuthorization;
  bool Function()? _parentLive;
  bool _disconnecting = false;
  DateTime? _idleSince;
  Future<bool>? _opening;

  int get viewer => launch.viewer;
  String? get identity => launch.identity ?? info.identity;
  String get label => launch.label;
  SessionTarget get target =>
      sessionTarget(launch.origin, launch.address, launch.port);
  TransferTarget get transferTarget => (viewer: viewer, label: label);
}

typedef CompanionConnectResult = ({FileSession? session, String? issue});

final class _PendingCompanion {
  _PendingCompanion(this.identity, this.viewer, this.generation);
  final int viewer, generation;
  final String? identity;
  final consumers = <bool Function()?>[];
  late final Future<CompanionConnectResult> result;

  bool get needed => consumers.any((active) => active == null || active());
}

final class FileSessionManager extends ChangeNotifier {
  FileSessionManager(
    this.native,
    this.transfers, {
    required this.onEnded,
    required this.localIdentity,
  });

  static const maxSessions = 16;
  final NativeDesktop? native;
  final TransferCenter transfers;
  final ValueChanged<String?> onEnded;
  final ({String? name, String? code}) Function() localIdentity;
  final _sessions = <SessionTarget, FileSession>{};
  // Each delivery belongs to one consented batch, even for the same peer.
  final _deliveries = <int, FileSession>{};
  // Borrowed video viewers are never stopped by the file manager.
  final _quick = <int, FileSession>{};
  final _pending = <SessionTarget, _PendingCompanion>{};
  final _connectingViewers = <int>{};
  Timer? _poller;
  bool _disposed = false;

  Iterable<FileSession> get sessions =>
      _sessions.values.followedBy(_deliveries.values);
  int get availableSessions =>
      maxSessions - _sessions.length - _deliveries.length - _pending.length;
  bool get isFull => availableSessions <= 0;
  bool owns(FileSession session) =>
      _sessions[session.target] == session ||
      _deliveries[session.viewer] == session ||
      _quick[session.viewer] == session;

  DesktopInfo? quickDeliveryInfo(
    SessionWindowLaunch source,
    int viewer,
    String? expected,
  ) {
    final desktop = native;
    if (_disposed ||
        desktop == null ||
        !source.videoEnabled ||
        desktop.preview.inspect(viewer).status != 2) {
      return null;
    }
    final info = desktop.inspect(viewer);
    final identity = info.identity;
    if (identity == null ||
        identity.isEmpty ||
        info.quickFiles & 1 == 0 ||
        expected != null && identity != expected ||
        source.identity != null && identity != source.identity) {
      return null;
    }
    return info;
  }

  FileSession? quickDelivery(
    SessionWindowLaunch source,
    int viewer,
    String? expected,
  ) {
    final desktop = native;
    final info = quickDeliveryInfo(source, viewer, expected);
    if (desktop == null || info == null) return null;
    final identity = info.identity;
    final key = sessionTarget(source.origin, source.address, source.port);
    bool valid() {
      if (_disposed || desktop.preview.inspect(viewer).status != 2) {
        return false;
      }
      final now = desktop.inspect(viewer);
      return now.identity == identity &&
          now.generation == info.generation &&
          now.quickFiles & 1 != 0;
    }

    final previous = _quick[viewer];
    if (previous != null &&
        previous.target == key &&
        previous.quickAuthorization!()) {
      return previous;
    }
    final session =
        FileSession(
            SessionWindowLaunch(
              viewer: viewer,
              address: source.address,
              port: source.port,
              origin: source.origin,
              settings: source.settings,
              preferences: source.preferences,
              saved: source.saved,
              identity: identity,
              displayName: source.displayName,
              videoEnabled: true,
            ),
            0,
          )
          ..info = info
          ..quickAuthorization = valid;
    _quick[viewer] = session;
    _poller ??= Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => _poll(),
    );
    _publish();
    return session;
  }

  void finishDispatch(FileSession session) {
    if (_deliveries[session.viewer] == session) session._dispatched = true;
  }

  bool isConnecting(SessionTarget target) => _pending.containsKey(target);
  FileSession? sessionFor(SessionTarget target) => _sessions[target];

  // Endpoint equality is useful for display and disconnection only. Never
  // substitute a different authenticated peer at a recycled address or ID.
  FileSession? reusableSessionFor(
    SessionTarget target, {
    required String? identity,
  }) {
    final session = _sessions[target];
    if (session == null ||
        identity == null ||
        identity.isEmpty ||
        session.identity != identity ||
        !_isLive(session)) {
      return null;
    }
    return session;
  }

  bool _isLive(FileSession session) {
    final desktop = native;
    if (_disposed ||
        desktop == null ||
        session._parentLive?.call() == false ||
        _sessions[session.target] != session ||
        desktop.preview.inspect(session.viewer).status != 2) {
      return false;
    }
    final identity = desktop.inspect(session.viewer).identity;
    if (session.identity != identity) return false;
    final grant =
        desktop.collaboration?.toolbarState(session.viewer).grant ?? 0;
    if (!canReadFiles(grant) && !canWriteFiles(grant)) return false;
    if (session.capabilities != grant) {
      session.capabilities = grant;
      scheduleMicrotask(() {
        if (!_disposed && owns(session)) notifyListeners();
      });
    }
    return true;
  }

  Future<FileSession?> add(
    SessionWindowLaunch launch, {
    bool delivery = false,
  }) async {
    final desktop = native;
    if (desktop == null || launch.videoEnabled) return null;
    final target = sessionTarget(launch.origin, launch.address, launch.port);
    final existing = delivery ? null : _sessions[target];
    final info = desktop.inspect(launch.viewer);
    final grant = desktop.collaboration?.toolbarState(launch.viewer).grant ?? 0;
    if (_disposed ||
        desktop.preview.inspect(launch.viewer).status != 2 ||
        launch.identity != null && launch.identity != info.identity ||
        existing == null && isFull ||
        (delivery
            ? !isFileDelivery(grant)
            : !(canReadFiles(grant) || canWriteFiles(grant)))) {
      if (existing?.viewer != launch.viewer) {
        await desktop.preview.stop(launch.viewer);
      }
      return null;
    }
    if (existing != null) {
      if (existing.viewer != launch.viewer) {
        await desktop.preview.stop(launch.viewer);
      }
      return reusableSessionFor(target, identity: info.identity);
    }
    final session = FileSession(launch, grant)..info = info;
    if (delivery) {
      _deliveries[session.viewer] = session;
    } else {
      _sessions[target] = session;
    }
    _poller ??= Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => _poll(),
    );
    _publish();
    return session;
  }

  Future<FileSession?> companion(
    SessionWindowLaunch source,
    int viewer, {
    bool notify = true,
    bool Function()? active,
  }) async => (await companionResult(
    source,
    viewer,
    notify: notify,
    active: active,
  )).session;

  Future<CompanionConnectResult> companionResult(
    SessionWindowLaunch source,
    int viewer, {
    bool notify = true,
    bool requestAccess = false,
    bool Function()? active,
  }) async {
    if (_disposed || !source.videoEnabled || active != null && !active()) {
      return (session: null, issue: null);
    }
    CompanionConnectResult mismatch() {
      const issue = '文件连接的设备身份或授权已变化，请核对设备并重新连接。';
      if (notify && !_disposed) onEnded(issue);
      return (session: null, issue: issue);
    }

    final info = native?.inspect(viewer);
    final identity = info?.identity;
    final generation = info?.generation ?? 0;
    if (source.identity != null && source.identity != identity) {
      return mismatch();
    }
    final target = sessionTarget(source.origin, source.address, source.port);
    if (_sessions.containsKey(target)) {
      final existing = reusableSessionFor(target, identity: identity);
      if (existing == null) return mismatch();
      return (session: existing, issue: null);
    }
    final pending = _pending[target];
    if (pending != null) {
      if (identity == null ||
          identity.isEmpty ||
          pending.identity != identity ||
          pending.viewer != viewer ||
          pending.generation != generation) {
        return mismatch();
      }
      pending.consumers.add(active);
      final result = await pending.result;
      if (active != null && !active()) return (session: null, issue: null);
      if (result.session != null &&
          reusableSessionFor(target, identity: identity) != result.session) {
        return mismatch();
      }
      return result;
    }
    if (isFull) {
      const issue = '文件连接数已达上限，请先断开一项。';
      if (notify) onEnded(issue);
      return (session: null, issue: issue);
    }
    final connection = _PendingCompanion(identity, viewer, generation)
      ..consumers.add(active);
    _pending[target] = connection;
    connection.result = _connectCompanion(
      source,
      viewer,
      connection,
      requestAccess: requestAccess,
    );
    if (_pending[target] == connection) notifyListeners();
    try {
      final result = await connection.result;
      if (active != null && !active()) return (session: null, issue: null);
      if (notify && !_disposed && result.issue != null) onEnded(result.issue);
      return result;
    } finally {
      if (_pending[target] == connection) {
        _pending.remove(target);
        if (!_disposed) notifyListeners();
      }
    }
  }

  Future<CompanionConnectResult> _connectCompanion(
    SessionWindowLaunch source,
    int sourceViewer,
    _PendingCompanion connection, {
    required bool requestAccess,
  }) async {
    final desktop = native;
    if (desktop == null || desktop.collaboration == null) {
      return (session: null, issue: null);
    }
    bool parentLive() {
      if (_disposed || desktop.preview.inspect(sourceViewer).status != 2) {
        return false;
      }
      final info = desktop.inspect(sourceViewer);
      return info.identity == connection.identity &&
          info.generation == connection.generation;
    }

    final linked = hasManagerLink(
      desktop.collaboration!.toolbarState(sourceViewer).grant ?? 0,
    );
    if (linked &&
        (connection.identity == null ||
            connection.identity!.isEmpty ||
            !parentLive())) {
      return (session: null, issue: '当前远控连接已变化，请重新验证文件连接。');
    }
    final viewer = requestAccess
        ? desktop.requestCompanionFiles(sourceViewer)
        : desktop.connectCompanionFiles(sourceViewer);
    if (viewer == null) {
      return (session: null, issue: '当前核心不支持会话内申请文件权限，请升级或从文件中心连接。');
    }
    if (viewer == 0) {
      return (
        session: null,
        issue: desktop.viewerPoolFull
            ? NativeDesktop.viewerLimitMessage
            : '无法建立独立文件连接，请检查文件权限或重新连接设备。',
      );
    }
    _connectingViewers.add(viewer);
    try {
      // Native handles authentication, consent and connection deadlines.
      while (!_disposed) {
        // Only the newly allocated viewer is provisional. Existing sessions
        // and companions with another live consumer must survive a tab close.
        if (!connection.needed || linked && !parentLive()) {
          _pending.remove(
            sessionTarget(source.origin, source.address, source.port),
          );
          _connectingViewers.remove(viewer);
          notifyListeners();
          await desktop.preview.stop(viewer);
          return (session: null, issue: null);
        }
        final status = desktop.preview.inspect(viewer).status;
        if (status == 2) {
          _connectingViewers.remove(viewer);
          // Transfer the reservation before add's synchronous capacity check.
          final target = sessionTarget(
            source.origin,
            source.address,
            source.port,
          );
          if (_pending[target] == connection) _pending.remove(target);
          final session = await add(
            SessionWindowLaunch(
              viewer: viewer,
              address: source.address,
              port: source.port,
              origin: source.origin,
              settings: source.settings,
              preferences: source.preferences,
              saved: source.saved,
              identity: connection.identity,
              displayName: source.displayName,
              videoEnabled: false,
            ),
          );
          if (session == null && !_disposed) notifyListeners();
          if (linked && session != null && session.viewer == viewer) {
            session._parentLive = parentLive;
          }
          if (session != null &&
              session.viewer == viewer &&
              (!connection.needed || linked && !parentLive()) &&
              !session.inWindow &&
              session._opening == null) {
            await _remove(session);
            return (session: null, issue: null);
          }
          return (session: session, issue: null);
        }
        final issue = sessionError(
          status,
          byId: source.origin != null,
          videoEnabled: false,
        );
        if (issue != null || status == 12) {
          _connectingViewers.remove(viewer);
          await desktop.preview.stop(viewer);
          return (session: null, issue: issue ?? '文件连接无法验证被控设备。');
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      return (session: null, issue: null);
    } finally {
      _connectingViewers.remove(viewer);
    }
  }

  Future<bool> show(FileSession session) async {
    if (!_isLive(session)) return false;
    if (session._opening case final opening?) return opening;
    final opening = _show(session);
    session._opening = opening;
    try {
      return await opening;
    } finally {
      session._opening = null;
    }
  }

  Future<bool> _show(FileSession session) async {
    if (session.inWindow) {
      final focused = await FileTransferWindow.focus(session.viewer);
      if (!_isLive(session)) return false;
      if (focused) return true;
      session.inWindow = false;
    }
    final local = localIdentity();
    final opened = await FileTransferWindow.open(
      FileTransferWindowLaunch(
        session: session.launch,
        localName: local.name,
        localDeviceCode: local.code,
      ),
    );
    if (!_isLive(session)) {
      if (opened) await FileTransferWindow.requestClose(session.viewer);
      return false;
    }
    session.inWindow = opened;
    notifyListeners();
    return opened;
  }

  void windowClosed(int viewer) {
    if (_disposed) return;
    final session = sessions.where((item) => item.viewer == viewer).firstOrNull;
    if (session == null) return;
    session.inWindow = false;
    if (!session._disconnecting &&
        session._parentLive?.call() == true &&
        _isLive(session) &&
        transfers.tasksFor(viewer).every((task) => task.terminal)) {
      notifyListeners();
      return;
    }
    unawaited(_remove(session));
  }

  Future<void> disconnect(
    FileSession session, {
    Future<bool> Function()? confirm,
  }) async {
    if (_disposed || _sessions[session.target] != session) return;
    if (session.inWindow) {
      session._disconnecting = true;
      if (await FileTransferWindow.requestClose(session.viewer)) return;
      session._disconnecting = false;
      if (_disposed || _sessions[session.target] != session) return;
      session.inWindow = false;
      notifyListeners();
    }
    if (confirm == null || await confirm()) await _remove(session);
  }

  Future<void> _remove(FileSession session, {String? issue}) async {
    if (!owns(session)) return;
    if (_deliveries.remove(session.viewer) == null) {
      _sessions.remove(session.target);
    }
    if (sessions.isEmpty && _quick.isEmpty) {
      _poller?.cancel();
      _poller = null;
    }
    _publish();
    await native?.preview.stop(session.viewer);
    if (!_disposed) onEnded(issue);
  }

  void _poll() {
    final desktop = native!;
    final previous = _quick.length;
    _quick.removeWhere((_, s) => !s.quickAuthorization!());
    if (_quick.isEmpty && sessions.isEmpty) {
      _poller?.cancel();
      _poller = null;
    }
    var changed = _quick.length != previous;
    var identityChanged = false;
    for (final session in sessions.toList()) {
      if (session._parentLive?.call() == false) {
        if (session.inWindow) {
          unawaited(FileTransferWindow.requestClose(session.viewer));
        }
        unawaited(_remove(session));
        continue;
      }
      if (session._dispatched) {
        final tasks = transfers.tasksFor(session.viewer);
        if (tasks.every((task) => task.terminal)) {
          session._idleSince ??= DateTime.now();
          if (!tasks.any((task) => task.retryable) ||
              DateTime.now().difference(session._idleSince!) >
                  const Duration(minutes: 2)) {
            unawaited(_remove(session));
            continue;
          }
        } else {
          session._idleSince = null;
        }
      }
      final status = desktop.preview.inspect(session.viewer).status;
      final issue = sessionError(
        status,
        byId: session.launch.origin != null,
        videoEnabled: false,
      );
      if (issue != null) {
        if (session.inWindow) {
          unawaited(FileTransferWindow.requestClose(session.viewer));
        }
        unawaited(_remove(session, issue: '${session.label} · $issue'));
      } else if (status == 2) {
        final info = desktop.inspect(session.viewer);
        final grant =
            desktop.collaboration?.toolbarState(session.viewer).grant ?? 0;
        final allowed = _deliveries.containsKey(session.viewer)
            ? isFileDelivery(grant)
            : canReadFiles(grant) || canWriteFiles(grant);
        if (!allowed || session.identity != info.identity) {
          if (session.inWindow) {
            unawaited(FileTransferWindow.requestClose(session.viewer));
          }
          unawaited(_remove(session, issue: '${session.label} · 文件访问已停止。'));
          continue;
        }
        if (session.info.hostName != info.hostName ||
            session.info.remoteOs != info.remoteOs) {
          session.info = info;
          identityChanged = true;
        }
        if (grant != session.capabilities) {
          session.capabilities = grant;
          changed = true;
        }
      }
    }
    if (changed) {
      _publish();
    } else if (identityChanged) {
      notifyListeners();
    }
  }

  void _publish() {
    transfers.setSessions(
      this,
      sessions.followedBy(_quick.values).map((item) => item.transferTarget),
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _poller?.cancel();
    if (native case final desktop?) {
      for (final viewer in [
        ..._connectingViewers,
        ...sessions.map((item) => item.viewer),
      ]) {
        unawaited(desktop.preview.stop(viewer));
      }
    }
    _sessions.clear();
    _deliveries.clear();
    _quick.clear();
    transfers.setSessions(this, []);
    super.dispose();
  }
}
