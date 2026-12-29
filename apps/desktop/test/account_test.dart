import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/account/account_card.dart';
import 'package:twinsill_desktop/account/account_controller.dart';
import 'package:twinsill_desktop/account/device_actions.dart';
import 'package:twinsill_desktop/devices/devices_page.dart';
import 'package:twinsill_desktop/lan/local_requests.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/ui/components/nd_components.dart';
import 'package:twinsill_desktop/ui/nexdesk_theme.dart';

const origin = 'https://desk.example';
const id = '123456789';
const profile = {
  'id': 'owner',
  'email': 'desk@example.test',
  'display_name': '小林',
  'plan_tier': 'pro',
  'bound_devices': 1,
  'max_devices': 50,
  'ai_enabled': true,
};
const cloud = {
  'device_id': id,
  'alias': '书房',
  'group_name': '工作组',
  'os_family': 'Windows',
  'fingerprint': 'pin',
  'has_vault': true,
  'online': true,
  'revision': 2,
};

class _Api {
  String registration = 'invite';
  bool signedIn = false, conflict = false;
  final calls = <AccountData>[];
  final devices = <AccountData>[];
  final notices = <String>[];
  final streams = <int, Completer<Object?>>{};
  Completer<Object?>? pendingSnapshot;
  int sequence = 0;
  late final account = AccountController(call, notice: notices.add);

  Future<Object?> call(AccountData r) async {
    calls.add(r);
    switch (r['operation']) {
      case 'account_status':
        return signedIn && r['origin'] == origin
            ? {'user_id': 'owner', 'email': profile['email']}
            : null;
      case 'account_config':
        return {'registration_mode': registration};
      case 'account_register' || 'account_login':
        signedIn = true;
        return profile;
      case 'account_watch_start':
        return {'subscription': ++sequence};
      case 'account_watch_next':
        final c = Completer<Object?>();
        streams[r['subscription'] as int] = c;
        return c.future;
      case 'account_watch_stop':
        final c = streams.remove(r['subscription']);
        if (c != null && !c.isCompleted) c.complete({'type': 'disconnected'});
        return true;
      case 'account_refresh_snapshot':
        if (pendingSnapshot case final pending?) return pending.future;
        return {'user': profile, 'devices': devices};
      case 'account_logout':
        signedIn = false;
        return true;
      case 'account_bind_current_host':
        if (conflict && r['force_transfer'] != true) {
          throw LocalSettingsIssue('already_bound');
        }
        devices.add(cloud);
        return true;
      case 'account_unbind_device':
        devices.clear();
        return true;
      case 'account_patch_device':
        devices[0] = {
          ...devices.first,
          'alias': r['alias'],
          'group_name': r['group_name'],
        };
        return true;
      case 'account_flow_lookup':
        return {
          'code_id': 'flow',
          'user_code': r['user_code'],
          'client_label': 'CLI station',
          'kind': 'cli_device',
        };
      case 'account_flow_approve':
        return true;
      case 'account_resolve_device_secret':
        return {'ticket': 42};
      default:
        throw StateError('Unexpected operation ${r['operation']}');
    }
  }

  Iterable<AccountData> named(String name) =>
      calls.where((e) => e['operation'] == 'account_$name');

  Future<void> open({bool login = false}) async {
    signedIn = login;
    addTearDown(account.dispose);
    await account.selectOrigin('$origin/');
  }
}

Widget _app(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: buildNexDeskTheme(brightness),
      home: Scaffold(body: Center(child: child)),
    );

Widget _card(_Api api) =>
    _app(SizedBox(width: 206, child: AccountCard(api.account)));

Future<void> tap(WidgetTester t, String text) async {
  final finder = find.text(text).last;
  await t.ensureVisible(finder);
  await t.tap(finder);
  // An in-flight bind keeps its progress indicator active behind the
  // transfer confirmation dialog.
  if (text == '一键绑定本机') {
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
  } else {
    await t.pumpAndSettle();
  }
}

Future<void> field(WidgetTester t, String name, String value) async {
  await t.enterText(find.byKey(ValueKey('account-$name')), value);
}

void main() {
  testWidgets(
    'guest opens no network session or modal, closed registration still allows login',
    (t) async {
      final api = _Api()..registration = 'closed';
      await api.open();
      await t.pumpWidget(_card(api));
      expect(api.calls.single['operation'], 'account_status');
      expect(find.byType(NdModal), findsNothing);
      await tap(t, '登录账号 · 跨端同步设备');
      expect(find.text('当前目录已关闭注册。'), findsOneWidget);
      expect(find.text('注册账号'), findsNothing);
      await field(t, 'email', 'desk@example.test');
      await field(t, 'password', 'login-test');
      await tap(t, '登录');
      expect(find.text('专业版'), findsOneWidget);
      expect(api.named('watch_start'), hasLength(1));
      await tap(t, '小林');
      expect(find.text('已绑定 1 / 50'), findsOneWidget);
      expect(find.text('AI 权益已开启'), findsOneWidget);
      await tap(t, '退出登录');
      expect(api.named('watch_stop'), hasLength(1));
      expect(find.text('登录账号 · 跨端同步设备'), findsOneWidget);
    },
  );

  for (final mode in ['open', 'invite']) {
    testWidgets('$mode signup and approval require explicit confirmation', (
      t,
    ) async {
      final api = _Api()..registration = mode;
      await api.open();
      await t.pumpWidget(_card(api));
      await tap(t, '登录账号 · 跨端同步设备');
      await tap(t, '注册账号');
      expect(
        find.text('邀请码'),
        mode == 'invite' ? findsOneWidget : findsNothing,
      );
      await field(t, 'email', 'desk@example.test');
      await field(t, 'name', '小林');
      await field(t, 'password', 'login-test');
      if (mode == 'invite') {
        await tap(t, '注册并登录');
        expect(api.named('register'), isEmpty);
        await field(t, 'invite', 'TEST');
      }
      await tap(t, '注册并登录');
      expect(
        api.named('register').single['invite_code'],
        mode == 'invite' ? 'TEST' : null,
      );
      await tap(t, '小林');
      await tap(t, '批准其他设备登录');
      await field(t, 'code', 'abcd2345');
      await tap(t, '查询设备');
      expect(find.text('CLI station'), findsOneWidget);
      expect(api.named('flow_approve'), isEmpty);
      await tap(t, '确认批准');
      final approved = api.named('flow_approve').single;
      expect(approved['user_code'], 'ABCD-2345');
      expect(approved['code_id'], 'flow');
    });
  }

  testWidgets(
    'binding encrypts only when selected and never transfers without confirmation',
    (t) async {
      final api = _Api()..conflict = true;
      await api.open(login: true);
      await t.pumpWidget(
        _app(
          HostBindingBar(account: api.account, deviceId: id, security: true),
          brightness: Brightness.dark,
        ),
      );
      await t.pumpAndSettle();
      expect(t.widget<NdCheckbox>(find.byType(NdCheckbox)).value, isTrue);
      await tap(t, '一键绑定本机');
      expect(
        api.named('bind_current_host').single['sync_unattended_password'],
        true,
      );
      await tap(t, '取消');
      expect(api.named('bind_current_host'), hasLength(1));
      await tap(t, '同时加密同步无人值守密码至云金库');
      await tap(t, '一键绑定本机');
      await tap(t, '确认转移');
      expect(api.named('bind_current_host').last['force_transfer'], true);
      expect(
        api.named('bind_current_host').last['sync_unattended_password'],
        false,
      );
      expect(find.textContaining('已绑定到当前账号'), findsOneWidget);
      await tap(t, '解除绑定');
      await tap(t, '确认解绑');
      expect(find.text('一键绑定本机'), findsOneWidget);
    },
  );

  testWidgets(
    'cloud and history merge within one origin, preserving local trust and both connection actions',
    (t) async {
      t.view.physicalSize = const Size(1040, 850);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final api = _Api();
      api.devices.addAll([
        cloud,
        {
          ...cloud,
          'device_id': '123456780',
          'alias': '云端新机',
          'has_vault': false,
        },
      ]);
      await api.open(login: true);
      await api.account.refresh();
      final local = RecentDevice.fromDirectory({
        'device': id,
        'origin': origin,
        'remembered': true,
        'label': '旧别名',
        'identity': 'local-pin',
      });
      final other = RecentDevice.fromDirectory({
        'device': id,
        'origin': 'https://other.example',
        'label': '另一目录',
      });
      final rows = api.account.merge([local, other]);
      expect(rows, hasLength(3));
      expect(rows.first.identity, 'local-pin');
      expect(rows.first.remembered, isTrue);
      expect(rows.first.group, '工作组');
      expect(rows.first.hostOs, 'Windows');
      expect(rows[1], same(other));
      expect(rows.last.identity, isNull);
      final modes = <DeviceConnectionMode>[];
      await t.pumpWidget(
        _app(
          ListenableBuilder(
            listenable: api.account,
            builder: (_, _) => DevicesPage(
              host: null,
              account: api.account,
              devices: [local],
              presence: (_) => false,
              canRequestFiles: true,
              onAdd: () {},
              onAction: (_, _) {},
              onConnect: (d, m) => modes.add(m),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('云端新机'), findsOneWidget);
      expect(find.text('书房'), findsOneWidget);
      await tap(t, '书房');
      expect(find.text('云同步'), findsOneWidget);
      expect(find.text('已加密免密'), findsOneWidget);
      expect(find.text('工作组'), findsOneWidget);
      await tap(t, '远程控制');
      await tap(t, '文件传输');
      expect(modes, [DeviceConnectionMode.control, DeviceConnectionMode.files]);
      await tap(t, '编辑云备注与分组');
      await t.enterText(find.byType(TextField).last, '设计组');
      await tap(t, '保存');
      expect(api.named('patch_device').single['group_name'], '设计组');
      expect(await api.account.resolve(api.account.device(origin, id)!), 42);
    },
  );

  testWidgets(
    'presence, origin changes and ban cannot leak state or revive a stopped subscription',
    (t) async {
      final api = _Api();
      api.devices.add(cloud);
      await api.open(login: true);
      await t.pumpWidget(_card(api));
      await t.pumpAndSettle();
      api.streams[1]!.complete({'type': 'connected'});
      await t.pumpAndSettle();
      expect(api.account.online, isTrue);
      api.pendingSnapshot = Completer<Object?>();
      final pending = api.account.refresh();
      api.streams[1]!.complete({
        'type': 'device_presence',
        'device_id': id,
        'online': false,
      });
      await t.pumpAndSettle();
      api.streams[1]!.complete({
        'type': 'account_updated',
        'plan_tier': 'free',
        'ai_enabled': false,
      });
      await t.pumpAndSettle();
      api.pendingSnapshot!.complete({
        'user': profile,
        'devices': [cloud],
      });
      await pending;
      api.pendingSnapshot = null;
      expect(api.account.plan, '免费版');
      expect(api.account.device(origin, id)!.online, isFalse);
      api.devices.clear();
      api.streams[1]!.complete({
        'type': 'device_binding_changed',
        'device_id': id,
        'action': 'unbind',
      });
      await t.pumpAndSettle();
      expect(api.account.device(origin, id), isNull);
      await api.account.selectOrigin('https://other.example');
      await t.pumpAndSettle();
      expect(api.account.signedIn, isFalse);
      expect(api.account.merge([]), isEmpty);
      expect(api.named('watch_stop').single['origin'], origin);
      await api.account.selectOrigin(origin);
      await t.pumpAndSettle();
      api.streams[2]!.complete({'type': 'account_updated', 'status': 'banned'});
      await t.pumpAndSettle();
      expect(api.notices.single, contains('封禁'));
      expect(api.account.signedIn, isFalse);
      expect(api.account.merge([]), isEmpty);
    },
  );

  test(
    'watch reads are isolated from stop, account calls and local requests',
    () async {
      final lanes = <int>[];
      final queue = LocalRequests((lane, r) async {
        lanes.add(lane);
        return null;
      });
      for (final op in [
        'account_watch_next',
        'account_watch_stop',
        'account_login',
        'recent',
      ]) {
        await queue.request({'operation': op});
      }
      expect(lanes, [5, 4, 4, 0]);
    },
  );
}
