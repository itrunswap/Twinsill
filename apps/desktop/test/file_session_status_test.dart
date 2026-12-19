import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/session_status.dart';

void main() {
  test(
    'rate limiting and temporary directory outages have different recovery',
    () {
      expect(sessionFailure(56, byId: true)?.action, FailureAction.close);
      expect(sessionFailure(57, byId: true)?.action, FailureAction.retry);
      expect(sessionFailure(56, byId: true)?.title, contains('频繁'));
      expect(sessionFailure(57, byId: true)?.title, contains('尚未就绪'));
      expect(sessionFailure(58, byId: true)?.title, contains('转发'));
      expect(sessionFailure(58, byId: true)?.hint, isNot(contains('未就绪')));
      expect(
        connectionDiagnostics(
          status: 58,
          byId: true,
          videoEnabled: true,
          sending: false,
          relayOnly: false,
          attempt: 1,
        )['阶段'],
        '转发请求',
      );
    },
  );
  test('TCP or TLS relay failures point to WebRTC for video and files', () {
    for (final video in [true, false]) {
      final failure = sessionFailure(55, byId: true, videoEnabled: video)!;
      expect(failure.hint, contains('WebRTC'));
      expect(failure.action, FailureAction.steps);
    }
  });

  test('a LAN downgrade is blocked without suggesting a password retry', () {
    final failure = sessionFailure(54, byId: false, videoEnabled: false)!;
    expect(failure.title, contains('已阻止局域网配对降级'));
    expect(failure.action, FailureAction.close);
  });

  test('file session failure reasons are distinct on LAN and device ID', () {
    const cases = {
      45: '共享目录',
      46: '文件接收目录',
      47: '禁用',
      48: '可信设备',
      49: '拒绝',
      50: '超时',
      51: '两端版本',
    };
    for (final byId in [true, false]) {
      final messages = <String>{};
      for (final entry in cases.entries) {
        final issue = sessionError(
          entry.key,
          byId: byId,
          nativeCode: 'private path',
        )!;
        expect(issue, contains(entry.value));
        expect(issue, isNot(contains('private path')));
        expect(issue.contains('超时'), entry.key == 50);
        expect(messages.add(issue), isTrue);
      }
      expect(sessionError(10, byId: byId), contains('这次连接没有获得允许'));
    }
  });

  test('file errors lead to the relevant receiving or sharing control', () {
    final share = sessionError(45, byId: true)!;
    final inbox = sessionError(46, byId: true)!;
    final denied = sessionError(47, byId: true)!;
    expect(share, contains('安全与授权 → 来访权限 → 文件访问范围'));
    expect(share, isNot(contains('文件接收位置')));
    expect(inbox, contains('基本设置 → 文件接收位置'));
    expect(inbox, isNot(contains('共享目录')));
    expect(denied, contains('允许文件传输'));
    expect(denied, contains('文件访问范围'));
  });
}
