const mediaRecoveryNotice = '画面暂未更新，正在等待原连接恢复…';
const _switchToWebRtc = '可在两端的「设置 → 网络与代理」手动切换为 WebRTC。';

String _networkHint(bool byId) =>
    byId ? '请检查两端的 UDP 网络和 ID 服务的 TURN 中继。' : '请检查两端的局域网连接和 UDP 防火墙规则。';

// Codes come from this viewer's local decoder. Never display arbitrary native
// error text, and don't infer a remote crash from packet counts.
String? _firstFrameIssue(String? code) => switch (code) {
  'first_frame_no_packets' =>
    'Native UDP 已选定线路，但未收到通过验证的数据包。请确认被控端仍在运行，并检查两端网络。',
  'first_frame_incomplete' => 'Native UDP 已收到数据包，尚未收到完整视频帧。请检查被控端的屏幕共享和网络连接。',
  'first_frame_rejected' => '收到的视频帧格式不可用。请核对两端版本和编码设置。',
  'first_frame_needs_keyframe' => '未收到可用的视频关键帧。请检查网络后重新连接。',
  'first_frame_no_output' => '已收到视频帧，但本机未能及时解出可用首帧。请检查本机解码设置后重试。',
  'first_frame_decode_error' => '本机解码首帧时出错。可在「设置 → 连接设置」关闭「硬解优先」后重试。',
  'first_frame_decoder_unavailable' => '本机视频解码器不可用。请检查系统解码支持，或关闭「硬解优先」后重试。',
  'first_frame_closed' => '获取首帧前 Native UDP 接收通道已关闭。请检查被控端接收状态及两端网络。',
  'first_frame_activation_failed' => '已解码首帧，但控制通道未能发送启动确认。请重新连接。',
  _ => null,
};

String? sessionError(
  int status, {
  required bool byId,
  String? nativeCode,
}) => switch (status) {
  1 || 2 || 9 || 11 || 12 => null,
  3 => '会话已结束。',
  4 => '配对失败，请核对连接密码。',
  5 => '设备指纹已变化。请先核对被控电脑，再移除近期连接中的旧记录并重新连接。',
  6 => byId ? '未能完成 ID 连接。请检查两端网络和 ID 服务后重试。' : '无法连接。请检查被控电脑的 IP 直连设置、地址和端口。',
  8 => byId ? 'ID 连接服务或被控端正忙，请稍后重试。' : '被控端正在处理其他连接，请稍后重试。',
  10 => '被控端未授权或确认超时。请检查对方的接入方式和可信设备授权。',
  13 => '共享已停止，或重连授权已过期。',
  14 => '没有可读的已保存密码，请手动输入。',
  15 => '该端口未提供桌面互控。请核对被控电脑分享的 IP 和端口。',
  16 => '采集源已关闭或系统权限不可用。',
  17 => '目标设备未连接到此 ID 服务。请确认被控电脑已唤醒、邻窗 Twinsill 正在运行，并使用相同的 ID 服务。',
  18 => 'ID 服务或信令连接未响应。请检查两端网络和自托管 HTTPS 地址，再重试。',
  19 => '当前 ID 会话需要 TURN 中继，但未找到可用的中继。请检查 ID 服务的 TURN 配置，或在设置中关闭仅通过 TURN 中继。',
  20 => '无法读取或创建本机设备授权。请在已登录的桌面会话中重试，并检查系统凭据库。',
  21 => '本机凭据库暂时不可用。请解锁凭据库或手动输入连接密码。',
  22 => '当前 ID 服务要求两端支持认证后的中继。请更新主控端和被控端的邻窗 Twinsill。',
  23 => '两端的传输引擎不匹配。请在「设置 → 网络与代理」为两台设备选择同一个引擎。',
  24 => '本机或被控端的当前版本未启用 WebRTC。请安装支持 WebRTC 的版本，或在两端选择 Native UDP。',
  25 => '本机平台不支持 Native UDP。$_switchToWebRtc',
  26 => '被控端未能启用 Native UDP。请更新两端版本，检查被控端的共享显示器和编码设置。$_switchToWebRtc',
  27 => '本机收集 Native UDP 候选失败。${_networkHint(byId)}',
  28 => '本机收集 Native UDP 候选超时。${_networkHint(byId)}',
  29 => '被控端未能收集 Native UDP 候选。${_networkHint(byId)}',
  30 => '被控端未提供可用的 Native UDP 候选地址。${_networkHint(byId)}',
  31 => '两端没有可用的共同 Native UDP 编解码器。$_switchToWebRtc',
  32 => 'Native UDP 的 ICE 建连超时。${_networkHint(byId)}',
  33 => 'Native UDP 的 ICE 建连失败。${_networkHint(byId)}',
  34 =>
    _firstFrameIssue(nativeCode) ??
        'Native UDP 等待首帧超时。请确认被控端仍在运行、屏幕可共享，并检查两端网络。',
  35 => _firstFrameIssue(nativeCode) ?? 'Native UDP 媒体通道启动失败。请检查两端的连接状态和诊断记录。',
  36 => 'Native UDP 会话断开，重连未能恢复。$_switchToWebRtc',
  37 => '无法读取本机传输引擎设置。请打开「设置 → 网络与代理」检查保存状态。',
  38 => '被控端没有可共享的显示器。请检查录屏权限，在「设置 → 安全与授权」刷新并选择显示器。',
  39 => '被控端正在使用系统选屏窗口。请在被控端「设置 → 安全与授权 → 初始共享显示器」选择具体显示器，或在两端改用 WebRTC。',
  40 => '被控端使用 Native UDP 共享屏幕需要 macOS 12.3 或更高版本。$_switchToWebRtc',
  41 => '被控端设置了强制软编。请在被控端「设置 → 连接设置」打开硬编优先。',
  42 => 'Native UDP 不支持 VP8。请在被控端「设置 → 连接设置」将编码格式改为自动或 H.264。',
  43 => '未收到有效的 Native UDP 协商响应。请确认两端版本兼容，使用设备 ID 时还需检查目录服务。',
  44 => '被控 Mac 尚未授权录屏。请在 Mac 的「系统设置 → 隐私与安全性」允许邻窗录制屏幕，返回应用后刷新显示器列表。',
  45 => '对方的共享目录未设置或不可用。请对方在「设置 → 安全与授权 → 远程文件管理 → 高级设置」检查共享目录。',
  46 => '对方的文件接收目录不可用。请对方在「设置 → 基本设置 → 文件接收位置」选择可写的文件夹。',
  47 => '对方已禁用所请求的文件操作。请对方在「设置 → 安全与授权」检查「允许接收文件」或「远程文件管理」。',
  48 => '对方仅允许可信设备按原授权访问，无法接受新的文件申请。请对方检查「安全与授权」中的接入审批策略和可信设备权限。',
  49 => '对方已拒绝本次文件传输请求。',
  50 => '等待对方确认文件传输超时。请联系对方后重试。',
  51 => '对方未能确认仅收件模式。请确认两端版本均支持直接收件后重试。',
  _ => '视频或控制通道未能建立。',
};

String sessionProgress(
  int status, {
  String? nativeStage,
  bool videoEnabled = true,
}) => switch (status) {
  2 => '正在打开远程桌面窗口…',
  9 => switch (nativeStage) {
    'accepted' => '被控端已允许连接，正在选择 Native UDP 线路…',
    'ice_selected' ||
    'first_frame_wait' ||
    'first_frame_decoded' when !videoEnabled => '已选定 Native UDP 线路，正在建立文件通道…',
    'ice_selected' => '已选定 Native UDP 线路，正在启动视频通道…',
    'first_frame_wait' => '已选定 Native UDP 线路，等待解码首帧…',
    'first_frame_decoded' => '首帧已解码，正在启动远程桌面…',
    _ => '等待被控端授权…',
  },
  11 => '连接已中断，正在恢复…',
  12 => '等待确认设备身份',
  _ => '正在验证密码并建立连接…',
};
