import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/desktop_maintenance.dart';
import '../connection/desktop_version.dart';
import '../devices/device_history.dart';
import '../lan/host_controller.dart';
import '../lan/media_diagnostics.dart';
import '../lan/receiver_diagnostics.dart';
import '../preview/native_preview.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import '../ui/workspace_widgets.dart';

bool _validReceiverStatus(String platform, String status) {
  if (platform == 'windows') return RegExp(r'^0x[0-9A-F]{8}$').hasMatch(status);
  if (platform != 'macos') return false;
  final match = RegExp(r'^(signal|exit) ([1-9][0-9]{0,2})$').firstMatch(status);
  if (match == null) return false;
  return int.parse(match[2]!) <= (match[1] == 'signal' ? 31 : 255);
}

Map<String, Object?> sanitizedDesktopDiagnostics({
  required String platform,
  required String? version,
  required bool receiverReady,
  required String? directoryStatus,
  required Object? history,
  Object? transferHistoryFailures,
  DeviceHistory? devices,
  String? receiverExitStatus,
  DesktopBuildInfo? build,
  Iterable<ReceiverStage> receiverStages = const [],
  Iterable<SessionMediaReport> media = const [],
}) {
  const allowedOutcomes = {
    'connected',
    'ended',
    'declined',
    'approval_unknown',
    'approval_timeout',
    'unreachable',
    'credentials',
    'identity',
    'transport',
    'revoked',
    'busy',
    'device_offline',
    'directory_not_ready',
    'forward_unavailable',
    'directory_limited',
    'directory_unavailable',
    'relay_unavailable',
    'device_authorization_unavailable',
    'protocol_upgrade',
  };
  return {
    'app': 'Twinsill',
    'build': ?build?.number,
    'architecture': ?build?.architecture,
    'core': ?build?.core,
    if (version != null &&
        RegExp(r'^v?[0-9]+\.[0-9]+\.[0-9]+(?:[-+.][a-zA-Z0-9.-]+)?$')
            .hasMatch(version))
      'release': version,
    'platform': const {'windows', 'macos', 'linux'}.contains(platform)
        ? platform
        : 'unknown',
    if (transferHistoryFailures is Map)
      'transfer_history_failures': {
        for (final key in const [
          'runtime',
          'open',
          'busy',
          'read_only',
          'invalid',
          'write',
        ])
          if (transferHistoryFailures[key] case final int count when count > 0)
            key: count,
      },
    'presence': ?devices?.presenceDiagnostics(),
    'local_receiver': receiverReady ? 'ready' : 'unavailable',
    if (receiverExitStatus != null &&
        _validReceiverStatus(platform, receiverExitStatus))
      'receiver_exit_status': receiverExitStatus,
    if (receiverStages.isNotEmpty)
      'receiver_stages': [for (final stage in receiverStages) stage.toJson()],
    'directory': switch (directoryStatus) {
      'online' ||
      'offline' ||
      'connecting' ||
      'revoked' ||
      'incompatible' ||
      'directory_unavailable' ||
      'enrollment_interrupted' ||
      'enrollment_limited' ||
      'enrollment_retry' ||
      'enrollment_required' ||
      'enrollment_invalid' => directoryStatus,
      _ => 'unconfigured',
    },
    'session_events': [
      if (history is List)
        for (final event in history.whereType<Map>().take(128))
          if (const {'incoming', 'outgoing'}.contains(event['direction']) &&
              const {'id', 'lan'}.contains(event['mode']) &&
              allowedOutcomes.contains(event['outcome']))
            {
              'direction': event['direction'],
              'mode': event['mode'],
              'outcome': event['outcome'],
              if (event['time'] case final int timestamp when timestamp > 0)
                'time': timestamp,
            },
    ],
    if (media.isNotEmpty)
      'media_sessions': media.map((report) => report.toJson()).toList(),
  };
}

class FeedbackPage extends StatefulWidget {
  const FeedbackPage({
    super.key,
    required this.host,
    this.mediaReports,
    this.devices,
  });

  final HostController? host;
  final DeviceHistory? devices;
  final Iterable<SessionMediaReport> Function()? mediaReports;

  @override
  State<FeedbackPage> createState() => _FeedbackPageState();
}

class _FeedbackPageState extends State<FeedbackPage> {
  final _description = TextEditingController();
  bool _working = false;
  late final _buildInfo = DesktopBuildInfo.load(widget.host?.native.local);
  late Future<List<Map<String, Object?>>> _events = _readEvents();

  @override
  void dispose() {
    _description.dispose();
    super.dispose();
  }

  Future<String> _diagnostics() async {
    final host = widget.host;
    final build = await _buildInfo;
    Object? history, failures;
    try {
      failures = await host?.native.local({
        'operation': 'transfer_history_failures',
      });
    } on StateError {
      // Previous libraries only support reading the session history.
    }
    try {
      history = await host?.native.local({'operation': 'session_history'});
    } on StateError {
      // Storage may be unavailable. Still export the in-memory counters.
    }
    return const JsonEncoder.withIndent('  ').convert(
      sanitizedDesktopDiagnostics(
        platform: Platform.operatingSystem,
        version: build.version,
        build: build,
        receiverReady:
            host?.endpoint != null || host?.directoryStatus == 'online',
        directoryStatus: host?.directoryStatus,
        receiverExitStatus: host?.receiverExitStatus,
        receiverStages: host?.receiverStages ?? const [],
        history: history,
        transferHistoryFailures: failures,
        devices: widget.devices,
        media: widget.mediaReports?.call().toList() ?? const [],
      ),
    );
  }

  Future<void> _collect({required bool export}) async {
    if (_working) return;
    setState(() => _working = true);
    try {
      final diagnostic = await _diagnostics();
      if (!mounted) return;
      if (!export) {
        final text = _description.text.trim();
        await Clipboard.setData(
          ClipboardData(
            text: text.isEmpty ? diagnostic : '$text\n\n$diagnostic',
          ),
        );
        if (mounted) _notice('已复制反馈与诊断摘要。');
        return;
      }
      final directory = await NativePreview.selectDirectory();
      if (directory == null || directory.isEmpty || !mounted) return;
      final filename =
          'nexdesk-diag-${DateTime.now().microsecondsSinceEpoch}.json';
      final file = File('$directory${Platform.pathSeparator}$filename');
      await file.create(exclusive: true);
      await file.writeAsString('$diagnostic\n', flush: true);
      if (mounted) _notice('已导出 $filename');
    } on Exception {
      if (mounted) _notice(export ? '无法导出诊断包。请检查目录权限。' : '无法复制诊断摘要。');
    } on StateError {
      if (mounted) _notice('无法读取本机会话诊断。');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _notice(String message) => NdToastOverlay.show(context, message);

  Future<List<Map<String, Object?>>> _readEvents() async {
    final host = widget.host;
    if (host == null) return const [];
    final safe = sanitizedDesktopDiagnostics(
      platform: Platform.operatingSystem,
      version: null,
      receiverReady: false,
      directoryStatus: null,
      history: await host.native.local({'operation': 'session_history'}),
    );
    return (safe['session_events'] as List).cast<Map<String, Object?>>();
  }

  @override
  Widget build(BuildContext context) {
    final latest = widget.mediaReports?.call().lastOrNull?.toJson() ?? const {};
    final receiver = widget.host;
    final ready =
        receiver?.endpoint != null || receiver?.directoryStatus == 'online';
    final route = switch (latest['route']) {
      'relay' => '中继',
      'direct' => '直连',
      _ => '等待连接统计',
    };
    final engine = switch (latest['transport_engine']) {
      'native-udp-v1' => 'Native UDP',
      'webrtc' => 'WebRTC',
      _ => '暂无样本',
    };
    final rendering = switch (latest['render_backend']) {
      'gpu_native' => 'GPU 纹理直出',
      'gpu_upload' => 'GPU 渲染上传',
      'cpu' => 'CPU 渲染',
      _ => '暂无样本',
    };
    final directory = switch (receiver?.directoryStatus) {
      'online' => '目录在线',
      'offline' => '目录离线',
      'connecting' => '正在连接目录',
      'revoked' => '目录授权已撤销',
      'incompatible' => '无法确认目录注册结果，请检查服务版本',
      'directory_unavailable' => '目录暂未就绪',
      'enrollment_interrupted' => '正在确认注册结果',
      'enrollment_limited' => '目录注册受限',
      'enrollment_retry' => '需要重新输入注册密钥',
      'enrollment_required' => '需要注册密钥',
      'enrollment_invalid' => '注册密钥错误',
      _ => '目录未配置',
    };
    return WorkspacePage(
      title: '诊断与反馈',
      actions: NdButton(
        variant: NdButtonVariant.accent,
        onPressed: _working ? null : () => _collect(export: true),
        glyph: NdGlyph.file,
        child: const Text('导出本地诊断包'),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.lg,
        children: [
          FutureBuilder<DesktopBuildInfo>(
            future: _buildInfo,
            builder: (_, result) =>
                Text('关于邻窗　${result.data?.summary ?? '正在读取版本信息…'}'),
          ),
          LayoutBuilder(
            builder: (_, box) {
              final width = box.maxWidth >= 618
                  ? (box.maxWidth - 2 * NdSpace.md) / 3
                  : box.maxWidth;
              return Wrap(
                spacing: NdSpace.md,
                runSpacing: NdSpace.md,
                children: [
                  SizedBox(width: width, child: _Metric('传输引擎', engine, route)),
                  SizedBox(
                    width: width,
                    child: _Metric(
                      '硬件媒体管线',
                      rendering,
                      latest['chroma_444'] == true
                          ? 'HEVC 4:4:4'
                          : '解码 ${_duration(latest['decode_ms'])} · 渲染 ${_duration(latest['render_ms'])}',
                    ),
                  ),
                  SizedBox(
                    width: width,
                    child: _Metric(
                      '目录与接收',
                      directory,
                      ready ? '本机接收已就绪' : '本机接收未就绪',
                    ),
                  ),
                ],
              );
            },
          ),
          NdSectionCard(
            title: '脱敏会话事件',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: NdSpace.md,
              children: [
                FutureBuilder(
                  future: _events,
                  builder: (context, snapshot) {
                    final events = snapshot.data ?? const [];
                    return ListenableBuilder(
                      listenable:
                          receiver?.receiverStageUpdates ??
                          const AlwaysStoppedAnimation(null),
                      builder: (context, _) {
                        final stages =
                            receiver?.receiverStages ?? const <ReceiverStage>[];
                        final start = stages.length > 10
                            ? stages.length - 10
                            : 0;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: NdSpace.xs,
                          children: [
                            if (stages.isNotEmpty)
                              SelectableText(
                                stages
                                    .skip(start)
                                    .map((stage) => stage.summary)
                                    .join('\n'),
                                style: NdTextStyle.caption.merge(
                                  NdTextStyle.tnum,
                                ),
                              ),
                            if (snapshot.hasError)
                              const Text('无法读取本机会话诊断。')
                            else if (!snapshot.hasData)
                              const NdProgress()
                            else if (events.isEmpty && stages.isEmpty)
                              Text(
                                '暂无会话事件。',
                                style: NdTextStyle.body.copyWith(
                                  color: context.nd.textMuted,
                                ),
                              ),
                            for (final event in events.take(12))
                              SelectableText(
                                _eventLine(event),
                                style: NdTextStyle.caption.merge(
                                  NdTextStyle.mono,
                                ),
                              ),
                          ],
                        );
                      },
                    );
                  },
                ),
                if (receiver != null)
                  DesktopMaintenance(
                    host: receiver,
                    loadDiagnostics: _diagnostics,
                    onHistoryCleared: () {
                      receiver.clearReceiverDiagnostics();
                      final events = _readEvents();
                      setState(() {
                        _events = events;
                      });
                    },
                  ),
              ],
            ),
          ),
          NdSectionCard(
            title: '反馈内容',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: NdSpace.md,
              children: [
                NdInput(
                  controller: _description,
                  lines: 5,
                  inputFormatters: [LengthLimitingTextInputFormatter(4000)],
                  hint: '描述遇到的问题、网络环境和复现步骤',
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: NdButton(
                    onPressed: _working ? null : () => _collect(export: false),
                    glyph: NdGlyph.copy,
                    child: const Text('复制反馈摘要'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _duration(Object? value) =>
      value is num ? '${value.toStringAsFixed(1)} ms' : '—';

  static String _eventLine(Map<String, Object?> event) {
    final timestamp = event['time'];
    final time = timestamp is int && timestamp < 8640000000000
        ? DateTime.fromMillisecondsSinceEpoch(timestamp * 1000)
              .toLocal()
              .toString()
              .split('.')
              .first
        : '—';
    final direction = event['direction'] == 'incoming' ? '来访' : '发起';
    final mode = event['mode'] == 'id' ? '设备 ID' : 'LAN';
    return '$time  $direction  $mode  ${event['outcome']}';
  }
}

class _Metric extends StatelessWidget {
  const _Metric(this.title, this.value, this.detail);
  final String title, value, detail;

  @override
  Widget build(BuildContext context) => NdCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: NdSpace.xs,
      children: [
        Text(
          title,
          style: NdTextStyle.caption.copyWith(color: context.nd.textSecondary),
        ),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: NdTextStyle.title.copyWith(color: context.nd.text),
        ),
        Text(detail, style: NdTextStyle.caption.merge(NdTextStyle.tnum)),
      ],
    ),
  );
}
