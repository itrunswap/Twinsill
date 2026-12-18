import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../assist/assist_page.dart';
import '../devices/device_history.dart';
import '../devices/device_identity.dart';
import '../lan/connection_password.dart';
import '../lan/native_desktop.dart';
import '../ui/anchored_popover.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'connection_attempt.dart';
import 'desktop_settings.dart';
import 'password_policy.dart';
import 'target_validator.dart';
import 'window_connection.dart';

export 'connection_attempt.dart';

part 'add_device_dialog.dart';
part 'recent_device_picker_dialog.dart';

enum AddDeviceEntry { id, lan, recent }

enum AddDeviceDestination { devices, wall, session, files }

final class AddDeviceSelection {
  const AddDeviceSelection.input(AssistTarget this.input, {this.group})
    : recent = const [];
  AddDeviceSelection.recent(List<RecentDevice> devices, {this.group})
    : input = null,
      recent = List.unmodifiable(devices);

  final AssistTarget? input;
  final List<RecentDevice> recent;
  final String? group;

  bool overlaps(Iterable<SessionTarget> targets) {
    if (recent.any((device) => targets.contains(recentTarget(device)))) {
      return true;
    }
    final address = input;
    if (address == null) return false;
    if (address.lan) {
      return targets.contains(
        sessionTarget(null, address.address, int.parse(address.port)),
      );
    }
    // The home window resolves the current ID service. A child cannot
    // assume that equal IDs at two different services are the same host.
    return false;
  }

  // Pass only the lookup key for saved devices. The home engine resolves
  // credentials and permissions against its current settings.
  List<Map<String, Object?>> toRequests() => [
    if (input case final target?)
      {
        'lan': target.lan,
        'address': target.address,
        'port': int.parse(target.port),
        'code': target.code,
        'remember': target.remember,
        if (group != null) 'group': group,
      },
    for (final device in recent)
      {
        'recent': true,
        'origin': device.origin,
        'address': device.address,
        'port': device.port,
        if (group != null) 'group': group,
      },
  ];
}

final class RecentDeviceChoice {
  const RecentDeviceChoice({
    required this.device,
    this.online,
    this.disabledReason,
    this.inDeck = false,
  });

  final RecentDevice device;
  final bool? online;
  final String? disabledReason;
  final bool inDeck;
}

List<RecentDeviceChoice> recentDeviceChoices(
  DeviceHistory history, {
  required Set<SessionTarget> opened,
  String disabledReason = '标签已开',
  Set<SessionTarget> deck = const {},
}) {
  final seen = <SessionTarget>{};
  return [
    for (final device in history.devices)
      if (seen.add(recentTarget(device)))
        RecentDeviceChoice(
          device: device,
          inDeck: deck.contains(recentTarget(device)),
          disabledReason: opened.contains(recentTarget(device))
              ? disabledReason
              : null,
          online: opened.contains(recentTarget(device))
              ? true
              : switch (history.presence(device)) {
                  '上次查询在线' => true,
                  '上次查询离线' => false,
                  _ => null,
                },
        ),
  ];
}

/// Keep both forms on one route so switching never restores focus to a
/// remote canvas in between. Keep form state across preference broadcasts.
Future<AddDeviceSelection?> showAddDeviceFlow(
  BuildContext context, {
  ConnectionAttempt? attempt,
  required AddDeviceDestination destination,
  required TargetValidator? validator,
  AddDeviceEntry initial = AddDeviceEntry.id,
  bool allowRememberPassword = true,
  WindowPasswordPolicy? passwordPolicy,
  List<RecentDeviceChoice> Function()? choices,
  Listenable? changes,
  String initialAddress = '',
  int? defaultPort,
}) {
  final wall = destination == AddDeviceDestination.wall;
  final files = destination == AddDeviceDestination.files;
  final standalone = destination == AddDeviceDestination.devices;
  var entry = standalone && initial == AddDeviceEntry.recent
      ? AddDeviceEntry.id
      : initial;
  var prefill = initialAddress;
  return (attempt ?? ConnectionAttempt()).show<AddDeviceSelection>(
    context,
    builder: (_) => StatefulBuilder(
      builder: (context, update) {
        if (entry == AddDeviceEntry.recent) {
          Widget picker() => RecentDevicePickerDialog(
            title: wall
                ? '从近期连接添加'
                : files
                ? '从近期设备新建文件标签'
                : '从近期设备新建标签',
            submitLabelBuilder: (count) => wall
                ? count > 0
                      ? '加入屏幕墙 ($count)'
                      : '加入屏幕墙'
                : files
                ? '打开文件标签'
                : '打开远控标签',
            choices: choices?.call() ?? const [],
            multiSelect: wall,
            showGroup: wall,
            onSwitchToAddress: () => update(() {
              entry = AddDeviceEntry.id;
              prefill = '';
            }),
          );
          return changes == null
              ? picker()
              : ListenableBuilder(
                  listenable: changes,
                  builder: (_, _) => picker(),
                );
        }
        Widget form(bool enabled) => AddDeviceDialog(
          title: switch (destination) {
            AddDeviceDestination.devices => '添加设备',
            AddDeviceDestination.wall => '添加设备到屏幕墙',
            AddDeviceDestination.session => '连接新设备',
            AddDeviceDestination.files => '连接新设备（文件传输）',
          },
          submitLabel: switch (destination) {
            AddDeviceDestination.devices => '添加并连接',
            AddDeviceDestination.wall => '添加并加入屏幕墙',
            AddDeviceDestination.session => '连接并新建标签',
            AddDeviceDestination.files => '打开文件标签',
          },
          initialLan: entry == AddDeviceEntry.lan,
          initialAddress: prefill,
          defaultPort: defaultPort ?? validator?.defaultLanPort ?? 53980,
          validator: validator,
          requestPassword: !files,
          allowRememberPassword: allowRememberPassword && enabled,
          showGroup: wall || standalone,
          onSwitchToRecent: standalone
              ? null
              : () => update(() => entry = AddDeviceEntry.recent),
        );
        return passwordPolicy == null
            ? form(true)
            : ValueListenableBuilder<bool>(
                valueListenable: passwordPolicy,
                builder: (_, enabled, _) => form(enabled),
              );
      },
    ),
  );
}

/// Load the local list first. Directory queries can finish while the picker
/// is open and must never delay opening the address form.
Future<void> loadDeviceChoices(DeviceHistory history) async {
  await history.load();
  unawaited(history.refresh(reload: false));
}

Future<List<Map<String, Object?>>?> prepareDeviceRequests(
  BuildContext context,
  AddDeviceSelection selection, {
  ConnectionAttempt? attempt,
  bool allowRemember = true,
  WindowPasswordPolicy? passwordPolicy,
  bool Function(SessionTarget)? alreadyConnected,
}) async {
  bool canRemember() => allowRemember && (passwordPolicy?.value ?? true);
  await passwordPolicy?.refresh();
  if (!context.mounted || attempt?.active == false) return null;
  final requests = selection.toRequests();
  for (final (index, device) in selection.recent.indexed) {
    if (alreadyConnected?.call(recentTarget(device)) == true) {
      requests[index]['reuseOnly'] = true;
      continue;
    }
    if (device.remembered && canRemember()) continue;
    if (!context.mounted || attempt?.active == false) return null;
    final credential = await askConnectionPassword(
      context,
      attempt: attempt,
      target: DeviceDisplayInfo.resolve(device).title,
      saved: false,
      offersCollaboration: false,
      allowRemember: allowRemember,
      passwordPolicy: passwordPolicy,
    );
    if (credential == null) return null;
    requests[index].addAll({
      'code': credential.code,
      'remember': credential.remember,
    });
  }
  if (!canRemember()) {
    for (final request in requests) {
      if (request.containsKey('remember')) request['remember'] = false;
    }
  }
  return requests;
}

class AddDeviceDropdown extends StatelessWidget {
  const AddDeviceDropdown({
    super.key,
    required this.onSelected,
    this.disabled = false,
    this.compact = false,
  });

  final ValueChanged<AddDeviceEntry> onSelected;
  final bool disabled, compact;

  @override
  Widget build(BuildContext context) => AnchoredPopover(
    width: 192,
    padding: const EdgeInsets.all(NdSpace.xs),
    anchor: (_, menu) {
      void toggle() => menu.isOpen ? menu.close() : menu.open();
      return compact
          ? NdIconButton(
              glyph: NdGlyph.add,
              tooltip: '添加设备',
              variant: NdButtonVariant.accent,
              onPressed: disabled ? null : toggle,
            )
          : NdButton(
              variant: NdButtonVariant.accent,
              glyph: NdGlyph.add,
              trailing: const NdIcon(NdGlyph.chevronDown, size: 14),
              onPressed: disabled ? null : toggle,
              child: const Text('添加设备'),
            );
    },
    panel: (context, menu) {
      Widget option(AddDeviceEntry entry, NdGlyph glyph, String label) =>
          NdButton(
            variant: NdButtonVariant.ghost,
            glyph: glyph,
            expand: true,
            alignment: Alignment.centerLeft,
            onPressed: disabled
                ? null
                : () {
                    menu.close();
                    onSelected(entry);
                  },
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          );
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          option(AddDeviceEntry.id, NdGlyph.desktop, '通过设备 ID 添加'),
          option(AddDeviceEntry.lan, NdGlyph.lan, '通过局域网 IP 添加'),
          Divider(height: NdSpace.sm, color: context.nd.border),
          option(AddDeviceEntry.recent, NdGlyph.list, '从近期连接添加'),
        ],
      );
    },
  );
}

class _Actions extends StatelessWidget {
  const _Actions(this.submitLabel, this.submit, this.link, this.onSwitch);

  final String submitLabel, link;
  final VoidCallback? submit, onSwitch;

  @override
  Widget build(BuildContext context) => Row(
    spacing: NdSpace.sm,
    children: [
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: onSwitch == null
              ? null
              : NdButton(
                  size: NdButtonSize.sm,
                  variant: NdButtonVariant.ghost,
                  padding: EdgeInsets.zero,
                  onPressed: onSwitch,
                  child: Text(
                    link,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: context.nd.accentText),
                  ),
                ),
        ),
      ),
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: submit,
        child: Text(submitLabel),
      ),
    ],
  );
}

class _GroupInput extends StatelessWidget {
  const _GroupInput(this.controller, this.submit);

  final TextEditingController controller;
  final VoidCallback submit;

  @override
  Widget build(BuildContext context) => NdInput(
    controller: controller,
    label: '分组',
    hint: '分组名称（可选）',
    height: 36,
    inputFormatters: [
      FilteringTextInputFormatter.deny(RegExp(r'[\x00-\x1f\x7f-\x9f]')),
      LengthLimitingTextInputFormatter(40),
      TextInputFormatter.withFunction(
        (old, next) => next.text.runes.length <= 40 ? next : old,
      ),
    ],
    onSubmitted: (_) => submit(),
  );
}

String? _groupName(TextEditingController group) {
  final name = group.text.trim();
  return name.isEmpty ? null : name;
}
