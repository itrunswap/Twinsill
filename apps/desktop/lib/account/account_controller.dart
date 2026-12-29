import 'dart:async';

import 'package:flutter/foundation.dart';

import '../connection/directory_origin.dart';
import '../lan/native_desktop.dart';

typedef AccountRequest = Future<Object?> Function(Map<String, Object?> request);
typedef AccountData = Map<String, Object?>;

class AccountFailure implements Exception {
  const AccountFailure(this.code);
  final String code;
  String get message => switch (code) {
    'invalid_invite' => '邀请码无效或已过期。',
    'registration_closed' => '当前目录已关闭注册。',
    'email_taken' => '此邮箱已注册，请直接登录。',
    'unauthorized' => '邮箱或密码错误，请重试。',
    'invalid_request' => '请检查输入内容和目录服务版本。',
    'security_password_required' => '请在安全设置中重新设置设备 ID 安全密码，然后点击同步安全密码。',
    'bound_password_required' => '本机已绑定。旧版密码无法直接同步，请在安全设置中重新设置设备 ID 安全密码。',
    'already_bound' => '此设备已绑定账号，请刷新设备列表。',
    'quota_exceeded' => '设备配额已满，请先解绑其他设备或升级套餐。',
    'bound_sync_failed' => '本机已绑定，密码尚未上传。请在绑定卡片上重试同步。',
    'identity_changed' || 'invalid_proof' => '设备身份不匹配，请核对识别码和指纹。',
    'not_found' => '记录不存在或已过期，请刷新后重试。',
    'revision_conflict' => '云端密码已更新，请刷新后再试。',
    'vault_invalid' || 'missing_public_key' => '金库数据或加密公钥无效。',
    'rate_limited' => '请求过于频繁，请稍后重试。',
    'storage_unavailable' => '本机凭据库不可用，请检查系统密钥链。',
    'session_changed' => '目录或账号已切换，请重试。',
    'banned' => '账号已被平台封禁，已退出登录。',
    _ => '暂时无法连接账号服务，请检查目录地址、网络和代理。',
  };
}

class CloudDevice {
  CloudDevice(this.origin, this.userId, this.data);
  final String origin, userId;
  final AccountData data;
  String get id => data['device_id'] as String;
  String get alias => data['alias'] as String? ?? '';
  String get group => data['group_name'] as String? ?? '';
  String get fingerprint => data['fingerprint'] as String? ?? '';
  bool get revoked => data['revoked'] == true;
  bool get online => !revoked && data['online'] == true;
  bool get hasVault => !revoked && data['has_vault'] == true;
  AccountData get reference => {
    'device_id': id,
    'fingerprint': fingerprint,
    'expected_revision': data['revision'] ?? 0,
  };

  RecentDevice merge(RecentDevice? local) => RecentDevice(
    endpoint: '$id · $origin',
    origin: origin,
    address: id,
    port: 0,
    label: alias.isNotEmpty ? alias : local?.label ?? '',
    group: (group.isEmpty || group == '默认分组') && local?.group.isNotEmpty == true
        ? local!.group
        : group,
    hostName: _value('hostname', local?.hostName),
    hostOs: _value('os_family', local?.hostOs),
    connectedAt: local?.connectedAt,
    macAddress: local?.macAddress,
    // A cloud fingerprint is never a local trust decision.
    identity: local?.identity,
    remembered: local?.remembered ?? false,
  );

  String? _value(String key, String? fallback) {
    final value = data[key] as String?;
    return value == null || value.isEmpty ? fallback : value;
  }
}

class AccountController extends ChangeNotifier {
  AccountController(this._request, {this.notice});
  final AccountRequest _request;
  final ValueChanged<String>? notice;
  String? _origin;
  String? get origin => _origin;
  AccountData? _user;
  AccountData? get user => _user;
  String? get userId => _user?['id'] as String?;
  String get email => _user?['email'] as String? ?? '';
  String get name {
    final label = _user?['display_name'] as String? ?? '';
    return label.trim().isEmpty ? email : label;
  }

  String get plan => switch (_user?['plan_tier']) {
    'pro' => '专业版',
    'unlimited' => '无限版',
    'free' => '免费版',
    _ => '待同步',
  };
  bool get signedIn => userId != null;
  bool online = false;
  Map<String, CloudDevice> _devices = {};
  CloudDevice? device(String? origin, String id) =>
      origin == _origin ? _devices[id] : null;
  int _epoch = 0;
  int _snapshot = 0;
  // Changes received after a snapshot was requested win over its HTTP reply.
  Map<String, AccountData>? _presenceChanges;
  AccountData? _planChanges;
  int? _watch;
  bool _disposed = false;

  List<RecentDevice> merge(List<RecentDevice> local) {
    if (_devices.isEmpty) return local;
    final remaining = Map.of(_devices);
    final result = <RecentDevice>[];
    for (final d in local) {
      final cloud = device(d.origin, d.address);
      if (cloud == null) {
        result.add(d);
      } else if (remaining.remove(d.address) != null) {
        result.add(cloud.merge(d));
      }
    }
    return [...result, for (final d in remaining.values) d.merge(null)];
  }

  bool _active(int epoch) => !_disposed && epoch == _epoch;

  Future<Object?> _call(String operation, [AccountData data = const {}]) async {
    final epoch = _epoch;
    final server = _origin;
    if (_disposed || origin == null) {
      throw const AccountFailure('session_changed');
    }
    try {
      final value = await _request({
        'operation': 'account_$operation',
        'origin': origin,
        'user_id': ?userId,
        ...data,
      });
      if (!_active(epoch)) {
        if (operation == 'watch_start' &&
            value is Map &&
            value['subscription'] is int) {
          // A delayed start must not replace the next directory's subscription.
          await _stop(server, value['subscription'] as int);
        }
        throw const AccountFailure('session_changed');
      }
      return value;
    } on LocalSettingsIssue catch (e) {
      if (!_active(epoch)) throw const AccountFailure('session_changed');
      if (signedIn && (e.code == 'unauthorized' || e.code == 'banned')) {
        _reset();
        notifyListeners();
        notice?.call(
          e.code == 'banned'
              ? const AccountFailure('banned').message
              : '登录已失效，请重新登录。',
        );
      }
      throw AccountFailure(e.code);
    }
  }

  Future<void> _stop(String? server, int? id) async {
    if (server == null || id == null) return;
    try {
      await _request({
        'operation': 'account_watch_stop',
        'origin': server,
        'subscription': id,
      });
    } on StateError {
      /* Older native builds have no account operations. */
    }
  }

  void _reset() {
    _epoch++;
    _snapshot++;
    _presenceChanges = null;
    _planChanges = null;
    unawaited(_stop(_origin, _watch));
    _watch = null;
    _user = null;
    _devices = {};
    online = false;
  }

  Future<void> selectOrigin(String? value, {bool force = false}) async {
    final next = value == null ? null : normalizeDirectoryOrigin(value);
    if (_disposed || !force && _origin == next) return;
    _reset();
    _origin = next;
    notifyListeners();
    if (next == null) return;
    try {
      if (await _call('status') case {
        'user_id': final String id,
        'email': final String email,
      }) {
        _user = {'id': id, 'email': email};
        _start();
      }
    } on AccountFailure {
      /* Local workflows do not depend on an account. */
    }
  }

  Future<String> config() async {
    final data = await _call('config') as Map;
    return data['registration_mode'] as String? ?? 'closed';
  }

  Future<void> authenticate({
    required String email,
    required String password,
    String? name,
    String? invite,
  }) async {
    final data = await _call(name == null ? 'login' : 'register', {
      'email': email.trim(),
      'password': password,
      'display_name': ?name?.trim(),
      'invite_code': ?invite?.trim(),
    });
    _user = Map<String, Object?>.from(data as Map);
    _start();
  }

  void _start() {
    notifyListeners();
    unawaited(_listen(_epoch));
    unawaited(refresh());
  }

  Future<void> refresh() async {
    if (!signedIn) return;
    final request = ++_snapshot;
    final presence = _presenceChanges = <String, AccountData>{};
    final plan = _planChanges = <String, Object?>{};
    try {
      final data = await _call('refresh_snapshot') as Map;
      if (request != _snapshot) return;
      final profile = Map<String, Object?>.from(data['user'] as Map);
      if (profile['id'] != userId) return;
      _user = profile..addAll(plan);
      _devices = {
        for (final record in (data['devices'] as List).cast<Map>())
          record['device_id'] as String: CloudDevice(_origin!, userId!, {
            ...Map<String, Object?>.from(record),
            ...?presence[record['device_id']],
          }),
      };
      notifyListeners();
    } on AccountFailure {
      /* The stream retries after network recovery. */
    } finally {
      if (request == _snapshot) {
        _presenceChanges = null;
        _planChanges = null;
      }
    }
  }

  Future<void> _listen(int epoch) async {
    while (_active(epoch) && signedIn) {
      try {
        final start = await _call('watch_start') as Map;
        final id = start['subscription'] as int;
        _watch = id;
        while (_active(epoch)) {
          final event = await _call('watch_next', {'subscription': id}) as Map;
          switch (event['type']) {
            case 'connected':
              online = true;
              unawaited(refresh());
            case 'disconnected':
              online = false;
            case 'device_presence':
              final id = event['device_id'] as String;
              final change = {
                'online': event['online'],
                'last_seen_at': event['last_seen_at'],
              };
              _devices[id]?.data.addAll(change);
              _presenceChanges?[id] = change;
            case 'device_binding_changed':
              unawaited(refresh());
            case 'account_updated':
              if (event['status'] == 'banned') {
                _reset();
                notice?.call(const AccountFailure('banned').message);
              } else {
                final change = Map<String, Object?>.from(event)..remove('type');
                _user?.addAll(change);
                _planChanges?.addAll(change);
              }
          }
          if (!_disposed) notifyListeners();
        }
      } on AccountFailure {
        if (!_active(epoch)) return;
        online = false;
        notifyListeners();
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  Future<void> logout() async {
    await _call('logout');
    _reset();
    notifyListeners();
  }

  Future<void> _change(String operation, AccountData data) async {
    try {
      await _call(operation, data);
    } on AccountFailure catch (e) {
      if (e.code == 'bound_sync_failed' ||
          e.code == 'bound_password_required' ||
          e.code == 'revision_conflict' ||
          e.code == 'already_bound') {
        await refresh();
      }
      rethrow;
    }
    await refresh();
  }

  Future<void> bind(String id, {required bool sync, bool force = false}) =>
      _change('bind_current_host', {
        'device_id': id,
        'sync_unattended_password': sync,
        'force_transfer': force,
      });

  AccountData _ref(CloudDevice d) {
    if (d.origin != origin || d.userId != userId) {
      throw const AccountFailure('session_changed');
    }
    return d.reference;
  }

  Future<void> unbind(CloudDevice d) async => _change('unbind_device', _ref(d));
  Future<void> patch(CloudDevice d, String alias, String group) async =>
      _change('patch_device', {
        ..._ref(d),
        'alias': alias.trim(),
        'group_name': group.trim().isEmpty ? '默认分组' : group.trim(),
      });
  Future<void> syncHost(CloudDevice d) async => _change('sync_current_host', {
    ..._ref(d),
    'sync_unattended_password': true,
  });
  Future<int> resolve(CloudDevice d) async =>
      (await _call('resolve_device_secret', _ref(d)) as Map)['ticket'] as int;
  Future<void> updatePassword(CloudDevice d, String password) async =>
      _change('update_device_secret', {..._ref(d), 'password': password});

  Future<AccountData> lookup(String input) async {
    final raw = input.replaceAll(RegExp(r'[-\s]'), '').toUpperCase();
    if (!RegExp(r'^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{8}$').hasMatch(raw)) {
      throw const AccountFailure('invalid_request');
    }
    final result = await _call('flow_lookup', {
      'user_code': '${raw.substring(0, 4)}-${raw.substring(4)}',
    });
    return Map<String, Object?>.from(result as Map);
  }

  Future<void> approve(AccountData challenge) async {
    await _call('flow_approve', {
      'code_id': challenge['code_id'],
      'user_code': challenge['user_code'],
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _reset();
    super.dispose();
  }
}
