part of 'app_shell.dart';

extension _WorkspaceConnections on _AppShellState {
  Future<String?> _connectWallTargets(List<Map<String, Object?>> requests) =>
      _connectFromWindow(DeviceConnectionMode.wall, 0, requests);

  Future<String?> _connectDeckTarget(int tab, Map<String, Object?> request) =>
      _connectFromWindow(DeviceConnectionMode.control, tab, [request]);

  Future<String?> _quickConnectFromFileDeck(
    int tab,
    String address,
    int port,
    String? origin,
  ) => _connectFromWindow(DeviceConnectionMode.files, tab, [
    {'address': address, 'port': port, 'origin': origin, 'lan': port != 0},
  ]);

  Future<String?> _connectFromWindow(
    DeviceConnectionMode mode,
    int tab,
    List<Map<String, Object?>> requests,
  ) async {
    if (_connecting.value || _quickConnectOpen) return '正在连接其他设备，请稍后重试。';
    if (requests.isEmpty || requests.length > WallController.maxSessions) {
      return '请重新选择设备。';
    }
    final generation = _wallGeneration;
    final source = WindowConnection(
      tab: tab,
      savePasswords: () => _preferences.savePasswords,
      files: mode == DeviceConnectionMode.files,
      active: () =>
          mounted &&
          switch (mode) {
            DeviceConnectionMode.wall => generation == _wallGeneration,
            DeviceConnectionMode.files => _files.sessions.any(
              (s) => s.viewer == tab && s.inWindow,
            ),
            _ => _wall.sessions.any((s) => s.viewer == tab && s.inWindow),
          },
    );
    if (!source.active()) return '发起连接的窗口已关闭。';
    _connecting.value = true;
    try {
      await _history.load();
      final errors = <String>[];
      for (final request in requests) {
        if (!source.active()) break;
        source.error = null;
        final issue = await _connectWindowTarget(mode, source, request);
        if (issue != null) errors.add(issue);
      }
      if (errors.isEmpty) return null;
      return requests.length == 1
          ? errors.first
          : '${errors.length} 项需要处理。${errors.first}';
    } on StateError {
      return '无法完成连接，请稍后重试。';
    } finally {
      if (mounted) _connecting.value = false;
    }
  }

  Future<String?> _connectWindowTarget(
    DeviceConnectionMode mode,
    WindowConnection source,
    Map<String, Object?> request,
  ) async {
    final address = request['address'];
    final port = request['port'];
    final origin = request['origin'];
    final code = request['code'] ?? '';
    final group = request['group'];
    if (address is! String ||
        port is! int ||
        port < 0 ||
        port > 65535 ||
        origin is! String? ||
        request['remember'] is! bool? ||
        request['security'] is! bool? ||
        request['recent'] is! bool? ||
        code is! String ||
        code.isNotEmpty && !isSecurityPassword(code) ||
        group is! String? ||
        group != null &&
            (group.runes.length > 40 ||
                RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(group))) {
      return '请核对设备信息。';
    }
    final lan = port != 0;
    if (lan && origin != null ||
        request['lan'] != null && request['lan'] != lan) {
      return '请核对对方识别码、IP 或端口。';
    }
    final key = sessionTarget(
      origin ?? (lan ? null : _host?.directoryOrigin),
      address,
      port,
    );
    final recent = _history.devices
        .where((d) => recentTarget(d) == key)
        .firstOrNull;
    if (request['recent'] == true && recent == null) return '近期连接已变更，请重新选择。';
    if (origin != null && origin != _host?.directoryOrigin) {
      return '请先在设置中切换到此设备的连接服务。';
    }
    if (recent != null && _host?.isLocalDevice(recent) == true) {
      return '不能连接本机。';
    }
    if (!source.files &&
        (_externalWallTargets.containsKey(key) ||
            _wall.sessionFor(key) != null ||
            _joiningWall.containsKey(key))) {
      return _wall.sessionFor(key)?.inWindow == true ? '独立窗运行中' : '已在屏幕墙';
    }
    await _connectTarget(
      recent,
      (
        lan: lan,
        address: address,
        port: port.toString(),
        code: code,
        security: request['security'] == true,
        remember: request['remember'] as bool?,
      ),
      mode,
      true,
      source: source,
      group: group,
    );
    return source.error;
  }

  Future<void> _openInDeck(
    SessionWindowLaunch launch,
    WindowConnection source,
  ) async {
    final tracked = _wall.trackWindow(launch);
    if (tracked != null) {
      final opened = await SessionWindow.open(
        tracked.windowLaunch(workspace: _preferences),
        '邻窗 Twinsill · ${launch.label}',
        inDeck: source.tab,
      );
      if (opened) return;
      _wall.untrackWindow(tracked);
    }
    await widget.desktop?.preview.stop(launch.viewer);
    source.report('未能在当前窗口打开远控标签。');
  }

  Future<void> _saveConnectionGroup(
    SessionTarget target,
    String? group,
    ValueChanged<String> report,
  ) async {
    final name = group?.trim();
    final native = widget.desktop;
    if (name == null || name.isEmpty || native == null) return;
    // The first frame can arrive before the background recent INSERT.
    // Never send a group update until the corresponding row exists.
    for (var attempt = 0; attempt < 7 && mounted; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(milliseconds: 50 << (attempt - 1)));
      }
      if (!mounted) return;
      await _history.load();
      if (!mounted) return;
      final device = _history.devices
          .where((item) => recentTarget(item) == target)
          .firstOrNull;
      if (device != null) {
        try {
          await native.local({
            'operation': 'set_recent_group',
            'origin': device.origin,
            'target': device.origin == null ? device.endpoint : device.address,
            'name': name,
          });
          if (mounted) await _loadRecent();
          return;
        } on StateError {
          break;
        }
      }
    }
    if (mounted) report('设备已连接，分组保存失败。');
  }

  Future<void> _quickConnect({
    DeviceConnectionMode mode = DeviceConnectionMode.control,
    AddDeviceEntry initial = AddDeviceEntry.id,
    String initialAddress = '',
    int? defaultPort,
    int? forDeck,
  }) async {
    if (_connecting.value || _quickConnectOpen) return;
    _quickConnectOpen = true;
    try {
      final forWall = mode == DeviceConnectionMode.wall;
      if (forWall) unawaited(_history.refresh());
      final selected = await showAddDeviceFlow(
        context,
        destination: forWall
            ? AddDeviceDestination.wall
            : AddDeviceDestination.devices,
        initial: initial,
        initialAddress: initialAddress,
        defaultPort: defaultPort,
        validator: widget.validator,
        allowRememberPassword: _preferences.savePasswords,
        choices: _wallConnectDevices,
        changes: _devicesUpdates,
      );
      if (!mounted) return;
      if (selected == null) {
        if (forDeck != null) await SessionWindow.focus(forDeck);
        return;
      }
      if (selected.input case final input?) {
        await _connect(input: input, group: selected.group, mode: mode);
      }
      for (final device in selected.recent) {
        if (!mounted) return;
        await _connect(recent: device, group: selected.group, mode: mode);
      }
    } finally {
      _quickConnectOpen = false;
    }
  }
}
