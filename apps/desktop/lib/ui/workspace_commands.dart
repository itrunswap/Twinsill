part of 'app_shell.dart';

extension _WorkspaceCommands on _AppShellState {
  KeyEventResult _commandKey(KeyEvent event) {
    if (!mounted ||
        event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.keyK) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if ((keyboard.isControlPressed || keyboard.isMetaPressed) &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed &&
        ModalRoute.isCurrentOf(context) == true) {
      unawaited(_showCommands());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _showCommands() async {
    if (_paletteOpen || !mounted) return;
    _paletteOpen = true;
    _updateDiscovery();
    if (!_history.hasPresence) unawaited(_history.refresh());
    final selected = await NdModal.show<NdCommand>(
      context,
      builder: (_) => ListenableBuilder(
        listenable: _devicesUpdates,
        builder: (_, _) => NdCommandPalette(
          commands: _commands(),
          direct: _connecting.value ? null : _directCommand,
        ),
      ),
    );
    if (!mounted) return;
    _paletteOpen = false;
    if (!_showsDevices) _history.cancelChecks();
    _updateDiscovery();
    selected?.run();
  }

  List<NdCommand> _commands() {
    final discovered = _discovery.devices;
    final seen = <SessionTarget>{};
    final devices = <NdCommand>[];
    if (!_connecting.value) {
      final recent = {
        for (final item in _history.devices) recentTarget(item): item,
      };
      for (final device in discovered) {
        seen.add(device.target);
        devices.add(
          _deviceCommand(recent[device.target] ?? device.asTarget(), '局域网在线'),
        );
      }
      for (final online in [true, false]) {
        for (final device in recent.values) {
          final active = _isOpen(device) || _devicePresence(device) == true;
          if (active == online && seen.add(recentTarget(device))) {
            devices.add(_deviceCommand(device, active ? '在线设备' : '近期设备'));
          }
        }
      }
    }
    return [
      ...devices,
      for (final destination in WorkspaceDestination.values)
        NdCommand(
          id: 'go-${destination.name}',
          label: destination == WorkspaceDestination.wall
              ? '打开屏幕墙'
              : '前往${destination.label}',
          glyph: destination.glyph,
          keywords: switch (destination) {
            WorkspaceDestination.wall => const ['前往屏幕墙', 'wall'],
            WorkspaceDestination.transfer => const [
              '文件传输',
              '传输',
              'transfer',
              'files',
            ],
            WorkspaceDestination.feedback => const [
              '问题反馈',
              'feedback',
              'diagnostics',
            ],
            _ => [destination.name],
          },
          run: () => _selectPage(destination),
        ),
      if (!_connecting.value)
        NdCommand(
          id: 'add-device',
          label: '连接新设备',
          glyph: NdGlyph.add,
          keywords: const ['添加设备', '设备 ID', '局域网 IP'],
          run: () => unawaited(_quickConnect()),
        ),
      if (_canChangeTheme)
        NdCommand(
          id: 'toggle-device-cover',
          label: '切换设备卡片封面风格',
          glyph: NdGlyph.palette,
          keywords: const ['柔光微景', '深邃石板', '外观', 'cover'],
          run: () => unawaited(
            _saveAppearance(
              _preferences.withValue(
                WorkspacePreferences.deviceCoverStyleKey,
                (_preferences.deviceCoverStyle == DeviceCoverStyle.soft
                        ? DeviceCoverStyle.slate
                        : DeviceCoverStyle.soft)
                    .name,
              ),
            ),
          ),
        ),
      if (_canToggleReceiver)
        NdCommand(
          id: 'toggle-receiver',
          label: _receiverEnabled ? '关闭本机被控' : '开启本机被控',
          glyph: NdGlyph.power,
          keywords: const ['共享', '入站', '远控', 'receiving'],
          run: () => unawaited(_toggleReceiver(!_receiverEnabled)),
        ),
    ];
  }

  NdCommand _deviceCommand(RecentDevice device, String status) {
    final display = DeviceDisplayInfo.resolve(_withMetadata(device));
    return NdCommand(
      id: recentTarget(device),
      label: display.title,
      glyph: deviceOsGlyph(display.os, lan: display.isLan),
      detail: display.subtitleCode ?? display.channel,
      keywords: [device.address, device.group, status, ?display.hostName],
      run: () => unawaited(
        _connect(recent: device, mode: DeviceConnectionMode.control),
      ),
    );
  }

  NdCommand? _directCommand(String query) {
    final validator = widget.validator;
    if (validator == null) return null;
    final id = query.replaceAll(RegExp(r'\s+'), '');
    final isId =
        RegExp(r'^\d{9}$').hasMatch(id) && validator.checkDeviceId(id) == null;
    final endpoint = LanTarget.fromInput(query, validator.defaultLanPort);
    if (!isId &&
        (!endpoint.address.contains('.') && !endpoint.address.contains(':') ||
            validator.checkLan(endpoint.address, endpoint.port) != null)) {
      return null;
    }
    final address = isId ? id : endpoint.address;
    final origin = isId ? _host?.directoryOrigin : null;
    final port = isId ? 0 : int.parse(endpoint.port);
    final target = sessionTarget(origin, address, port);
    return NdCommand(
      id: target,
      label: isId ? '连接设备 ID' : '局域网直连',
      glyph: NdGlyph.link,
      detail: isId ? formatDeviceId(id) : endpoint.endpoint,
      run: () => unawaited(
        _quickConnect(
          initial: isId ? AddDeviceEntry.id : AddDeviceEntry.lan,
          initialAddress: address,
          defaultPort: isId ? null : port,
        ),
      ),
    );
  }
}
