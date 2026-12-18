import 'dart:collection';

import 'package:flutter/foundation.dart';

// Only local codes and relative durations cross into feedback. In particular,
// never retain the raw event, request ID, stderr, peer address or credentials.
const _labels = {
  'approved': '已批准',
  'ice_gathering': '正在收集网络候选',
  'ice_connecting': '正在检查连通性',
  'route_direct': '已选直连',
  'route_relay': '已选中继',
  'cursor_init': '正在初始化光标',
  'cursor_separate': '独立光标已就绪',
  'cursor_embedded': '已切换到画面内光标',
  'cursor_arrow_missing': '系统未提供箭头光标',
  'cursor_arrow_exception': '获取箭头光标异常',
  'cursor_current_missing': '系统未提供当前光标',
  'cursor_sample_exception': '光标采样异常',
  'cursor_no_gui_session': '没有图形会话',
  'cursor_appkit_unavailable': 'AppKit 不可用',
  'cursor_appkit_exception': 'AppKit 初始化异常',
  'cursor_main_timeout': '光标主线程响应超时',
  'cursor_off_main': '光标初始化线程异常',
  'cursor_unavailable': '独立光标不可用',
  'cursor_worker_failed': '光标采样线程启动失败',
  'cursor_worker_timeout': '光标采样线程启动超时',
  'capture_start': '正在启动采集',
  'first_frame_wait': '等待主控确认首帧',
  'first_frame_confirmed': '主控已确认首帧',
  'control_wait': '等待控制通道',
  'control_ready': '控制通道已就绪',
  'capture_unavailable': '屏幕采集不可用',
  'capture_worker_failed': '采集线程启动失败',
  'no_common_codec': '没有可用的共同编码',
  'remote_gather_failed': '被控端收集网络候选失败',
  'unsupported_turn_transport': 'UDP 无法连通，需要 WebRTC 使用 TCP 或 TLS 中继',
  'local_gather_timeout': '准备网络候选和编码超时',
  'no_remote_candidates': '没有可用的对端候选',
  'ice_timeout': '连通性检查超时',
  'ice_failed': '连通性检查失败',
  'native_startup_failed': 'Native UDP 启动失败',
  'media_start_failed': '媒体启动失败',
  'media_start_timeout': '媒体启动超时',
  'answer_failed': '生成连接应答失败',
  'activation_invalid': '收到无效激活消息',
  'activation_closed': '激活前通道已关闭',
  'activation_timeout': '等待主控激活超时',
  'control_start_failed': '控制通道未就绪即关闭',
  'control_protocol': '控制消息无效',
  'startup_cancelled': '连接已取消',
  'revoked': '连接已撤销',
  'ended': '会话结束',
  'receiver_exited': '接收程序异常退出',
};

final class ReceiverStage {
  const ReceiverStage._(
    this.attempt,
    this.engine,
    this.video,
    this.code,
    this.elapsed,
  );

  final int attempt;
  final String engine;
  final bool video;
  final String code;
  final int elapsed;

  String get label => _labels[code]!;
  String get summary {
    if (code == 'receiver_exited') return label;
    final name = engine == 'native_udp' ? 'Native UDP' : 'WebRTC';
    return '#$attempt  $name · ${video ? '远控' : '文件'}  +$elapsed ms  $label';
  }

  Map<String, Object> toJson() => {
    'stage': code,
    if (code != 'receiver_exited') ...{
      'attempt': attempt,
      'engine': engine,
      'video_enabled': video,
      'elapsed_ms': elapsed,
    },
  };
}

final class ReceiverDiagnostics extends ChangeNotifier {
  final _stages = Queue<ReceiverStage>();
  final _attempts = <int, int>{};
  int _next = 0;

  List<ReceiverStage> get stages => List.unmodifiable(_stages);

  void add(Map<String, Object?> event) {
    final id = event['request'];
    final engine = event['engine'];
    final video = event['video_enabled'];
    final code = event['stage'];
    final elapsed = event['elapsed_ms'];
    if (id is! int ||
        id <= 0 ||
        engine is! String ||
        (engine != 'native_udp' && engine != 'webrtc') ||
        video is! bool ||
        code is! String ||
        !_labels.containsKey(code) ||
        code == 'receiver_exited' ||
        elapsed is! int ||
        elapsed < 0) {
      return;
    }
    // A restart can reuse request numbers. Generate local ordinals across
    // restarts, and keep interleaved file and video attempts distinct.
    if (code == 'approved') _attempts[id] = ++_next;
    final attempt = _attempts[id];
    if (attempt == null) return;
    _append(ReceiverStage._(attempt, engine, video, code, elapsed));
    // Bound the association table even for incomplete older Agent streams.
    if (_attempts.length > 48) _attempts.remove(_attempts.keys.first);
  }

  void finish(int id) => _attempts.remove(id);

  void exited({required bool abnormal}) {
    _attempts.clear();
    if (abnormal) {
      _append(const ReceiverStage._(0, '', false, 'receiver_exited', 0));
    }
  }

  void _append(ReceiverStage stage) {
    if (_stages.length == 48) _stages.removeFirst();
    _stages.add(stage);
    notifyListeners();
  }

  void clear() {
    _stages.clear();
    _attempts.clear();
    notifyListeners();
  }
}
