import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../connection/video_quality.dart';
import '../lan/native_collaboration.dart';
import '../lan/remote_surface.dart';
import '../lan/session_window.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'cascading_menu.dart';
import 'session_display_controller.dart';
import 'session_display_modes.dart';

typedef SessionDisplayLayout = Widget Function(
  BuildContext context,
  List<Widget> actions,
  Widget floatingBranch,
);

class SessionDisplayMenu extends StatefulWidget {
  const SessionDisplayMenu({
    super.key,
    required this.session,
    required this.modes,
    required this.onOpenChanged,
    required this.layout,
  });
  final SessionDisplayController session;
  final SessionDisplayModes modes;

  final ValueChanged<bool> onOpenChanged;
  final SessionDisplayLayout layout;

  @override
  State<SessionDisplayMenu> createState() => _SessionDisplayMenuState();
}

class _SessionDisplayMenuState extends State<SessionDisplayMenu> {
  final _settings = <String, Object?>{};
  bool _saving = false;
  int? _pendingSharpness;
  bool? _stillSupported;
  int _revision = 0;
  SessionDisplayController get session => widget.session;
  SessionDisplayModes get modes => widget.modes;

  Future<void> _refresh() async {
    final media = session.collaboration?.inspect(session.viewer)['session'];
    final active = switch (media) {
      {'media': {'still_rgb': final bool enabled}} => enabled,
      _ => null,
    };
    if (_stillSupported != active) setState(() => _stillSupported = active);
    if (_saving) return;
    final revision = ++_revision;
    final prefs = await SessionWindow.displayPreferences();
    if (mounted && prefs != null && revision == _revision) {
      setState(() => _settings.addAll(prefs));
    }
  }

  Object _value(DisplayPreference setting) =>
      _settings[setting.key] ??
      setting.read(
        session.preferences,
        session.launch.settings.softwareEncoding,
      );

  Future<void> _save<T extends Object>(
    DisplayPreference setting,
    T value,
    T previous,
    bool Function(T) apply,
  ) async {
    if (_saving || !setting.accepts(value)) return;
    ++_revision;
    final notice = NdToastOverlay.notifier(context);
    final target = session;
    final viewer = target.viewer;
    setState(() {
      _saving = true;
      _pendingSharpness = setting == DisplayPreference.sharpness
          ? value as int
          : null;
    });
    final applied = apply(value);
    Map<String, Object?>? saved;
    try {
      saved = await SessionWindow.displayPreferences(setting.key, value);
    } finally {
      if (saved == null &&
          applied &&
          target.displayAvailable &&
          target.viewer == viewer) {
        apply(previous);
      }
      if (mounted) {
        setState(() {
          if (saved case final prefs?) _settings.addAll(prefs);
          _pendingSharpness = null;
          _saving = false;
        });
      }
    }
    if (saved != null && !applied) {
      notice('偏好已保存，当前会话未能应用${setting.label}。');
    }
    if (saved == null) {
      notice('显示偏好未保存，请稍后重试。');
    }
  }

  Future<void> _quality(VideoQuality change) async {
    if (session.changingQuality ||
        !session.displayAvailable ||
        session.collaboration == null) {
      return;
    }
    final notice = NdToastOverlay.notifier(context);
    try {
      final applied = await session.changeQuality(change);
      if (!change.accepts(applied)) {
        notice(
          change.fps > applied.fps && applied.fps > 0
              ? '被控端本次最多支持 ${applied.fps} FPS，已保留目标帧率。'
              : '被控端仅支持部分设置，请查看会话详情。',
        );
      }
    } on CollaborationIssue catch (error) {
      notice('被控端未确认画质。${error.message}');
    }
  }

  Future<void> _setRendering(bool enabled) async {
    if (_saving) return;
    final target = session;
    final viewer = target.viewer;
    final notice = NdToastOverlay.notifier(context);
    final setting = DisplayPreference.acceleratedRendering;
    setState(() => _saving = true);
    try {
      if (!await target.setRenderingAcceleration(enabled)) {
        notice('本机当前无法切换 GPU 渲染。');
        return;
      }
      final saved = await SessionWindow.displayPreferences(
        setting.key,
        enabled,
      );
      if (saved == null) {
        if (target.viewer == viewer) {
          await target.setRenderingAcceleration(!enabled);
        }
        notice('显示偏好未保存，请稍后重试。');
      } else if (mounted) {
        _settings.addAll(saved);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _qualitySwitch(
    String label,
    bool confirmed,
    String hint,
    VideoQuality change, {
    bool enabled = true,
  }) => AbsorbPointer(
    // Keep keyboard focus while awaiting the ACK. _quality gates repeated
    // activation from the keyboard as well.
    absorbing: session.changingQuality,
    child: NdMenuItem(
      label,
      hint: hint,
      toggle: confirmed,
      onPressed:
          enabled && session.displayAvailable && session.collaboration != null
          ? () => _quality(change)
          : null,
    ),
  );

  Future<void> _applyMode(PhysicalDisplayMode choice) async {
    final state = modes;
    final notice = NdToastOverlay.notifier(context);
    await state.apply(choice);
    if (state.issue case final message?) {
      notice(message);
    }
  }

  List<Widget> _resolution(Size monitor) {
    if (!modes.supported) {
      return [
        NdMenuInfo(
          session.allows(CollaborationCapability.display)
              ? '当前显示器不可更改分辨率'
              : '未授予物理分辨率权限',
        ),
      ];
    }
    final active = modes.preview?.mode ?? modes.current;
    final canApply = !modes.busy && modes.preview == null;
    Widget choice(String name, PhysicalDisplayMode? mode) => NdMenuItem(
      name,
      selected: mode != null && mode == active,
      onPressed: canApply && mode != null ? () => _applyMode(mode) : null,
    );
    final follow = modes.original;
    final nearest = modes.nearest(monitor);
    return [
      choice(
        '自适应当前显示器分辨率 (${monitor.width.round()}×${monitor.height.round()})',
        nearest,
      ),
      choice(
        '跟随被控分辨率${follow == null ? '' : ' (${follow.width}×${follow.height})'}',
        follow,
      ),
      menuDivider,
      for (final mode in modes.distinctSizes) choice(mode.sizeLabel, mode),
      if (modes.busy) const NdMenuInfo('正在读取显示模式…'),
      if (modes.issue case final error?)
        NdMenuItem(error, onPressed: () => modes.load()),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final confirmed = session.effectiveQuality;
    final preferred = session.preferredQuality;
    final quality = confirmed ?? preferred;
    final fixedFps = confirmed?.fixedFps ?? false;
    final lowLatency = confirmed?.lowLatency ?? false;
    final canSend =
        session.displayAvailable &&
        !session.changingQuality &&
        session.collaboration != null;
    // Keep edits on the requested profile. A temporarily capped ACK from
    // this display must not overwrite a device's saved profile or auto FPS.
    final resolvedPreset = SessionQualityPreset.of(preferred);
    final hasMonitors = session.info.displays.length > 1;
    final available = session.displayAvailable;
    final monitor = View.of(context).display.size;
    final sharpness =
        _pendingSharpness ?? _value(DisplayPreference.sharpness) as int;
    final accelerated = const {
      'gpu_upload',
      'gpu_native',
    }.contains(session.info.renderBackend);
    final bandwidth = quality.maxMbps;
    final stillStatus = lowLatency
        ? '极速刷新已暂停'
        : session.info.chroma444
        ? '真彩 4:4:4 期间暂停'
        : _stillSupported == false
        ? '对端未启用'
        : _stillSupported == null
        ? '等待统计'
        : quality.profile == VideoProfile.smooth || (bandwidth ?? 4) < 4
        ? '当前画质已关闭'
        : '自动';
    final fps = preferred.fps;
    // A Mac's automatic 60 FPS target leaves 120 FPS available for opt-in.
    final mac = session.info.remoteOs == 'macOS';
    final negotiated = preferred.confirmedLimit(confirmed);
    final cap = mac ? (fps == 0 ? 120 : negotiated ?? 120) : negotiated;
    final rates = VideoQuality.frameRateOptions(fps, limit: cap);
    final decoded = session.ready ? session.info.decodeFps : null;
    final manual = preferred.manualBandwidth;
    final selectedBandwidth = preferred.maxMbps;
    final bandwidthLabel = selectedBandwidth == null
        ? '按画质自动'
        : '$selectedBandwidth Mbps${manual ? '（手动）' : ''}';
    final reset = resolvedPreset ?? SessionQualityPreset.automatic;
    final qualityItems = <Widget>[
      NdSubmenu(
        '画质调整',
        [
          for (final p in SessionQualityPreset.values)
            NdMenuItem(
              p.label,
              selected: resolvedPreset == p,
              onPressed: canSend
                  ? () => _quality(preferred.selectPreset(p))
                  : null,
            ),
          if (resolvedPreset == null ||
              manual ||
              preferred.resolution != reset.resolution) ...[
            menuDivider,
            NdMenuInfo('${preferred.resolution.label} · $bandwidthLabel'),
            NdMenuItem(
              reset == SessionQualityPreset.automatic
                  ? '恢复自动'
                  : '恢复${reset.label}默认值',
              onPressed: canSend
                  ? () => _quality(preferred.selectPreset(reset))
                  : null,
            ),
          ],
        ],
        glyph: NdGlyph.adjustments,
        value: preferred.presetLabel,
        width: 168,
      ),
      NdSubmenu(
        '画面帧率',
        [
          for (final item in rates.entries)
            NdMenuItem(
              item.value,
              selected: fps == item.key,
              onPressed: canSend && (cap == null || item.key <= cap)
                  ? () => _quality(preferred.withCaps(fps: item.key))
                  : null,
            ),
          if (mac && fps == 0 && negotiated != null)
            NdMenuInfo('自动模式目标 $negotiated FPS')
          else if (negotiated != null)
            NdMenuInfo('被控端当前上限 $negotiated FPS'),
          if (decoded != null && decoded.isFinite && decoded >= 0)
            NdMenuInfo('当前解码约 ${decoded.round()} FPS'),
        ],
        glyph: NdGlyph.refresh,
        value: VideoQuality.frameRateLabel(fps),
        width: 168,
      ),
    ];
    final sizeItems = <Widget>[
      NdSubmenu(
        '屏幕分辨率',
        _resolution(monitor),
        glyph: NdGlyph.desktop,
        width: 300,
        onOpen: () => unawaited(modes.load()),
      ),
      NdSubmenu(
        '画面窗口适配',
        [
          for (final mode in const [SurfaceScale.original, SurfaceScale.fit])
            NdMenuItem(
              mode.label,
              selected: session.scale == mode && session.zoomPercent == null,
              onPressed: available ? () => session.setScale(mode) : null,
            ),
        ],
        glyph: NdGlyph.fitScreen,
        width: 192,
        value: session.zoomPercent != null
            ? '${session.zoomPercent}%'
            : session.scale.label,
      ),
    ];
    final advancedItems = <Widget>[
      menuDivider,
      if (session.info.chroma444Available)
        _qualitySwitch(
          '真彩 4:4:4',
          quality.wantsChroma444,
          session.info.chroma444 ? 'HEVC 4:4:4 · BT.709 全色域' : '当前画面使用 4:2:0',
          preferred.withCaps(chroma444: !quality.wantsChroma444),
        )
      else
        const NdMenuInfo('真彩 4:4:4 · 当前连接使用兼容色度'),
      _qualitySwitch(
        '极速刷新模式',
        lowLatency,
        '暂停静止画面的无损补传，优先传送实时视频',
        preferred.withCaps(lowLatency: !lowLatency),
      ),
      if (hasMonitors)
        NdMenuItem(
          '多屏幕显示',
          toggle: session.quickDisplays,
          hint: '在此菜单快速选择被控显示器',
          onPressed: available
              ? () => session.setQuickDisplays(!session.quickDisplays)
              : null,
        ),
      if (hasMonitors && session.quickDisplays)
        NdSubmenu('切换显示器', [
          for (final display in session.info.displays)
            NdMenuItem(
              display.label,
              selected: session.info.selected == display.id,
              onPressed:
                  available &&
                      !session.switchingDisplay &&
                      !modes.busy &&
                      modes.preview == null
                  ? () => session.selectDisplay(display.id)
                  : null,
            ),
        ]),
      menuDivider,
      NdSubmenu(
        '高级设置',
        [
          _qualitySwitch(
            '固定帧率',
            fixedFps,
            fps == 0 ? '选择具体帧率后可开启' : '远端画面静止时也按目标帧率提交',
            preferred.withCaps(fixedFps: !fixedFps),
            enabled: fps != 0,
          ),
          if ((defaultTargetPlatform == TargetPlatform.windows ||
                  defaultTargetPlatform == TargetPlatform.macOS) &&
              session.info.renderBackend != null)
            NdMenuItem(
              '渲染加速',
              toggle: accelerated,
              hint: '本机 GPU 负责色彩转换、锐化和缩放。',
              onPressed: available && !_saving
                  ? () => _setRendering(!accelerated)
                  : null,
            ),
          NdMenuInfo('静帧无损 · $stillStatus', hint: '静止时补回原始 RGB 像素，活动时使用实时视频。'),
          menuDivider,
          _Sharpness(
            value: sharpness,
            saving: _saving,
            onSave: (v) => _save(
              DisplayPreference.sharpness,
              v,
              _value(DisplayPreference.sharpness) as int,
              session.setSharpness,
            ),
          ),
          NdSubmenu(
            '带宽限制',
            [
              NdMenuItem(
                '按画质自动',
                selected: !manual,
                hint: '清除手动上限，恢复画质默认带宽',
                onPressed: canSend
                    ? () =>
                          _quality(preferred.withMaxMbps(resolvedPreset?.mbps))
                    : null,
              ),
              for (final b in <int>{
                ...VideoQuality.bandwidthLimits,
                if (manual && selectedBandwidth != null) selectedBandwidth,
              }.toList()..sort())
                NdMenuItem(
                  '$b Mbps',
                  selected: manual && selectedBandwidth == b,
                  onPressed: canSend
                      ? () => _quality(preferred.withMaxMbps(b))
                      : null,
                ),
            ],
            value: bandwidthLabel,
            width: 168,
          ),
          if (defaultTargetPlatform == TargetPlatform.macOS)
            NdMenuItem(
              '提亮暗部',
              toggle: session.liftShadows,
              onPressed: available
                  ? () => session.setLiftShadows(!session.liftShadows)
                  : null,
            ),
          NdMenuItem(
            DisplayPreference.scaleCursor.label,
            toggle: session.scaleCursor,
            onPressed: available && !_saving
                ? () => _save(
                    DisplayPreference.scaleCursor,
                    !session.scaleCursor,
                    session.scaleCursor,
                    session.setScaleCursor,
                  )
                : null,
          ),
        ],
        glyph: NdGlyph.settings,
        width: 280,
      ),
    ];
    void visibility(bool open) {
      widget.onOpenChanged(open);
      if (open) unawaited(_refresh());
    }

    final items = [...qualityItems, ...sizeItems, ...advancedItems];
    return widget.layout(
      context,
      [
        NdMenu(
          items: items,
          onOpenChanged: visibility,
          anchor: (menu) => Tooltip(
            message: '画质与帧率',
            child: SizedBox(
              key: const ValueKey('session-display-trigger'),
              width: 92,
              child: NdButton(
                onPressed: available ? menu.toggle : null,
                glyph: NdGlyph.adjustments,
                size: NdButtonSize.sm,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                trailing: const NdIcon(NdGlyph.chevronDown, size: 16),
                child: const Text('显示'),
              ),
            ),
          ),
        ),
      ],
      NdSubmenu(
        '显示',
        items,
        width: 272,
        glyph: NdGlyph.desktop,
        onOpen: _refresh,
      ),
    );
  }
}

class _Sharpness extends StatefulWidget {
  const _Sharpness({
    required this.value,
    required this.saving,
    required this.onSave,
  });
  final int value;
  final bool saving;
  final Future<void> Function(int) onSave;
  @override
  State<_Sharpness> createState() => _SharpnessState();
}

class _SharpnessState extends State<_Sharpness> {
  int? _draft;

  @override
  void didUpdateWidget(covariant _Sharpness oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value && _draft == widget.value) {
      _draft = null;
    }
  }

  Future<void> _commit(double next) async {
    if (widget.saving) return;
    final value = next.round();
    if (_draft != value) setState(() => _draft = value);
    try {
      await widget.onSave(value);
    } finally {
      // A rejected or unchanged value may never reach didUpdateWidget.
      if (mounted && _draft != null) setState(() => _draft = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final value = _draft ?? widget.value;
    final p = context.nd;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        NdSpace.md,
        NdSpace.sm,
        NdSpace.md,
        NdSpace.sm,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text('锐化强度', style: NdTextStyle.label)),
              Text(
                '$value%',
                style: NdTextStyle.label
                    .merge(NdTextStyle.tnum)
                    .copyWith(color: p.accentText),
              ),
            ],
          ),
          AbsorbPointer(
            absorbing: widget.saving,
            child: NdSlider(
              padding: const EdgeInsets.symmetric(vertical: NdSpace.md),
              min: 0,
              value: value.toDouble(),
              max: 300,
              divisions: 30,
              semanticFormatterCallback: (v) => '${v.round()}%',
              onChanged: (v) {
                if (!widget.saving) setState(() => _draft = v.round());
              },
              onChangeEnd: _commit,
            ),
          ),
          Text(
            '100% 保留原始边缘',
            style: NdTextStyle.caption.copyWith(color: p.textSecondary),
          ),
        ],
      ),
    );
  }
}
