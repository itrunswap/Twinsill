import 'dart:async';
import 'dart:io' show InternetAddress;

import 'package:flutter/foundation.dart';

import '../lan/local_requests.dart';
import '../lan/native_desktop.dart';

enum RecentAction {
  mac,
  wake,
  rename,
  group,
  presence,
  disconnect,
  forget,
  remove,
}

typedef SessionTarget = (String? origin, String address, int port);

SessionTarget sessionTarget(String? origin, String address, int port) {
  if (origin != null) return (origin, address, 0);
  final ip = InternetAddress.tryParse(address.trim());
  if (ip == null) return (null, address, port);
  var bytes = ip.rawAddress;
  if (bytes.length == 16 &&
      bytes.take(10).every((value) => value == 0) &&
      bytes[10] == 255 &&
      bytes[11] == 255) {
    bytes = bytes.sublist(12);
  }
  return (null, InternetAddress.fromRawAddress(bytes).address, port);
}

SessionTarget recentTarget(RecentDevice device) =>
    sessionTarget(device.origin, device.address, device.port);

enum PresenceResult { online, offline, failed, limited }

final class DevicePresence {
  DevicePresence(
    this.origin,
    this.result,
    this.attempted,
    DevicePresence? previous,
  ) : lastSuccess = switch (result) {
        PresenceResult.online => (at: attempted, online: true),
        PresenceResult.offline => (at: attempted, online: false),
        _ => previous?.lastSuccess,
      };

  // The rotating 12-of-32 sweep takes three normal 30-second intervals.
  // Allow one missed poll, but never renew a successful result on failure.
  static const validity = Duration(minutes: 2);
  final String origin;
  final PresenceResult result;
  final DateTime attempted;
  final ({DateTime at, bool online})? lastSuccess;

  bool? onlineAt(DateTime now) {
    final last = lastSuccess;
    if (last == null) return null;
    final age = now.difference(last.at);
    return age.isNegative || age >= validity ? null : last.online;
  }

  String describe(DateTime now) {
    String time(DateTime at) => [
      at.hour,
      at.minute,
      at.second,
    ].map((n) => n.toString().padLeft(2, '0')).join(':');
    final last = lastSuccess;
    return [
      if (last != null)
        '${time(last.at)} ${last.online ? '在线' : '离线'}${onlineAt(now) == null ? '（已过期）' : ''}',
      if (result == PresenceResult.failed) '${time(attempted)} 查询失败',
      if (result == PresenceResult.limited) '${time(attempted)} 查询受限，请稍后重试',
    ].join(' · ');
  }
}

// Per origin, shared by the visible recent list and device rotation. Keep
// explicit checks independent so the user can still check an individual ID.
final class _PresenceBudget {
  static const window = Duration(seconds: 30);
  static const maximum = 12;
  final _sent = <DateTime>[];
  DateTime? _resume, _increase;
  int _limit = maximum;

  bool _paused(DateTime now) {
    final until = _resume;
    if (until == null || !now.isBefore(until)) return false;
    // A wall clock correction must not suppress probes for hours.
    if (until.difference(now) > window) {
      _resume = now.add(window);
      _increase = _resume!.add(window);
    }
    return true;
  }

  bool reserve(DateTime now) {
    if (_paused(now)) return false;
    _sent.removeWhere((at) => now.isBefore(at) || now.difference(at) >= window);
    if (_increase case final next? when !now.isBefore(next)) {
      if (_limit < maximum) _limit++;
      _increase = _limit < maximum ? now.add(window) : null;
    }
    if (_sent.length >= _limit) return false;
    _sent.add(now);
    return true;
  }

  void limited(DateTime now) {
    // Several probes already in flight may observe the same exhausted window.
    if (_paused(now)) return;
    _limit = (_limit + 1) ~/ 2;
    _resume = now.add(window);
    _increase = _resume!.add(window);
  }
}

final class DeviceHistory extends ChangeNotifier {
  DeviceHistory(this._native, {this.includeInRefresh, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  final NativeDesktop? _native;
  final bool Function(RecentDevice)? includeInRefresh;
  final _probeOrder = <SessionTarget>{};
  List<RecentDevice> _devices = const [];
  final _presence = <SessionTarget, DevicePresence>{};
  final _checking = <SessionTarget, PresenceRequest>{};
  Timer? _expiry;
  int _probeGeneration = 0;
  int _loadGeneration = 0;
  bool _disposed = false, _refreshing = false;

  final _metrics = ProbeMetrics();
  final _budgets = <String, _PresenceBudget>{};
  int _deferred = 0;

  bool _reserve(RecentDevice device) {
    final origin = device.origin;
    if (origin == null || _checking.containsKey(recentTarget(device))) {
      return false;
    }
    final budget = _budgets.putIfAbsent(origin, _PresenceBudget.new);
    if (budget.reserve(_now())) {
      final target = recentTarget(device);
      _probeOrder
        ..remove(target)
        ..add(target);
      return true;
    }
    _deferred++;
    return false;
  }

  // Keep one rotation across both views. A shorter visible list must not
  // discard the position of peers that are only visible on the devices page.
  List<RecentDevice> _rotation(Iterable<RecentDevice> devices) {
    final eligible = {
      for (final device in devices)
        if (device.origin != null && includeInRefresh?.call(device) != false)
          recentTarget(device): device,
    };
    _probeOrder.addAll(eligible.keys);
    return [for (final target in _probeOrder) ?eligible[target]];
  }

  void refreshRecent(Iterable<RecentDevice> devices) {
    if (_disposed || _native == null) return;
    for (final device in _rotation(devices)) {
      if (includeInRefresh?.call(device) != false && _reserve(device)) {
        unawaited(checkPresence(device));
      }
    }
  }

  Map<String, int> presenceDiagnostics() {
    final now = _now();
    final ages = [
      for (final item in _presence.values)
        if (item.lastSuccess case final success? when !success.at.isAfter(now))
          now.difference(success.at).inSeconds,
    ];
    return {
      ..._metrics.toJson(),
      'deferred': _deferred,
      if (ages.isNotEmpty)
        'oldest_success_seconds': ages.reduce((a, b) => a > b ? a : b),
      for (final result in PresenceResult.values)
        result.name: _presence.values.where((p) => p.result == result).length,
    };
  }

  List<RecentDevice> get devices => _devices;
  bool get refreshing => _refreshing;
  bool get hasPresence =>
      _presence.values.any((p) => p.onlineAt(_now()) != null);
  DevicePresence? lastProbe(RecentDevice device) =>
      _presence[recentTarget(device)];
  bool? presence(RecentDevice device) => lastProbe(device)?.onlineAt(_now());
  String? presenceDetail(RecentDevice device) =>
      lastProbe(device)?.describe(_now());

  // Expire stale badges even when the device is outside the next rotation.
  void _scheduleExpiry() {
    _expiry?.cancel();
    final now = _now();
    Duration? earliest;
    for (final presence in _presence.values) {
      if (presence.onlineAt(now) == null) continue;
      final remaining = presence.lastSuccess!.at
          .add(DevicePresence.validity)
          .difference(now);
      if (earliest == null || remaining < earliest) earliest = remaining;
    }
    if (earliest != null) {
      _expiry = Timer(earliest, () {
        if (_disposed) return;
        _scheduleExpiry();
        notifyListeners();
      });
    }
  }

  void cancelChecks({bool clear = false}) {
    _probeGeneration++;
    _refreshing = false;
    for (final pending in _checking.values) {
      pending.cancel();
    }
    _checking.clear();
    if (clear) {
      _presence.clear();
      _probeOrder.clear();
      _budgets.clear();
      _expiry?.cancel();
    }
  }

  bool remembered(SessionTarget target) => _devices.any(
    (device) => device.remembered && recentTarget(device) == target,
  );

  Future<void> load() async {
    final native = _native;
    if (_disposed || native == null) return;
    final generation = ++_loadGeneration;
    try {
      final result = await Future.wait([
        native.local({'operation': 'recent'}),
        if (native.supportsDirectory)
          native.local({'operation': 'directory_recent'}),
      ]);
      if (_disposed || generation != _loadGeneration) return;
      _devices = List.unmodifiable(
        [
          ...((result.first as List).whereType<Map>().map(
            RecentDevice.fromJson,
          )),
          if (result.length == 2)
            ...((result[1] as List).whereType<Map>().map(
              RecentDevice.fromDirectory,
            )),
        ]..sort(
          (left, right) =>
              (right.connectedAt ?? 0).compareTo(left.connectedAt ?? 0),
        ),
      );
      final targets = _devices.map(recentTarget).toSet();
      final origins = _devices.map((device) => device.origin).toSet();
      _budgets.removeWhere((origin, _) => !origins.contains(origin));
      _presence.removeWhere((target, _) => !targets.contains(target));
      _probeOrder.retainAll(targets);
      for (final target in _checking.keys.toSet().difference(targets)) {
        _checking.remove(target)?.cancel();
      }
      _scheduleExpiry();
      notifyListeners();
    } on StateError {
      // Existing records remain available if a refresh briefly fails.
    }
  }

  Future<void> refresh({bool reload = true}) async {
    if (_disposed || _native == null || _refreshing) return;
    final generation = _probeGeneration;
    _refreshing = true;
    notifyListeners();
    try {
      if (reload) await load();
      if (_disposed || generation != _probeGeneration) return;
      var remaining = _PresenceBudget.maximum;
      for (final device in _rotation(_devices)) {
        if (remaining == 0) break;
        if (_disposed || generation != _probeGeneration) return;
        if (includeInRefresh?.call(device) == false || !_reserve(device)) {
          continue;
        }
        remaining--;
        await checkPresence(device);
      }
    } finally {
      if (!_disposed && generation == _probeGeneration) {
        _refreshing = false;
        notifyListeners();
      }
    }
  }

  Future<void> checkPresence(RecentDevice device) async {
    final native = _native;
    final origin = device.origin;
    final target = recentTarget(device);
    if (_disposed ||
        native == null ||
        origin == null ||
        _checking.containsKey(target)) {
      return;
    }
    final request = PresenceRequest(origin, device.address, metrics: _metrics);
    _checking[target] = request;
    var current = false;
    var result = PresenceResult.failed;
    try {
      result = switch (await native.local(request)) {
        {'online': true} => PresenceResult.online,
        {'online': false} => PresenceResult.offline,
        {'issue': 'rate_limited'} => PresenceResult.limited,
        _ => PresenceResult.failed,
      };
    } on StateError {
      // Preserve the previous success and its original expiry.
    } finally {
      current = _checking[target] == request;
      if (current) _checking.remove(target);
    }
    if (!current ||
        _disposed ||
        !_devices.any((item) => recentTarget(item) == target)) {
      return;
    }
    if (result == PresenceResult.limited) {
      _budgets.putIfAbsent(origin, _PresenceBudget.new).limited(_now());
    }
    _presence[target] = DevicePresence(
      origin,
      result,
      _now(),
      _presence[target],
    );
    _scheduleExpiry();
    notifyListeners();
  }

  Future<void> update(
    RecentDevice device,
    RecentAction action, {
    String? value,
  }) async {
    final native = _native;
    if (_disposed || native == null) return;
    final origin = device.origin;
    final target = origin == null
        ? {'endpoint': device.endpoint}
        : {'origin': origin, 'device': device.address};
    final prefix = origin == null ? '' : 'directory_';
    final operation = switch (action) {
      RecentAction.mac => {
        'operation': 'set_device_mac',
        'origin': origin,
        'target': origin == null ? device.endpoint : device.address,
        'mac': value == '' ? null : value,
      },
      RecentAction.rename => {
        'operation': '${prefix}rename',
        ...target,
        'label': value,
      },
      RecentAction.group => {
        'operation': 'recent_group',
        'origin': origin,
        'target': origin == null ? device.endpoint : device.address,
        'name': value,
      },
      RecentAction.forget || RecentAction.remove => {
        'operation': '${prefix}forget',
        ...target,
        'remove_recent': action == RecentAction.remove,
      },
      _ => throw ArgumentError.value(action),
    };
    await native.local(operation);
    await load();
  }

  @override
  void dispose() {
    _disposed = true;
    cancelChecks(clear: true);
    super.dispose();
  }
}
