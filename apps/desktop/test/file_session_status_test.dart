import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/lan/session_status.dart';

void main() {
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
    expect(share, contains('安全与授权 → 远程文件管理 → 高级设置'));
    expect(share, isNot(contains('文件接收位置')));
    expect(inbox, contains('基本设置 → 文件接收位置'));
    expect(inbox, isNot(contains('共享目录')));
    expect(denied, contains('允许接收文件'));
    expect(denied, contains('远程文件管理'));
  });
}
