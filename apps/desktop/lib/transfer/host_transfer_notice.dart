import 'dart:async';

import 'package:flutter/foundation.dart';

import '../ui/theme/nd_tokens.dart';
import 'local_directories.dart';

enum HostTransferDirection { incoming, outgoing }

enum HostTransferPhase { open, progress, paused, complete, canceled }

enum HostTransferNoticeAction {
  abort,
  hideProgress,
  dismissReceived,
  openDirectory,
  dismissOutgoing,
}

@immutable
final class HostTransferActivity {
  const HostTransferActivity({
    required this.session,
    required this.transfer,
    required this.direction,
    required this.phase,
    required this.peer,
    required this.peerCode,
    required this.fileName,
    required this.hostPath,
    required this.hostDirectory,
    required this.bytes,
    required this.size,
  });

  static HostTransferActivity? tryParse(Object? data) {
    if (data is! Map ||
        data['session'] is! int ||
        data['transfer'] is! int ||
        data['bytes'] is! int ||
        data['size'] is! int ||
        data['file_name'] is! String ||
        data['host_path'] is! String ||
        data['host_directory'] is! String) {
      return null;
    }
    final direction = HostTransferDirection.values
        .where((value) => value.name == data['direction'])
        .firstOrNull;
    final phase = HostTransferPhase.values
        .where((value) => value.name == data['phase'])
        .firstOrNull;
    if (direction == null || phase == null) return null;
    final peer = data['peer'];
    final code = data['peer_code'];
    return HostTransferActivity(
      session: data['session'] as int,
      transfer: data['transfer'] as int,
      direction: direction,
      phase: phase,
      peer: peer is String && peer.isNotEmpty ? peer : '远端设备',
      peerCode: code is String ? code : '',
      fileName: data['file_name'] as String,
      hostPath: data['host_path'] as String,
      hostDirectory: data['host_directory'] as String,
      bytes: data['bytes'] as int,
      size: data['size'] as int,
    );
  }

  final int session, transfer, bytes, size;
  final HostTransferDirection direction;
  final HostTransferPhase phase;
  final String peer, peerCode, fileName, hostPath, hostDirectory;

  String get id => '$session/${direction.name}/$transfer';
  bool get incoming => direction == HostTransferDirection.incoming;
  double get progress => size <= 0 ? 0 : (bytes / size).clamp(0, 1);

  Map<String, Object> toJson() => {
    'session': session,
    'transfer': transfer,
    'direction': direction.name,
    'phase': phase.name,
    'peer': peer,
    'peer_code': peerCode,
    'file_name': fileName,
    'host_path': hostPath,
    'host_directory': hostDirectory,
    'bytes': bytes,
    'size': size,
  };
}

@immutable
final class HostTransferNotices {
  const HostTransferNotices({
    this.progress,
    this.received,
    this.receivedCount = 0,
    this.receivedDirectory = '',
    this.receivedAcrossDirectories = false,
    this.outgoing,
    this.outgoingFading = false,
  });

  factory HostTransferNotices.fromJson(Object? json) {
    if (json is! Map) return const HostTransferNotices();
    final count = json['received_count'];
    final directory = json['received_directory'];
    return HostTransferNotices(
      progress: HostTransferActivity.tryParse(json['progress']),
      received: HostTransferActivity.tryParse(json['received']),
      receivedCount: count is int ? count : 0,
      receivedDirectory: directory is String ? directory : '',
      receivedAcrossDirectories: json['received_across_directories'] == true,
      outgoing: HostTransferActivity.tryParse(json['outgoing']),
      outgoingFading: json['outgoing_fading'] == true,
    );
  }

  final HostTransferActivity? progress, received, outgoing;
  final int receivedCount;
  final String receivedDirectory;
  final bool receivedAcrossDirectories;
  final bool outgoingFading;

  bool get isEmpty => progress == null && received == null && outgoing == null;

  Map<String, Object?> toJson() => {
    'progress': progress?.toJson(),
    'received': received?.toJson(),
    'received_count': receivedCount,
    'received_directory': receivedDirectory,
    'received_across_directories': receivedAcrossDirectories,
    'outgoing': outgoing?.toJson(),
    'outgoing_fading': outgoingFading,
  };
}

final class HostTransferNoticeController extends ChangeNotifier {
  HostTransferNoticeController({
    required this.abort,
    this.openDirectory = openLocalDirectory,
    this.onDirectoryError,
    this._enabled = true,
  });

  static const outgoingDuration = Duration(milliseconds: 3500);

  final ValueChanged<int> abort;
  final DirectoryOpener openDirectory;
  final VoidCallback? onDirectoryError;
  final _active = <String, HostTransferActivity>{};
  final _hidden = <String>{};
  final _receivedFiles = <String>{};
  HostTransferActivity? _received, _outgoing;
  String _receivedDirectory = '';
  bool _receivedAcrossDirectories = false;
  Timer? _outgoingTimer;
  bool _outgoingFading = false;
  bool _enabled;
  bool _disposed = false;

  HostTransferNotices get notices => HostTransferNotices(
    progress: _active.values
        .where((activity) => !_hidden.contains(activity.id))
        .lastOrNull,
    received: _received,
    receivedCount: _receivedFiles.length,
    receivedDirectory: _receivedDirectory,
    receivedAcrossDirectories: _receivedAcrossDirectories,
    outgoing: _outgoing,
    outgoingFading: _outgoingFading,
  );

  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) {
      _active.clear();
      _hidden.clear();
      _clearReceived();
      _clearOutgoing();
      notifyListeners();
    }
  }

  void receive(HostTransferActivity transfer) {
    if (!_enabled) return;
    switch (transfer.phase) {
      case HostTransferPhase.open:
        _hidden.remove(transfer.id);
        _active[transfer.id] = transfer;
      case HostTransferPhase.progress:
        _active[transfer.id] = transfer;
        if (_hidden.contains(transfer.id)) return;
      case HostTransferPhase.paused:
      case HostTransferPhase.canceled:
        _retire(transfer);
      case HostTransferPhase.complete:
        _retire(transfer);
        if (transfer.incoming) {
          final current = _received;
          // Group receipts from one session until the user clears the card.
          if (current?.session != transfer.session) {
            _clearReceived();
            _received = transfer;
          }
          if (_receivedFiles.add(transfer.id)) {
            _receivedAcrossDirectories =
                _received?.hostDirectory != transfer.hostDirectory ||
                _receivedAcrossDirectories;
            _receivedDirectory = transfer.hostDirectory;
          }
        } else {
          _clearOutgoing();
          _outgoing = transfer;
          _outgoingTimer = Timer(outgoingDuration, _fadeOutgoing);
        }
    }
    notifyListeners();
  }

  void sessionEnded(int? session) {
    final before = _active.length;
    _active.removeWhere(
      (_, file) => session == null || file.session == session,
    );
    _hidden.removeWhere((id) => !_active.containsKey(id));
    if (session == null) _clearReceived();
    if (before != _active.length || session == null) notifyListeners();
  }

  Future<void> act(HostTransferNoticeAction action, String id) async {
    if (!_enabled) return;
    switch (action) {
      case HostTransferNoticeAction.abort:
        if (_active[id] case final transfer?) abort(transfer.session);
      case HostTransferNoticeAction.hideProgress:
        if (_active.containsKey(id) && _hidden.add(id)) notifyListeners();
      case HostTransferNoticeAction.dismissReceived:
      case HostTransferNoticeAction.openDirectory:
        final received = _received;
        if (received == null || received.id != id) return;
        final path = _receivedDirectory;
        _clearReceived();
        notifyListeners();
        if (action == HostTransferNoticeAction.openDirectory) {
          final opened = await openDirectory(path);
          if (!_disposed && !opened) onDirectoryError?.call();
        }
      case HostTransferNoticeAction.dismissOutgoing:
        if (_outgoing?.id == id) _fadeOutgoing();
    }
  }

  void _retire(HostTransferActivity transfer) {
    _active.remove(transfer.id);
    _hidden.remove(transfer.id);
  }

  void _clearReceived() {
    _received = null;
    _receivedFiles.clear();
    _receivedDirectory = '';
    _receivedAcrossDirectories = false;
  }

  void _fadeOutgoing() {
    if (_outgoingFading) return;
    _outgoingTimer?.cancel();
    _outgoingFading = true;
    notifyListeners();
    _outgoingTimer = Timer(NdMotion.feedback, () {
      _clearOutgoing();
      notifyListeners();
    });
  }

  void _clearOutgoing() {
    _outgoingTimer?.cancel();
    _outgoingTimer = null;
    _outgoing = null;
    _outgoingFading = false;
  }

  @override
  void dispose() {
    _disposed = true;
    _clearOutgoing();
    super.dispose();
  }
}
