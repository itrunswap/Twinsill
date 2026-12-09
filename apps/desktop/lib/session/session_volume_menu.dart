import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/native_collaboration.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'cascading_menu.dart';
import 'session_display_controller.dart';

class SessionVolumeMenu extends StatefulWidget {
  const SessionVolumeMenu({
    super.key,
    required this.session,
    required this.onOpenChanged,
  });

  const SessionVolumeMenu.inline({super.key, required this.session})
    : onOpenChanged = null;

  final SessionDisplayController session;
  final ValueChanged<bool>? onOpenChanged;

  @override
  State<SessionVolumeMenu> createState() => _SessionVolumeMenuState();
}

class _SessionVolumeMenuState extends State<SessionVolumeMenu> {
  int? _draft;
  bool _saving = false;

  SessionDisplayController get _session => widget.session;
  bool get _available =>
      _session.displayAvailable &&
      _session.collaboration != null &&
      _session.allows(CollaborationCapability.audio);

  @override
  void didUpdateWidget(SessionVolumeMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      _draft = null;
      _saving = false;
    }
  }

  Future<void> _apply(int level) async {
    if (_saving || !_available) return;
    final session = _session;
    setState(() {
      _saving = true;
      _draft = level;
    });
    try {
      await session.setVolume(level);
    } on CollaborationIssue catch (error) {
      if (mounted) NdToastOverlay.show(context, error.message);
    } on PlatformException {
      if (mounted) NdToastOverlay.show(context, '无法调整远端音量。');
    } finally {
      if (mounted && _session == session) {
        setState(() {
          _saving = false;
          _draft = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final volume = _session.volume.clamp(0, 100);
    final value = (_draft ?? volume).clamp(0, 100);
    final editable = _available && !_saving;
    final onOpenChanged = widget.onOpenChanged;
    final slider = NdSlider(
      min: 0,
      max: 100,
      divisions: 20,
      value: value.toDouble(),
      padding: onOpenChanged == null ? EdgeInsets.zero : null,
      onChanged: editable ? (v) => setState(() => _draft = v.round()) : null,
      onChangeEnd: editable ? (v) => _apply(v.round()) : null,
      semanticFormatterCallback: (v) => '${v.round()}%',
    );
    final percentage = Text(
      '$value%',
      style: NdTextStyle.caption.merge(NdTextStyle.tnum),
    );
    if (onOpenChanged == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: NdSpace.sm,
            children: [
              Tooltip(
                message: '在主控端播放来自被控端的声音',
                child: NdButton(
                  variant: NdButtonVariant.ghost,
                  size: NdButtonSize.sm,
                  glyph: volume > 0 ? NdGlyph.audio : NdGlyph.mute,
                  onPressed: editable
                      ? () =>
                            _apply(volume > 0 ? 0 : _session.lastAudibleVolume)
                      : null,
                  child: Text(volume > 0 ? '已外放' : '已静音'),
                ),
              ),
              percentage,
            ],
          ),
          slider,
        ],
      );
    }
    return NdMenu(
      width: 208,
      onOpenChanged: (open) {
        if (!open && !_saving && _draft != null) setState(() => _draft = null);
        onOpenChanged(open);
      },
      anchor: (menu) => NdIconButton(
        tooltip: '音量与静音',
        glyph: volume == 0 ? NdGlyph.mute : NdGlyph.audio,
        size: NdButtonSize.sm,
        onPressed: _available ? menu.toggle : null,
      ),
      items: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            NdSpace.sm,
            NdSpace.sm,
            NdSpace.sm,
            0,
          ),
          child: Row(
            spacing: NdSpace.sm,
            children: [
              const Expanded(child: Text('远端音量', style: NdTextStyle.label)),
              percentage,
            ],
          ),
        ),
        slider,
        NdMenuItem(
          '静音',
          glyph: NdGlyph.mute,
          toggle: volume == 0,
          onPressed: editable
              ? () => _apply(volume == 0 ? _session.lastAudibleVolume : 0)
              : null,
        ),
      ],
    );
  }
}
