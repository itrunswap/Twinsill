import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/video_quality.dart';
import '../lan/media_diagnostics.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/remote_surface.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'session_display_controller.dart';

class SessionDiagnosticsCard extends StatefulWidget {
  const SessionDiagnosticsCard({
    super.key,
    required this.session,
    required this.onPinnedChanged,
    required this.onDrag,
    required this.onClose,
  });

  static const width = 340.0;
  final SessionDisplayController? session;
  final ValueChanged<bool> onPinnedChanged;
  final ValueChanged<Offset> onDrag;
  final VoidCallback onClose;

  @override
  State<SessionDiagnosticsCard> createState() => _SessionDiagnosticsCardState();
}

class _SessionDiagnosticsCardState extends State<SessionDiagnosticsCard> {
  Timer? _timer;
  bool _expanded = false, _pinned = false;
  Object? _remoteRequest;
  late DateTime _now;
  DesktopInfo _info = const DesktopInfo();
  (int, int)? _source;
  Map<String, Object?> _local = const {}, _remote = const {};

  @override
  void initState() {
    super.initState();
    _sample();
    unawaited(_readRemote());
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      setState(_sample);
      if (timer.tick.isEven) unawaited(_readRemote());
    });
  }

  @override
  void didUpdateWidget(SessionDiagnosticsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final session = widget.session;
    if (oldWidget.session != session || _source?.$1 != session?.viewer) {
      _remote = const {};
      _remoteRequest = null;
      _sample();
      unawaited(_readRemote());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _sample() {
    final session = widget.session;
    _now = DateTime.now();
    if (session == null) {
      _source = null;
      _info = const DesktopInfo();
      _local = _remote = const {};
      return;
    }
    final source = (session.viewer, session.info.generation);
    if (_source != source || !session.ready) _remote = const {};
    _source = source;
    _info = session.ready ? session.info : const DesktopInfo();
    _local = session.displayAvailable
        ? session.collaboration?.inspect(session.viewer) ?? const {}
        : const {};
  }

  Future<void> _readRemote() async {
    final session = widget.session;
    if (session == null) return;
    final native = session.collaboration;
    if (native == null || !session.displayAvailable || _remoteRequest != null) {
      return;
    }
    final viewer = session.viewer, generation = session.info.generation;
    final request = _remoteRequest = Object();
    try {
      final reply = await native.remote(viewer, 'diagnostics');
      if (mounted &&
          identical(_remoteRequest, request) &&
          widget.session == session &&
          session.displayAvailable &&
          session.viewer == viewer &&
          session.info.generation == generation) {
        setState(() => _remote = _map(reply['ok']));
      }
    } on CollaborationIssue {
      // Local readings remain available while the remote request is unavailable.
    } finally {
      if (identical(_remoteRequest, request)) _remoteRequest = null;
    }
  }

  Future<void> _copy() async {
    // The same native snapshot includes unrelated file tasks and local paths.
    final fields = {
      'local': {
        for (final field in const [
          'session',
          'system',
          'transport_engine',
          'native_fallback_reason',
          'native_diagnostic',
          'render_backend',
          'decoded_frame',
          'volume',
        ])
          if (_local.containsKey(field)) field: _local[field],
      },
      'remote': _remote,
      if (widget.session?.measurements.latest case final geometry?)
        'surface': {
          'frame': _sizeFields(geometry.frame),
          'viewport': _sizeFields(geometry.viewport),
          'drawn': _sizeFields(geometry.drawn),
          'device_pixel_ratio': geometry.dpr,
          'scale': geometry.scale,
          'filter': geometry.filter.name,
        },
    };
    final notice = NdToastOverlay.notifier(context);
    try {
      await Clipboard.setData(
        ClipboardData(text: const JsonEncoder.withIndent('  ').convert(fields)),
      );
      notice('已复制完整诊断。');
    } on PlatformException {
      notice('系统无法访问剪贴板。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final session = widget.session;
    final info = _map(_local['session']);
    final received = _map(info['media']);
    final ice = _map(received['ice']);
    final engine = mediaTransportEngine(
      received,
      _info.transportEngine ?? _local['transport_engine'],
    );
    final route =
        _info.route ??
        switch (ice['relayed']) {
          true => 'relay',
          false => 'direct',
          _ => null,
        };
    final rtt =
        _number(_info.rttMs, positive: true) ??
        _number(ice['rtt_ms'], positive: true);
    final fps = _number(_info.decodeFps) ?? _number(info['frames_per_second']);
    final kbps =
        _number(_info.receiveKbps) ?? _number(info['kilobits_per_second']);
    final (grade, color) = switch (rtt) {
      null => (null, p.text),
      < 40 => ('流畅', p.greenText),
      <= 100 => ('一般', p.amberText),
      _ => ('较差', p.dangerText),
    };
    final connection = _joined([
      switch (route) {
        'relay' => 'TURN 中继',
        'direct' => session?.launch.origin == null ? '局域网' : 'P2P 直连',
        _ when session?.ready == true && session?.launch.origin == null =>
          '局域网',
        _ => null,
      },
      switch (engine) {
        'native-udp-v1' => 'Native UDP',
        'webrtc' => 'WebRTC',
        _ => null,
      },
    ]);
    final connectedAt = session?.connectedAt;
    final age = connectedAt == null ? null : _now.difference(connectedAt);
    final summary = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: NdSpace.xs,
      children: [
        MouseRegion(
          cursor: _pinned ? SystemMouseCursors.move : MouseCursor.defer,
          child: GestureDetector(
            key: const ValueKey('session-diagnostics-header'),
            behavior: HitTestBehavior.opaque,
            onPanUpdate: _pinned ? (event) => widget.onDrag(event.delta) : null,
            child: Row(
              spacing: NdSpace.xs,
              children: [
                NdIcon(NdGlyph.metrics, size: 16, color: p.accentText),
                const Expanded(child: Text('网络诊断', style: NdTextStyle.heading)),
                NdIconButton(
                  key: const ValueKey('session-diagnostics-pin'),
                  tooltip: _pinned ? '取消固定' : '固定网络诊断',
                  glyph: NdGlyph.pin,
                  size: NdButtonSize.sm,
                  active: _pinned,
                  onPressed: () {
                    setState(() => _pinned = !_pinned);
                    widget.onPinnedChanged(_pinned);
                  },
                ),
                if (_pinned)
                  NdIconButton(
                    tooltip: '关闭网络诊断',
                    glyph: NdGlyph.close,
                    size: NdButtonSize.sm,
                    onPressed: widget.onClose,
                  ),
              ],
            ),
          ),
        ),
        _row('连接时间', age == null ? '等待连接' : _duration(age)),
        _row('连接方式', connection ?? '等待统计'),
        _row('连接质量', _joined([grade, _speed(kbps)]) ?? '等待统计', color: color),
        _row('帧率', fps == null ? '等待统计' : '${fps.round()} fps'),
        _row(
          '网络延时',
          rtt == null
              ? '等待统计'
              : rtt < 1
              ? '<1 ms'
              : '${rtt.round()} ms',
          color: color,
          trailing: _expandButton(),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final tight =
            constraints.maxWidth < 230 ||
            constraints.maxHeight < MediaQuery.textScalerOf(context).scale(220);
        final details = AnimatedSize(
          duration: NdMotion.selection,
          curve: NdMotion.slide,
          alignment: Alignment.topCenter,
          child: _expanded
              ? _expandedDetails(
                  _details(info, received, engine),
                  _systemDetails(),
                  keepSummaryVisible: !tight,
                )
              : const SizedBox.shrink(),
        );
        final content = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            summary,
            if (tight) details else Flexible(child: details),
          ],
        );
        // Preserve access to all controls in viewports shorter than the summary
        // and footer, including when accessibility text scaling is enabled.
        return tight
            ? SingleChildScrollView(primary: false, child: content)
            : content;
      },
    );
  }

  Widget _expandedDetails(
    List<(String, String)> details,
    List<(String, String)> systems, {
    required bool keepSummaryVisible,
  }) {
    final border = context.nd.border;
    final fields = SingleChildScrollView(
      key: const ValueKey('session-diagnostics-details'),
      primary: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 3,
        children: [
          _section('连接详情', NdGlyph.link),
          for (final (label, value) in details) _row(label, value),
          if (systems.isNotEmpty) ...[
            Divider(height: NdSpace.sm, color: border),
            _section('系统性能', NdGlyph.desktop),
            for (final (label, value) in systems) _row(label, value),
          ],
        ],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: NdSpace.xs,
      children: [
        Divider(height: NdSpace.sm, color: border),
        if (keepSummaryVisible) Flexible(child: fields) else fields,
        Align(
          alignment: Alignment.centerLeft,
          child: NdButton(
            glyph: NdGlyph.copy,
            variant: NdButtonVariant.ghost,
            size: NdButtonSize.sm,
            onPressed: _copy,
            child: const Text('复制完整诊断'),
          ),
        ),
      ],
    );
  }

  Widget _section(String label, NdGlyph glyph) => Row(
    spacing: NdSpace.sm,
    children: [
      NdIcon(glyph, size: 16, color: context.nd.accentText),
      Expanded(child: Text(label, style: NdTextStyle.label)),
    ],
  );

  Widget _expandButton() => NdButton(
    variant: NdButtonVariant.ghost,
    size: NdButtonSize.sm,
    padding: const EdgeInsets.symmetric(horizontal: NdSpace.xs),
    onPressed: () => setState(() => _expanded = !_expanded),
    child: Text(
      _expanded ? '收起' : '展开',
      style: TextStyle(color: context.nd.accentText),
    ),
  );

  Widget _row(String label, String value, {Color? color, Widget? trailing}) {
    final p = context.nd;
    return LayoutBuilder(
      builder: (_, box) => Row(
        spacing: NdSpace.md,
        crossAxisAlignment: trailing == null
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: math.min(86, box.maxWidth * .38),
            child: Text(
              label,
              textAlign: TextAlign.right,
              style: NdTextStyle.caption.copyWith(color: p.textSecondary),
            ),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.left,
              style: NdTextStyle.caption
                  .merge(NdTextStyle.tnum)
                  .copyWith(color: color ?? p.text),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }

  List<(String, String)> _details(
    Map<String, Object?> info,
    Map<String, Object?> received,
    String? engine,
  ) {
    final session = widget.session;
    final sender = _map(_remote['media']);
    final quality =
        session?.effectiveQuality ??
        (info['quality'] is Map
            ? VideoQuality.fromJson(_map(info['quality']))
            : null);
    final loss = _number(received['loss_rate_permille']);
    final recovered =
        _info.fecRecoveredShards ?? received['fec_recovered_shards'];
    final cap = _number(sender['bitrate_ceiling_bps'], positive: true);
    final mbps = cap == null ? quality?.maxMbps?.toDouble() : cap / 1000000;
    final chroma444 = _info.chroma444 || received['chroma_444'] == true;
    final exact = received['color_conversion'] == 'RGB · 静止画面无损';
    final color =
        _colorSpace(received['color_conversion']) ??
        _colorSpace(sender['color_conversion']);
    final still = received['still_rgb'] ?? sender['still_rgb'];
    final stillDisabled =
        still == false ||
        chroma444 ||
        quality?.lowLatency == true ||
        quality?.profile == VideoProfile.smooth ||
        (mbps ?? 4) < 4;
    final codec = _codecName(
      _info.videoCodec ??
          received['video_codec'] ??
          sender['video_codec'] ??
          sender['negotiated_codec'],
    );
    final encode = _encoder(sender, _info.hardwareEncoding);
    final decode = _decoder(received['codec_implementation']);
    final source = mediaFrameSize(sender['source_size']);
    final remote = source.isEmpty
        ? Size(_info.sourceWidth.toDouble(), _info.sourceHeight.toDouble())
        : source;
    final sent = mediaFrameSize(sender['frame_size']);
    final geometry = session?.measurements.latest;
    final dpr = geometry?.dpr ?? MediaQuery.devicePixelRatioOf(context);
    final viewport = geometry?.viewport ?? MediaQuery.sizeOf(context) * dpr;
    final localScale = '${_decimal(dpr * 100)}%';
    final hidpi =
        Theme.of(context).platform == TargetPlatform.macOS && dpr >= 2;
    final remoteScale = _number(
      sender['display_scale_percent'],
      positive: true,
    );
    final resolution = _both(
      viewport.isEmpty
          ? null
          : '${_size(viewport)} Scale $localScale${hidpi ? ' · HiDPI' : ''}',
      remote.isEmpty
          ? null
          : '${_size(remote)}${remoteScale == null ? '' : ' Scale ${_decimal(remoteScale)}%'}',
    );
    final downscaled =
        !remote.isEmpty &&
        !sent.isEmpty &&
        sent != remote &&
        sent.width <= remote.width &&
        sent.height <= remote.height;
    final decodeMs =
        _number(_info.decodeMs, positive: true) ??
        _number(received['decode_ms'], positive: true) ??
        _number(received['average_codec_ms'], positive: true);
    return [
      if (engine != null)
        ('传输引擎', engine == 'native-udp-v1' ? 'Native UDP · FEC' : 'WebRTC'),
      if (sessionEncryption(engine) case final encryption?)
        ('会话加密', encryption),
      if (_joined([
            if (loss != null && loss <= 1000)
              '${(loss / 10).toStringAsFixed(1)}%',
            if (engine == 'native-udp-v1' && recovered is int && recovered > 0)
              'FEC 恢复 $recovered',
          ])
          case final packets?)
        ('丢包与恢复', packets),
      if (_joined([
            if (session != null)
              session.preferredQuality.presetLabel
            else if (quality != null)
              quality.presetLabel,
            if (mbps != null) '上限 ${_decimal(mbps)} Mbps',
          ])
          case final picture?)
        ('画面质量', picture),
      if (session != null)
        ('目标帧率', _targetRate(session.preferredQuality.fps, quality?.fps)),
      if (session != null)
        (
          '画面呈现',
          switch ((session.scale, session.zoomPercent)) {
            (_, final int percent) => '自定义缩放 $percent%',
            (SurfaceScale.original, null) => '原始尺寸 1:1',
            (final mode, null) => mode.label,
          },
        ),
      if (_joined([encode, decode], separator: ' / ') case final backends?)
        ('编解码器', backends),
      if (codec != null) ('编码模式', codec),
      if (codec != null || chroma444)
        ('色度采样', _joined([chroma444 ? '4:4:4 真彩' : '4:2:0', color])!),
      if (_text(sender['capture_backend']) case final backend?)
        ('采集方式', backend),
      if (sender['hdr'] case final bool hdr) ('HDR', hdr ? '已开启' : '已关闭'),
      if (still == true || stillDisabled)
        (
          '静帧无损',
          stillDisabled
              ? '已关闭'
              : exact
              ? '已启用（无损补帧）'
              : '已启用（实时视频）',
        ),
      if (resolution != null) ('分辨率&缩放', resolution),
      if (downscaled) ('传输缩放', '${_size(remote)} → ${_size(sent)}'),
      if (decodeMs != null)
        (
          '解码耗时',
          decodeMs < .1 ? '<0.1 ms' : '${decodeMs.toStringAsFixed(1)} ms',
        ),
    ];
  }

  String _targetRate(int requested, int? applied) {
    final rate = _info.displayRate;
    final current = rate?.requested == requested ? rate : null;
    final effective = current?.effective ?? applied;
    final target = VideoQuality.frameRateLabel(requested);
    if (effective == null || effective <= 0 || effective == requested) {
      return target;
    }
    final reason = switch (current?.capReason) {
      DisplayRateCapReason.monitorRefresh => '受限于显示器刷新率',
      DisplayRateCapReason.lowPowerMode => '被控端低电量模式',
      DisplayRateCapReason.bandwidthLimit => '手动带宽限制',
      DisplayRateCapReason.platformLimit => '平台或编码上限',
      DisplayRateCapReason.unknownRefresh => '未读取到刷新率',
      DisplayRateCapReason.none || null => null,
    };
    return '$target · 被控端确认 $effective FPS${reason == null ? '' : '（$reason）'}';
  }

  List<(String, String)> _systemDetails() {
    final local = _map(_local['system']);
    final remote = _map(_remote['system'] ?? _map(_remote['media'])['system']);
    return [
      for (final (label, key) in const [
        ('CPU', 'cpu'),
        ('GPU', 'gpu'),
        ('内存', 'memory_bytes'),
        ('主被控系统', 'os'),
        ('邻窗版本', 'version'),
      ])
        if (_both(
              key == 'memory_bytes' ? _memory(local[key]) : _text(local[key]),
              key == 'memory_bytes' ? _memory(remote[key]) : _text(remote[key]),
            )
            case final value?)
          (label, value),
    ];
  }
}

String _duration(Duration elapsed) {
  final seconds = math.max(0, elapsed.inSeconds);
  return [
    seconds ~/ 3600,
    seconds ~/ 60 % 60,
    seconds % 60,
  ].map((part) => part.toString().padLeft(2, '0')).join(':');
}

String? _speed(double? kbps) {
  if (kbps == null) return null;
  final bytes = kbps / 8;
  return bytes < 1000
      ? '${bytes.toStringAsFixed(1)} KB/s'
      : '${(bytes / 1000).toStringAsFixed(1)} MB/s';
}

double? _number(Object? value, {bool positive = false}) =>
    value is num && value.isFinite && (positive ? value > 0 : value >= 0)
    ? value.toDouble()
    : null;

Map<String, Object?> _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : const {};

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

String? _memory(Object? bytes) {
  final total = _number(bytes, positive: true);
  return total == null ? null : '${(total / (1 << 30)).toStringAsFixed(1)} GB';
}

String? _both(String? local, String? remote) => _joined([
  if (local != null) '$local (本地)',
  if (remote != null) '$remote (远端)',
], separator: ' /\n');

String? _joined(List<String?> parts, {String separator = ' · '}) {
  final text = parts.nonNulls.join(separator);
  return text.isEmpty ? null : text;
}

String _size(Size size) => '${size.width.round()}×${size.height.round()}';
Map<String, int> _sizeFields(Size size) => {
  'width': size.width.round(),
  'height': size.height.round(),
};
String _decimal(double value) =>
    value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

String? _codecName(Object? codec) => switch (codec) {
  final String mime => switch (mime.toLowerCase().split('/').last) {
    'h264' => 'H.264',
    'h265' || 'hevc' => 'H.265 (HEVC)',
    'av1' => 'AV1',
    'vp8' => 'VP8',
    'vp9' => 'VP9',
    _ => null,
  },
  _ => null,
};

String? _encoder(Map<String, Object?> sender, bool? hardwareEncoding) {
  final backend = switch (_text(sender['codec_implementation'])) {
    final String text when text.contains('NVENC') => 'NVENC',
    final String text when text.startsWith('Media Foundation') =>
      'Media Foundation',
    final name => name,
  };
  final hardware = switch ((sender['mf_software_fallback'], backend)) {
    (true, _) => false,
    (_, 'NVENC' || 'VideoToolbox') => true,
    _ => hardwareEncoding,
  };
  return switch (hardware) {
    true => backend == null ? '硬编' : '硬编($backend)',
    false => backend == null ? '软编' : '软编($backend)',
    null => backend,
  };
}

String? _decoder(Object? name) => switch (name) {
  'VideoToolbox' => '硬解(VideoToolbox)',
  'VideoToolbox Software' => '软解(VideoToolbox)',
  'Media Foundation D3D11VA' => '硬解(D3D11VA)',
  'Media Foundation Software' => '软解(Media Foundation)',
  final String text when text.contains('NVDEC') => '硬解(NVDEC)',
  _ => _text(name),
};

String? _colorSpace(Object? color) => switch (color) {
  final String text when text.contains('BT.709') => 'BT.709',
  final String text when text.contains('BT.601') => 'BT.601',
  _ => null,
};
