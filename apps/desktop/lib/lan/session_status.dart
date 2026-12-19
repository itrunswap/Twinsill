const mediaRecoveryNotice = '画面暂未更新，正在等待原连接恢复…';

/// Only attach a retry button if a fresh attempt is safe and meaningful.
/// Any other case gives a concrete next step without presenting a fake action.
enum FailureAction { close, retry, password, requestAgain, steps }

final class SessionFailure {
  const SessionFailure(
    this.title,
    this.hint, [
    this.action = FailureAction.close,
  ]) : steps = null,
       assert(action != FailureAction.steps);
  const SessionFailure.guide(this.title, this.hint, this.steps)
    : action = FailureAction.steps;
  final String title, hint;
  final FailureAction action;
  final String? steps;

  String get message => hint.isEmpty ? title : '$title。$hint';
}

const _openSettings = '请把两台电脑的「设置 → 网络与代理 → 连接方式」改为「自动」。';
const _displayFailed = '已获允许，暂时看不到画面';

SessionFailure? sessionFailure(
  int status, {
  required bool byId,
  String? nativeCode,
  bool videoEnabled = true,
  bool supportsAuto = true,
}) {
  const retry = FailureAction.retry;
  const setupSteps =
      '1. 两边分别打开邻窗的「设置 → 网络与代理」。\n2. 在「连接方式」中选择双方都能使用的方式，等待保存完成。\n3. 在发起端重新连接。';
  final setup = supportsAuto
      ? _openSettings
      : '请在「设置 → 网络与代理 → 连接方式」为两台电脑选择相同的方式。若没有相同选项，请更新邻窗。';
  if (!videoEnabled && const {7, 34, 35, 36}.contains(status)) {
    return const SessionFailure('文件连接已中断', '请先检查传输记录和接收文件夹，再决定是否重新发送。');
  }
  if (status == 34 || status == 35) {
    final observed = switch (nativeCode) {
      'first_frame_no_packets' => const SessionFailure(
        _displayFailed,
        '还没收到对方的数据。请确认对方的邻窗仍在运行，并检查两边网络。',
        retry,
      ),
      'first_frame_incomplete' => const SessionFailure(
        _displayFailed,
        '画面还没有传完整。请检查两边网络，再试一次。',
        retry,
      ),
      'first_frame_rejected' => const SessionFailure(
        '这台电脑暂时无法显示画面',
        '请确认两边使用相互兼容的邻窗版本。',
      ),
      'first_frame_needs_keyframe' => const SessionFailure(
        _displayFailed,
        '请确认对方仍在共享屏幕，再重新连接。',
        retry,
      ),
      'first_frame_no_output' => const SessionFailure(
        '这台电脑暂时无法显示画面',
        '画面已传到本机，但还没有显示出来。请重新连接。',
        retry,
      ),
      'first_frame_decode_error' ||
      'first_frame_decoder_unavailable' => const SessionFailure.guide(
        '这台电脑暂时无法显示画面',
        '可以在本机关闭「硬解优先」后再试。',
        '1. 在本机打开邻窗的「设置 → 连接设置」。\n2. 关闭「硬解优先」，等待保存完成。\n3. 重新发起远程协助。',
      ),
      'first_frame_closed' => const SessionFailure(
        '打开画面前连接已中断',
        '请确认对方电脑仍在线，再重新连接。',
        retry,
      ),
      'first_frame_activation_failed' => const SessionFailure(
        '暂时无法开始远控',
        '画面已到达，但还没能通知对方。请检查网络后重试。',
        retry,
      ),
      _ => null,
    };
    if (observed != null) return observed;
  }
  return switch (status) {
    1 || 2 || 9 || 11 || 12 => null,
    3 => const SessionFailure('会话已结束。', ''),
    4 => const SessionFailure(
      '无法验证连接密码',
      '请核对密码和大小写。如果对方换过密码，请输入新密码。',
      FailureAction.password,
    ),
    5 => const SessionFailure(
      '这台设备的身份有变化',
      '请先与对方核对设备指纹。确认更换过设备或重新安装后，再移除旧记录并重新连接。',
    ),
    6 when byId => const SessionFailure('暂时联系不上对方电脑', '请检查两边网络，稍后再试。', retry),
    6 => const SessionFailure('无法通过局域网连接', '请核对对方的地址和端口，并确认对方允许局域网连接。', retry),
    15 => const SessionFailure('对方暂不支持这种连接', '请核对设备信息，并确认双方使用兼容的邻窗版本。'),
    8 => const SessionFailure('对方电脑或连接服务正忙', '请稍等一会儿再连接。', retry),
    10 => const SessionFailure('这次连接没有获得允许', '请和对方确认是否收到了请求。'),
    13 => const SessionFailure('本次共享已结束', '如需继续，请先联系对方，再发起新的连接。'),
    14 => const SessionFailure(
      '无法使用已保存的密码',
      '请手动输入连接密码。',
      FailureAction.password,
    ),
    16 => const SessionFailure('对方暂时无法共享屏幕', '请对方确认要共享的显示器可用，并检查屏幕共享权限。'),
    17 => const SessionFailure('对方电脑暂时不在线', '请确认对方电脑已开机、联网，并打开了邻窗。', retry),
    18 => const SessionFailure('暂时联系不上连接服务', '请检查本机网络或稍后重试。', retry),
    19 => const SessionFailure(
      '帮助两台电脑连接的服务暂时不可用',
      '请稍后重试。如果一直失败，请把问题详情发给管理员。',
      retry,
    ),
    20 => const SessionFailure('本机暂时无法验证设备身份', '请解锁本机的系统凭据库，再试一次。', retry),
    21 => const SessionFailure(
      '本机暂时无法读取密码',
      '请解锁系统凭据库，或手动输入连接密码。',
      FailureAction.password,
    ),
    22 => const SessionFailure('当前版本与连接服务不兼容', '请将两台电脑上的邻窗都更新到新版本。'),
    23 => SessionFailure.guide('两端的连接方式不匹配', setup, setupSteps),
    24 || 25 => SessionFailure.guide('当前版本不支持所选连接方式', setup, setupSteps),
    26 => const SessionFailure('对方电脑暂时无法使用这种连接方式', '请更新两端版本，并请对方检查共享显示器。'),
    27 || 28 || 29 || 30 || 32 || 33 =>
      byId
          ? const SessionFailure(
              '两台电脑暂时连不上',
              '请确认两边网络正常，再试一次。仍然失败时，可换个网络试试。',
              retry,
            )
          : const SessionFailure(
              '局域网连接没有成功',
              '请核对对方的地址，并确认两台电脑能在当前网络中互相访问。',
              retry,
            ),
    31 => const SessionFailure(
      '两台电脑支持的画面格式不同',
      '请把两边的「设置 → 连接设置 → 编码格式」改为「自动」后再试。',
    ),
    34 => const SessionFailure(_displayFailed, '请确认对方仍在共享屏幕，再重新连接。', retry),
    35 => const SessionFailure('暂时无法打开画面', '请确认对方仍在共享屏幕，并检查两边网络。', retry),
    36 => const SessionFailure('连接中断，暂时无法恢复', '请检查两边网络，再重新连接。', retry),
    37 => const SessionFailure('无法读取本机的连接设置', '请打开「设置 → 网络与代理」检查保存状态。'),
    38 => const SessionFailure(
      '对方暂时没有可共享的显示器',
      '请对方在「设置 → 连接设置 → 高级设置」刷新并选择显示器。',
    ),
    39 => const SessionFailure(
      '对方正在使用系统选屏窗口',
      '请对方在「设置 → 连接设置 → 高级设置」选择具体显示器。',
    ),
    40 => const SessionFailure('对方 Mac 的系统版本较低', '请升级至 macOS 12.3 或更高版本。'),
    41 => const SessionFailure('对方的画面设置与当前连接方式不兼容', '请对方在「设置 → 连接设置」打开「硬编优先」。'),
    42 => const SessionFailure(
      '对方的画面格式与当前连接方式不兼容',
      '请对方在「设置 → 连接设置」将编码格式改为自动。',
    ),
    43 => const SessionFailure('无法确认对方的连接信息', '请确认两端的邻窗版本兼容，并检查网络连接。'),
    44 => const SessionFailure.guide(
      '对方的 Mac 尚未允许共享屏幕',
      '请对方在 Mac 的「隐私与安全性 → 录屏与系统录音」中允许邻窗。',
      '1. 请对方点击邻窗首页的「待授权」，开启屏幕录制。\n2. 授权后会自动生效。如有正在进行的会话，请等会话结束后重试。',
    ),
    45 => const SessionFailure(
      '对方的共享目录不可用',
      '请对方在「设置 → 安全与授权 → 来访权限 → 文件访问范围」检查指定文件夹。',
    ),
    46 => const SessionFailure(
      '文件没能保存',
      '对方的文件接收目录不可用。请对方在「设置 → 基本设置 → 文件接收位置」选择可写的文件夹。',
    ),
    47 => const SessionFailure(
      '对方已禁用这项文件操作',
      '请对方在「设置 → 安全与授权 → 来访权限」检查「允许文件传输」和文件访问范围。',
    ),
    48 => const SessionFailure(
      '对方仅允许已授权的可信设备访问',
      '请对方检查「安全与授权」中的连接确认方式和可信设备权限。',
    ),
    49 => const SessionFailure('对方拒绝了本次文件请求', '可以先联系对方，确认方便后再发送。'),
    50 => const SessionFailure(
      '还没收到对方确认',
      '文件请求已超时。请提醒对方查看邻窗里的请求。',
      FailureAction.requestAgain,
    ),
    51 => const SessionFailure('对方未能确认文件接收方式', '请确认两端版本均支持直接收件后重试。'),
    52 => const SessionFailure('对方拒绝了这次连接', '可以先联系对方，确认方便后再连接。'),
    53 => const SessionFailure(
      '还没收到对方确认',
      '请提醒对方查看邻窗里的连接请求。',
      FailureAction.requestAgain,
    ),
    56 => const SessionFailure('连接请求过于频繁', '请等待一段时间后再连接，避免连续重试。'),
    57 => const SessionFailure('连接服务尚未就绪', '请等待设备目录恢复后重试。', retry),
    58 => const SessionFailure('暂时无法转发连接请求', '连接服务或被控端暂不可用，请稍后重试。', retry),
    55 => SessionFailure.guide(
      '当前网络无法通过 UDP 连接',
      supportsAuto
          ? '此服务提供 TCP 或 TLS 中继。请将双方的「连接方式」设为「自动」或「仅 WebRTC」。'
          : '此服务提供 TCP 或 TLS 中继。请确认双方支持并启用 WebRTC。',
      setupSteps,
    ),
    54 => const SessionFailure('已阻止局域网配对降级', '此设备曾使用新版配对协议。请核对设备地址、对方版本及网络环境。'),
    _ => const SessionFailure('暂时无法建立连接', '请检查两边的邻窗是否正常运行，再重新连接。', retry),
  };
}

String? sessionError(
  int status, {
  required bool byId,
  String? nativeCode,
  bool videoEnabled = true,
  bool supportsAuto = true,
}) => sessionFailure(
  status,
  byId: byId,
  nativeCode: nativeCode,
  videoEnabled: videoEnabled,
  supportsAuto: supportsAuto,
)?.message;

String sessionProgress(
  int status, {
  String? nativeStage,
  bool videoEnabled = true,
  bool sending = false,
}) {
  final opening = videoEnabled
      ? '正在打开画面…'
      : sending
      ? '正在发送…'
      : '正在打开文件夹…';
  return switch (status) {
    2 => opening,
    9 => switch (nativeStage) {
      'accepted' => '正在连接…',
      'ice_selected' || 'first_frame_wait' || 'first_frame_decoded' => opening,
      _ => '正在验证连接…',
    },
    11 => '连接已中断，正在恢复…',
    12 => '等待确认设备身份',
    _ => '正在寻找设备…',
  };
}

/// Never interpolate OS/native error text, host names, paths or IDs. The same
/// allowlisted fields feed both the user-facing details and the local export.
Map<String, Object> connectionDiagnostics({
  required int status,
  required bool byId,
  required bool videoEnabled,
  required bool sending,
  required bool relayOnly,
  required int attempt,
  String? code,
  String? engine,
  String? path,
}) {
  const reasons = {
    'first_frame_no_packets',
    'first_frame_incomplete',
    'first_frame_rejected',
    'first_frame_needs_keyframe',
    'first_frame_no_output',
    'first_frame_decode_error',
    'first_frame_decoder_unavailable',
    'first_frame_closed',
    'first_frame_activation_failed',
  };
  return {
    '操作': videoEnabled
        ? '远程协助'
        : sending
        ? '发送文件'
        : '浏览文件',
    '方式': byId ? '设备 ID' : '局域网',
    '阶段': switch (status) {
      4 || 5 || 14 || 20 || 21 || 54 => '验证身份',
      10 || 47 || 48 || 49 || 50 || 52 || 53 => '对方授权',
      17 || 18 || 56 || 57 => '寻找设备',
      58 => '转发请求',
      27 || 28 || 29 || 30 || 32 || 33 || 19 || 55 => '连接线路',
      34 || 35 => videoEnabled ? '打开画面' : '打开文件',
      36 || 13 => '恢复连接',
      16 || 38 || 39 || 40 || 41 || 42 || 44 => '屏幕共享',
      45 || 46 || 51 => '文件访问',
      _ => '建立连接',
    },
    '错误码': 'ND-${status.toString().padLeft(3, '0')}',
    if ((status == 34 || status == 35) && reasons.contains(code)) '原因': code!,
    '尝试序号': attempt.clamp(1, 9999),
    '连接方式': switch (engine) {
      'native-udp-v1' || 'native_udp' => 'Native UDP',
      'webrtc' => 'WebRTC',
      _ => '尚未确定',
    },
    '实际线路': switch (path) {
      'direct' => '直连',
      'relay' => '中继',
      _ => '尚未确定',
    },
    if (byId && relayOnly) '线路限制': '仅中继',
  };
}
