import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/video_quality.dart';
import '../session/session_display_controller.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'session_terminal.dart';
import 'file_panel.dart';
import 'media_diagnostics.dart';
import 'native_collaboration.dart';
import 'remote_surface.dart';

/// Actions use the session owner's context so closing a cascade cannot cancel a dialog.
class SessionToolActions {
  const SessionToolActions(this.context, this.session);
  final BuildContext context;
  final SessionDisplayController session;

  Future<void> _run(
    Future<void> Function(NativeCollaboration, int) work,
  ) async {
    final backend = session.collaboration;
    if (backend == null || !session.displayAvailable) return;
    session.release();
    try {
      await work(backend, session.viewer);
    } on CollaborationIssue catch (error) {
      _notice(error.message);
    } on PlatformException {
      _notice('系统无法完成此操作。');
    }
  }

  void _notice(String message) {
    if (context.mounted) {
      NdToastOverlay.show(context, message);
    }
  }

  bool get hasTerminal => sessionTerminalArguments(session) != null;

  Future<void> terminal() async {
    final arguments = sessionTerminalArguments(session);
    if (arguments == null) return;
    session.release();
    await showSessionTerminal(context, arguments);
  }

  bool get hasFiles =>
      session.allows(CollaborationCapability.fileRead) ||
      session.allows(CollaborationCapability.fileWrite);
  bool get canType =>
      session.canControl &&
      session.allows(CollaborationCapability.text) &&
      session.preferences.enabled('unicode_input', defaultValue: true);

  Future<void> clipboard({required bool send}) => _run((backend, viewer) async {
    if (!session.allows(CollaborationCapability.clipboard)) return;
    if (send) {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!context.mounted ||
          session.viewer != viewer ||
          !session.allows(CollaborationCapability.clipboard)) {
        return;
      }
      await backend.remote(
        viewer,
        'clipboard_write',
        fields: {'text': data?.text ?? ''},
      );
      _notice('文本已发送到被控端。');
    } else {
      final reply = await backend.remote(viewer, 'clipboard_read');
      await Clipboard.setData(
        ClipboardData(text: _map(reply['ok'])['text'] as String? ?? ''),
      );
      _notice('已复制被控端文本。');
    }
  });

  Future<void> text() => _run((backend, viewer) async {
    if (!canType) return;
    final generation = session.info.generation;
    final value = await NdModal.show<String>(
      context,
      builder: (_) => const _CommittedText(),
    );
    if (context.mounted &&
        value != null &&
        session.viewer == viewer &&
        session.info.generation == generation &&
        canType) {
      await backend.remote(
        viewer,
        'text',
        fields: {'generation': generation, 'text': value},
      );
    }
  });

  Future<void> audio() => _run((_, viewer) async {
    if (!session.allows(CollaborationCapability.audio)) return;
    var level = session.volume.toDouble();
    final result = await NdModal.show<int>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => NdModal(
          title: '远端音量',
          actions: [
            NdButton(
              variant: NdButtonVariant.ghost,
              onPressed: () => Navigator.pop(ctx, 0),
              child: const Text('静音'),
            ),
            NdButton(
              variant: NdButtonVariant.accent,
              onPressed: () => Navigator.pop(ctx, level.round()),
              child: const Text('应用'),
            ),
          ],
          child: NdSlider(
            min: 0,
            value: level,
            max: 100,
            divisions: 20,
            label: '${level.round()}%',
            onChanged: (v) => update(() => level = v),
          ),
        ),
      ),
    );
    if (context.mounted && result != null && viewer == session.viewer) {
      await session.setVolume(result);
    }
  });

  Future<void> files() => _run((backend, viewer) async {
    if (!hasFiles) return;
    final capabilities = CollaborationCapability.values
        .where(session.allows)
        .fold(0, (mask, item) => mask | item.bit);
    await NdModal.show<void>(
      context,
      builder: (_) => FilePanel(
        native: backend,
        viewer: viewer,
        capabilities: capabilities,
        initialDirectory: session.launch.settings.downloadRoot,
      ),
    );
  });

  Future<void> diagnostics() => _run(
    (backend, viewer) => NdModal.show<void>(
      context,
      builder: (_) => _Diagnostics(
        native: backend,
        viewer: viewer,
        measurements: session.measurements,
      ),
    ),
  );

  Future<void> copyRemoteInfo() async {
    final id = session.launch.address;
    final masked =
        session.launch.origin != null && RegExp(r'^\d{9}$').hasMatch(id)
        ? '${id.substring(0, 3)} *** ${id.substring(6)}'
        : '局域网设备（地址已隐藏）';
    try {
      await Clipboard.setData(
        ClipboardData(text: '$masked · ${session.receivedSummary}'),
      );
      _notice('已复制脱敏设备信息。');
    } on PlatformException {
      _notice('系统无法访问剪贴板。');
    }
  }

  Future<void> requestControl() => _run((backend, viewer) async {
    await backend.request(viewer, {'operation': 'request_control'});
  });
}

class _CommittedText extends StatefulWidget {
  const _CommittedText();
  @override
  State<_CommittedText> createState() => _CommittedTextState();
}

class _CommittedTextState extends State<_CommittedText> {
  final _text = TextEditingController();
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '输入文本',
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: () => Navigator.pop(context, _text.text),
        child: const Text('发送'),
      ),
    ],
    child: NdInput(
      autofocus: true,
      controller: _text,
      inputFormatters: [LengthLimitingTextInputFormatter(1200)],
      lines: 4,
      label: '发送给被控端当前输入位置',
    ),
  );
}

class _Diagnostics extends StatefulWidget {
  const _Diagnostics({
    required this.native,
    required this.viewer,
    required this.measurements,
  });
  final NativeCollaboration native;
  final int viewer;
  final SurfaceMeasurements measurements;

  @override
  State<_Diagnostics> createState() => _DiagnosticsState();
}

class _DiagnosticsState extends State<_Diagnostics> {
  Timer? _clock;
  bool _loading = false;
  final _senderAge = Stopwatch();
  final _quantizer = VideoQuantizer();
  double? _qp;
  Map<String, Object?> _sent = const {}, _local = const {};

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _clock = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  Future<void> _refresh() async {
    setState(() => _local = widget.native.inspect(widget.viewer));
    if (_loading) return;
    _loading = true;
    try {
      final reply = await widget.native.remote(widget.viewer, 'diagnostics');
      if (mounted) {
        setState(() {
          _sent = _map(reply['ok']);
          _qp = _quantizer.sample(_map(_sent['media']));
          _senderAge
            ..reset()
            ..start();
        });
      }
    } on CollaborationIssue {
      // Keep the last remote sample, with its age. Local readings keep advancing.
    } finally {
      _loading = false;
    }
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final info = _map(_local['session']);
    final received = _map(info['media']);
    final engine = mediaTransportEngine(received, _local['transport_engine']);
    final fallback = nativeFallbackLabel(_local['native_fallback_reason']);
    final nativeIssue = _local['native_diagnostic'];
    final sender = _map(_sent['media']);
    final ice = _map(received['ice']);
    final audio = _map(_sent['audio']);
    final sound = _map(info['sound']);
    final quality = _map(info['quality']);
    final configured = VideoQuality.fromJson(quality);
    final decoded = _map(_local['decoded_frame']);
    final geometry = widget.measurements.latest;
    final bitrate = sender['target_bitrate_bps'];
    final reason =
        encodingLimit(sender['limitation']) ??
        (sender['limitation'] == 'none' ? '未触发' : '等待统计');
    final recovery = (info['recovery'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    final preferred = sender['requested_codec'] as String?;
    final negotiated = sender['negotiated_codec'] as String?;
    return NdModal(
      title: '连接与媒体统计',
      width: NdModal.lg,
      closable: false,
      actions: [
        NdButton(
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: NdSpace.lg,
        children: [
          _DiagnosticSection('画面与分辨率', [
            if (_senderAge.isRunning && _senderAge.elapsed.inSeconds >= 4)
              ('被控端统计更新', '${_senderAge.elapsed.inSeconds} 秒前'),
            ('远端采集', _size(sender['source_size'])),
            ('送入编码', _size(sender['capture_size'])),
            ('实际发送', _size(sender['frame_size'])),
            if (sender['text_detail'] case final bool enhanced)
              ('采集帧文字增强', enhanced ? '已启用' : '已关闭'),
            ('本机解码', _size(decoded)),
            if (geometry != null) ...[
              ('本地视口', '${mediaDimensions(geometry.viewport)} 物理像素'),
              (
                '本地绘制',
                '${mediaDimensions(geometry.drawn)} · ${(geometry.scale * 100).toStringAsFixed(1)}%',
              ),
              (
                '屏幕倍率',
                '${geometry.dpr} · ${geometry.filter == FilterQuality.none ? '像素对齐' : '重采样'}',
              ),
            ],
            if (quality.isNotEmpty)
              (
                '传输上限',
                '${configured.resolution.label} · ${configured.fps == 0 ? '自动帧率' : '${configured.fps} FPS'}',
              ),
            if (received['still_rgb'] case final bool enabled)
              (
                '静帧无损',
                !enabled
                    ? '本次连接未协商'
                    : received['color_conversion'] == 'RGB · 静止画面无损'
                    ? '正在显示原始 RGB'
                    : '已协商，当前显示视频',
              ),
          ]),
          _DiagnosticSection('传输与网络', [
            (
              '网络',
              ice.isEmpty
                  ? '等待统计'
                  : ice['relayed'] == true
                  ? 'TURN 中继'
                  : '点对点直连',
            ),
            if (engine == 'native-udp-v1') ...[
              ('传输引擎', 'Native UDP · FEC'),
              ('会话加密', 'ChaCha20-Poly1305'),
              if (received['loss_rate_permille'] case final num loss)
                ('接收丢包率', '${(loss / 10).toStringAsFixed(1)}%'),
              if (received['fec_recovered_shards'] case final int recovered)
                ('FEC 恢复分片', '$recovered'),
            ] else if (engine == 'webrtc') ...[
              ('传输引擎', 'WebRTC'),
              if (fallback != null) ('Native UDP 回退原因', fallback),
              ('会话加密', 'DTLS / SRTP'),
            ] else
              ('传输引擎', '等待统计'),
            if (nativeIssue case {
              'code': final String code,
              'detail': final String detail,
            })
              ('最近 Native UDP 诊断', '$code · $detail'),
            if (ice['protocol'] case final String protocol)
              ('ICE 候选协议', protocol.toUpperCase()),
            if (ice['relayed'] == true) ...[
              ('主控端到 TURN', turnTransport(ice)),
              ('被控端到 TURN', turnTransport(sender['ice'])),
            ],
            ('网络 RTT', '${_number(ice['rtt_ms'])} ms'),
            (
              '接收',
              '${_number(info['frames_per_second'])} FPS · ${_number(info['kilobits_per_second'])} kbit/s',
            ),
            if (bitrate is num) ('发送目标', '${_number(bitrate / 1000000)} Mbps'),
            if (configured.maxMbps case final int maxMbps)
              ('码率上限', '$maxMbps Mbps'),
            if (sender['bitrate_ceiling_bps'] case final num cap)
              ('生效码率上限', '${_number(cap / 1000000)} Mbps'),
            (
              '丢帧 / 丢包',
              '${received['dropped_frames'] ?? '—'} / ${received['lost_packets'] ?? '—'}',
            ),
            ('平均抖动缓冲', '${_number(received['average_jitter_ms'])} ms'),
            if (received['retransmitted_packets'] case final num packets)
              ('收到的视频重传包', '$packets'),
          ]),
          _DiagnosticSection('编解码与渲染', [
            if (received['chroma_444'] == true)
              ('视频格式', 'HEVC 4:4:4 硬编')
            else if (negotiated != null)
              (
                '视频格式',
                preferred == null || negotiated == preferred
                    ? negotiated.toUpperCase()
                    : '${negotiated.toUpperCase()} · 对端偏好 ${preferred.toUpperCase()}',
              )
            else if (received['video_codec'] case final String codec)
              ('视频格式', codec.split('/').last.toUpperCase()),
            ('编码', '${sender['codec_implementation'] ?? '—'}'),
            if (sender['mf_software_fallback'] == true)
              ('被控端编码状态', 'Media Foundation 已回退到软件编码'),
            ('编码限制', reason),
            if (_qp case final qp?) ('最近采样平均 QP', qp.toStringAsFixed(1)),
            if (sender['prepare_ms'] case final num prepare)
              ('最近一帧转换与缩放', '${_number(prepare)} ms'),
            if (sender['submit_ms'] case final num submit)
              ('提交给媒体引擎', '${_number(submit)} ms'),
            ('解码', '${received['codec_implementation'] ?? '—'}'),
            if (received['color_conversion'] case final String color)
              ('解码帧颜色', color),
            if (_local['render_backend'] == 'gpu_native') ('渲染路径', 'GPU 纹理直出'),
            (
              '平均编解码耗时',
              '${_number(sender['average_codec_ms'])} / ${_number(received['average_codec_ms'])} ms',
            ),
            (
              '系统声音',
              '${audio['available'] == true ? '采集中' : '未采集'} · 解码 ${sound['decoded'] ?? 0} 帧',
            ),
          ]),
          if (recovery.length > 1)
            _DiagnosticSection('近期连接事件（距会话启动）', [
              for (final event in recovery.reversed.take(6))
                if (event['at_ms'] case final num at)
                  (
                    '${(at / 1000).toStringAsFixed(1)} s',
                    recoveryStageLabels[event['stage']] ?? '连接状态变化',
                  ),
            ]),
        ],
      ),
    );
  }
}

class _DiagnosticSection extends StatelessWidget {
  const _DiagnosticSection(this.title, this.rows);

  final String title;
  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final labelStyle = NdTextStyle.body.copyWith(color: p.textSecondary);
    final valueStyle = NdTextStyle.body
        .merge(NdTextStyle.tnum)
        .copyWith(color: p.text);
    return LayoutBuilder(
      builder: (context, box) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.xs,
        children: [
          Text(title, style: NdTextStyle.heading.copyWith(color: p.text)),
          for (final (label, value) in rows)
            MergeSemantics(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: NdSpace.md,
                children: [
                  SizedBox(
                    width: box.maxWidth >= 360 ? 150 : box.maxWidth * .42,
                    child: Text(label, style: labelStyle),
                  ),
                  Expanded(child: Text(value, style: valueStyle)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

String _size(Object? value) => mediaDimensions(mediaFrameSize(value));

Map<String, Object?> _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : const {};
String _number(Object? item) => item is num ? item.toStringAsFixed(1) : '—';
