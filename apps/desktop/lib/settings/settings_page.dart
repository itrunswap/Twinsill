import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../assist/connection_mode_menu.dart';
import '../assist/mac_permission_panel.dart';
import '../connection/desktop_maintenance.dart' show TrustedDevicesDialog;
import '../connection/desktop_settings.dart';
import '../connection/directory_origin.dart';
import '../connection/settings_section.dart';
import '../connection/session_permissions.dart';
import '../connection/transport_engine.dart';
import '../connection/video_quality.dart';
import '../lan/host_controller.dart';
import '../lan/native_collaboration.dart';
import '../lan/native_desktop.dart';
import '../lan/remote_modifiers.dart';
import '../lan/remote_surface.dart' show SurfaceScale;
import '../preview/native_preview.dart';
import '../transfer/local_directories.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'planned_features.dart';
import 'workspace_preferences.dart';

part 'settings_controls.dart';
part 'settings_editors.dart';
part 'settings_general.dart';
part 'settings_receiver.dart';

enum SettingsCategory {
  general('基本设置', NdGlyph.settings),
  appearance('外观与显示', NdGlyph.palette),
  display('连接设置', NdGlyph.desktop),
  input('键鼠与快捷键', NdGlyph.keyboard),
  security('安全与授权', NdGlyph.key),
  network('网络与代理', NdGlyph.lan);

  const SettingsCategory(this.label, this.glyph);
  final String label;
  final NdGlyph glyph;
}

class SettingsPage extends StatelessWidget {
  static const _menuWidth = 184.0;
  static const _contentWidth = 880.0;

  const SettingsPage({
    super.key,
    required this.category,
    required this.onCategory,
    required this.preferences,
    required this.host,
    required this.saving,
    required this.onSave,
    required this.onReceiverChanged,
    required this.onResetPresets,
    required this.onSaveProxy,
    required this.onTemporaryPassword,
    this.suggestedDirectory,
    this.onCancelDirectory,
    this.onAppearanceChanged,
    this.appearanceSaving,
    this.openDirectory = openLocalDirectory,
  });

  final SettingsCategory category;
  final ValueChanged<SettingsCategory> onCategory;
  final WorkspacePreferences preferences;
  final HostController? host;
  final bool saving;
  final Future<void> Function(WorkspacePreferences) onSave;
  final Future<void> Function(DesktopSettings) onReceiverChanged;
  final VoidCallback onResetPresets, onTemporaryPassword;
  final VoidCallback? onCancelDirectory;
  final Future<void> Function(WorkspacePreferences)? onAppearanceChanged;
  final bool? appearanceSaving;
  final String? suggestedDirectory;
  final Future<bool> Function(Map<String, Object?>, String?) onSaveProxy;
  final DirectoryOpener openDirectory;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(NdSpace.xxl, NdSpace.xl, NdSpace.xxl, 0),
    child: Align(
      alignment: AlignmentDirectional.topStart,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: _menuWidth + NdSpace.lg + _contentWidth,
        ),
        child: _content(context),
      ),
    ),
  );

  Widget _content(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: NdSpace.md,
    children: [
      Row(
        spacing: NdSpace.sm,
        children: [
          Expanded(
            child: Text(
              '设置',
              style: NdTextStyle.title.copyWith(color: context.nd.text),
            ),
          ),
          if (host?.hasDeferredSettings == true)
            const Tooltip(
              message: '更改将在当前来访会话结束后应用。',
              child: NdBadge('待生效', tone: NdBadgeTone.amber),
            ),
          NdButton(
            glyph: NdGlyph.refresh,
            onPressed: saving ? null : () => _restore(context),
            child: const Text('恢复默认设置'),
          ),
        ],
      ),
      if (suggestedDirectory != null)
        NdCard(
          padding: const EdgeInsets.all(NdSpace.sm),
          child: Row(
            spacing: NdSpace.sm,
            children: [
              const Expanded(
                child: Text('确认切换 ID 服务后继续连接。', style: NdTextStyle.body),
              ),
              NdButton(
                variant: NdButtonVariant.ghost,
                onPressed: onCancelDirectory,
                child: const Text('取消切换'),
              ),
            ],
          ),
        ),
      Expanded(child: _layout()),
    ],
  );

  Widget _layout() => LayoutBuilder(
    builder: (context, size) {
      final compact = size.maxWidth < 552;
      final menu = NdCard(
        padding: const EdgeInsets.all(NdSpace.sm),
        child: compact
            ? Wrap(
                spacing: NdSpace.xs,
                runSpacing: NdSpace.xs,
                children: _categories(compact),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: NdSpace.xs,
                children: _categories(compact),
              ),
      );
      final networkVisible = category == SettingsCategory.network;
      final main = Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: !networkVisible,
            child: ExcludeFocus(
              excluding: !networkVisible,
              child: TickerMode(
                enabled: networkVisible,
                child: _section(context, SettingsCategory.network),
              ),
            ),
          ),
          if (!networkVisible) _section(context, category),
        ],
      );
      return compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                menu,
                const SizedBox(height: NdSpace.md),
                Expanded(child: main),
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: _menuWidth, child: menu),
                const SizedBox(width: NdSpace.lg),
                Expanded(child: main),
              ],
            );
    },
  );

  Widget _section(BuildContext context, SettingsCategory section) =>
      SingleChildScrollView(
        key: PageStorageKey(section),
        padding: const EdgeInsets.only(bottom: NdSpace.xxl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _groups(context, section),
        ),
      );

  List<Widget> _categories(bool compact) => [
    for (final item in SettingsCategory.values)
      NdButton(
        key: ValueKey('settings-category-${item.name}'),
        variant: NdButtonVariant.navigation,
        size: compact ? NdButtonSize.sm : NdButtonSize.md,
        expand: !compact,
        active: item == category,
        glyph: item.glyph,
        onPressed: () => onCategory(item),
        child: Text(item.label, overflow: TextOverflow.ellipsis),
      ),
  ];

  List<Widget> _groups(BuildContext context, SettingsCategory section) {
    final host = this.host;
    final video = preferences.videoQuality();
    final config = host?.settingsDraft;
    final canApply =
        !saving &&
        host != null &&
        !host.loading &&
        !host.applying &&
        config != null;
    return switch (section) {
      SettingsCategory.general => [
        _BackgroundSettings(
          preventSleep: _row(
            '防止电脑休眠',
            NativeDesktop.supportsPreventSleep
                ? '强烈建议开启，避免因系统休眠导致无法远程连接'
                : '当前系统不支持应用级防休眠。',
            NdSwitch(
              key: const ValueKey('settings-prevent-sleep'),
              value:
                  NativeDesktop.supportsPreventSleep &&
                  preferences.preventSleep,
              label: '防止电脑休眠',
              onChanged: saving || !NativeDesktop.supportsPreventSleep
                  ? null
                  : (value) =>
                        _set(WorkspacePreferences.preventSleepKey, value),
            ),
          ),
        ),
        _DownloadFolderSettings(
          directory: config?.downloadRoot ?? '',
          openDirectory: openDirectory,
          onChangeDirectory: canApply
              ? (path) => onReceiverChanged(
                  host.settingsDraft.withLanListener(downloadRoot: path),
                )
              : null,
          autoOpen: preferences.autoOpenDownloadDir,
          onAutoOpen: saving
              ? null
              : (value) =>
                    _set(WorkspacePreferences.autoOpenDownloadDirKey, value),
        ),
      ],
      SettingsCategory.appearance => _appearanceSettings(context),
      SettingsCategory.display => [
        _group('全局连接设置', '为新会话配置默认窗口与单设备预设', [
          _toggle(
            '默认远控界面展示',
            '新会话在窗口模式或全屏模式打开。',
            'fullscreen',
            selector: const ['窗口模式', '全屏模式'],
          ),
          _row(
            '记住上次连接预设',
            '复用在该设备的会话中确认过的显示和画质偏好。',
            Wrap(
              spacing: NdSpace.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                NdButton(
                  variant: NdButtonVariant.ghost,
                  onPressed: saving ? null : onResetPresets,
                  child: const Text('还原配置'),
                ),
                NdSwitch(
                  value: preferences.rememberPresets,
                  label: '记住上次连接预设',
                  onChanged: saving
                      ? null
                      : (value) => _set('remember_presets', value),
                ),
              ],
            ),
          ),
        ]),
        _group('常规设置', '传输画质、分辨率和声音', [
          _select<int>(
            '画质模式',
            '平衡画质与流畅度，更高画质会占用更多带宽。',
            'quality',
            preferences.get<int>('quality') ?? 0,
            {
              for (final preset in SessionQualityPreset.values)
                preset.index: preset == SessionQualityPreset.automatic
                    ? '自动（推荐）'
                    : preset.label,
            },
          ),
          _toggle(
            '画面窗口适配',
            '自动适应窗口会等比缩放完整画面，原始比例按本机物理像素 1:1 显示。',
            'actual_pixels',
            selector: [SurfaceScale.fit.label, SurfaceScale.original.label],
          ),
          _select<int>(
            '画面帧率',
            '自动时由被控端确定上限。实际帧率还取决于网络和设备性能。',
            'fps',
            video.fps,
            VideoQuality.frameRateOptions(video.fps),
          ),
          _toggle(
            '屏幕分辨率',
            '跟随被控使用原始分辨率，自适应本机匹配当前显示器。',
            'match_local_resolution',
            selector: const ['跟随被控', '自适应本机'],
          ),
          _toggle('极速刷新模式', '优先传输实时画面以降低延迟，开启后暂停静帧无损。', 'low_latency'),
          _upcoming(PlannedFeature.localMute),
          _toggle(
            '本机播放被控声音',
            '获得音频授权后，被控端的声音将传输至本机播放。',
            'play_sound',
            fallback: true,
          ),
          _toggle(
            '真彩模式（4:4:4）',
            '两端支持时提供 4:4:4 全色度色彩，让文字与细线更清晰。',
            'chroma_444',
            fallback: preferences.get<int>('quality') != 1,
          ),
          _upcoming(PlannedFeature.virtualDisplay),
        ]),
        _group('安全与交互', '远控期间的本地操作偏好', [
          _upcoming(PlannedFeature.privacyScreen),
          _toggle(
            '同步剪贴板',
            '聚焦时自动同步新文本（最多 1 MiB）。在 Windows 和 macOS 间可按需复制粘贴图片（最多 8 MiB）。',
            'clipboard',
            fallback:
                (config?.permissions.outgoing.capabilities ?? 0) &
                    CollaborationCapability.clipboard.bit !=
                0,
          ),
          _toggle(
            '缩放鼠标',
            '根据被控画面和本机 DPI 调整光标大小，让高分屏下的指针更易辨认。',
            WorkspacePreferences.scaleCursorKey,
            fallback: true,
          ),
        ]),
        _group('高级设置', '编码、解码、渲染与带宽', [
          _row(
            '固定帧率',
            video.fps == 0 ? '画面帧率为自动。选择具体帧率后可开启。' : '开启后静止画面也按所选帧率发送，关闭后自动调整。',
            NdSwitch(
              value: video.fixedFps,
              label: '固定帧率',
              onChanged: saving || video.fps == 0
                  ? null
                  : (value) => _set('fixed_fps', value),
            ),
          ),
          if (Platform.isWindows || Platform.isMacOS)
            _toggle(
              '渲染加速',
              '使用本机 GPU 进行色彩转换、锐化和缩放。',
              'accelerated_rendering',
              fallback: true,
            ),
          if (config != null) ...[
            _row(
              '编码格式',
              config.usesNativeUdp
                  ? 'Native UDP 由两端协商编码格式。VP8 仅适用于 WebRTC。'
                  : '本机作为被控端时优先使用的格式，由两端协商。',
              NdSelect<DesktopVideoCodec>(
                width: 216,
                value: config.effectiveVideoCodec,
                options: {
                  for (final item in DesktopVideoCodec.values)
                    if (!config.usesNativeUdp || item != DesktopVideoCodec.vp8)
                      item: item.label,
                },
                onChanged: !canApply
                    ? null
                    : (value) {
                        if (value != null) {
                          onReceiverChanged(
                            config.withLanListener(videoCodec: value),
                          );
                        }
                      },
              ),
            ),
            _row(
              '硬编优先',
              config.usesNativeUdp
                  ? 'Native UDP 优先使用硬件编码。切换至 WebRTC 可选择强制软编。'
                  : '本机作为被控端时优先使用显卡硬件编码。',
              NdSwitch(
                value: !config.effectiveSoftwareEncoding,
                label: '硬编优先',
                onChanged: !canApply || config.usesNativeUdp
                    ? null
                    : (value) => onReceiverChanged(
                        config.withLanListener(softwareEncoding: !value),
                      ),
              ),
            ),
          ],
          _toggle(
            '硬解优先',
            '新连接优先使用本机显卡硬件解码，关闭则强制软解。',
            WorkspacePreferences.hardwareDecodeKey,
            fallback: true,
          ),
          _select<int>(
            '带宽限制',
            video.manualBandwidth
                ? '已手动限制带宽。选择「按画质自动」可恢复${video.presetLabel}默认值。'
                : '限制单路远控的最大视频带宽，切换画质时恢复该档默认值。',
            'bandwidth',
            preferences.get<int>('bandwidth') ?? 0,
            {
              0: '按画质自动',
              for (final limit in VideoQuality.bandwidthLimits)
                limit: '$limit Mbps',
            },
          ),
          _row(
            '静帧无损（智能无损）',
            '静止画面自动补回原始无损 RGB 像素，流畅模式或带宽上限低于 4 Mbps 时暂停。',
            const Text('自动'),
          ),
          _slider(
            '锐化调整',
            '增强图像边缘，让缩放后的画面更清晰。100% 保留原始边缘，可调至 0%–300%。',
            'sharpness',
            0,
            300,
            100,
          ),
        ]),
      ],
      SettingsCategory.input => [
        _group('键盘设置', '远控窗口聚焦时生效', [
          _toggle(
            '转发系统组合键',
            '转发应用收到的组合键，先由系统处理的快捷键仍由本机处理。',
            'forward_shortcuts',
            fallback: true,
          ),
          _row(
            '远控中文输入法',
            preferences.unicodeInput
                ? '使用被控端输入法时，在远端选字。使用本机输入法时，在本机选字后将文字发送到远端。'
                : '当前使用被控端输入法。使用本机输入法需先开启下方 Unicode 文本直传。',
            NdSelect<String>(
              width: 216,
              value: preferences.unicodeInput
                  ? preferences.remoteImeMode.name
                  : RemoteImeMode.remote.name,
              options: const {'remote': '使用被控端输入法（推荐）', 'local': '使用本机输入法直输'},
              onChanged: saving || !preferences.unicodeInput
                  ? null
                  : (mode) {
                      if (mode != null) {
                        _set(WorkspacePreferences.remoteImeModeKey, mode);
                      }
                    },
            ),
          ),
          _toggle(
            '本地输入法直传（Unicode）',
            '在已授权的会话中允许使用本机输入法发送文本。',
            WorkspacePreferences.unicodeInputKey,
            fallback: true,
          ),
        ]),
        if (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux)
          _macModifierSettings(),
        if (defaultTargetPlatform == TargetPlatform.macOS)
          _windowsModifierSettings(),
        _ignoredShortcutSettings(context),
        _group('鼠标设置', '调整发送给远端的鼠标事件', [
          _slider('滚轮滚动速度', '设置远端滚动倍率。', 'wheel_speed', 50, 200, 100),
          _toggle('反转滚轮方向', '在自然滚动与传统滚动之间切换。', 'invert_wheel'),
          _toggle('交换鼠标左右键', '交换远端鼠标主键和次键。', 'swap_buttons'),
        ]),
        _group('快捷键设置', '点击快捷键录制。焦点在远控窗口内时生效。', [
          for (final action in SessionShortcut.values)
            _row(
              action.label,
              switch (action) {
                SessionShortcut.wall => '从单屏专注视图返回屏幕墙。',
                SessionShortcut.synchronize => '在专注视图切换屏幕墙的群控同步。',
                SessionShortcut.windowsSecurity => '在已授权的会话中发送该组合键。',
                _ => '在当前远程桌面窗口使用。',
              },
              NdButton(
                onPressed: saving ? null : () => _record(context, action),
                child: Text(preferences.shortcut(action).label),
              ),
            ),
        ]),
      ],
      SettingsCategory.security => _securityGroups(
        context,
        host,
        config ?? const DesktopSettings(),
        canApply,
      ),
      SettingsCategory.network => _networkGroups(host, config, canApply),
    };
  }

  List<Widget> _securityGroups(
    BuildContext context,
    HostController? host,
    DesktopSettings config,
    bool enabled,
  ) {
    final permissions = config.permissions;
    final incoming = permissions.incoming;
    final clipboard = CollaborationCapability.clipboard.bit;
    final receive = CollaborationCapability.fileDrop.bit;
    final fileMask = HostRequest.transferMask;
    final admission = config.approvalPolicy.desktopAdmission;
    final directFiles = config.approvalPolicy == ApprovalPolicy.passwordAccess;
    final asksForManager =
        config.fileManagerRequiresApproval &&
        incoming.capabilities & HostRequest.fileMask != 0;
    final usesDefaults =
        directFiles &&
        incoming.control &&
        incoming.effectiveCapabilities ==
            SessionPermissions.incomingDefault.effectiveCapabilities &&
        config.fileAccessScope == FileAccessScope.fullSystem &&
        !permissions.allowFileChanges &&
        !config.allowShell;
    final filesOn = incoming.capabilities & fileMask != 0;
    final trustedOnly = config.approvalPolicy == ApprovalPolicy.trustedOnly;

    Future<void> setIncoming(bool control, int capabilities) =>
        onReceiverChanged(
          config.withLanListener(
            permissions: DesktopPermissions(
              allowFileChanges:
                  permissions.allowFileChanges &&
                  capabilities & CollaborationCapability.fileWrite.bit != 0,
              outgoing: permissions.outgoing,
              deviceAuthorization: permissions.deviceAuthorization,
              incoming: SessionPermissions(
                control: control,
                capabilities: capabilities,
              ),
            ),
          ),
        );

    Future<void> setCapability(int bits, bool allow) => setIncoming(
      incoming.control,
      allow ? incoming.capabilities | bits : incoming.capabilities & ~bits,
    );

    return [
      _group('验证与接入审批', '验证方式与远程协助页联动。', [
        _VerificationModes(host),
        _row(
          '临时密码',
          '设备 ID 和局域网各有一个六位密码，不会定时失效。使用后可在远程协助页点击刷新，使旧密码失效。',
          NdButton(
            onPressed: enabled ? onTemporaryPassword : null,
            child: const Text('设置临时密码'),
          ),
        ),
        _row(
          '被控接入审批策略',
          config.accessNotice,
          NdSelect<ApprovalPolicy>(
            width: 216,
            value: admission,
            options: {
              for (final item in ApprovalPolicy.values)
                if (item == item.desktopAdmission) item: item.label,
            },
            onChanged: enabled
                ? (value) {
                    if (value != null && value != admission) {
                      onReceiverChanged(
                        config.withLanListener(approvalPolicy: value),
                      );
                    }
                  }
                : null,
          ),
        ),
        if (!usesDefaults)
          _row(
            '使用推荐设置',
            '按密码直接连接，允许键鼠、声音、剪贴板和双向文件传输。保留接收开关和存储路径。',
            NdButton(
              onPressed: !enabled
                  ? null
                  : () async {
                      final ok = await NdModal.show<bool>(
                        context,
                        builder: (context) => NdModal(
                          title: '使用推荐设置？',
                          actions: [
                            NdButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: const Text('取消'),
                            ),
                            NdButton(
                              variant: NdButtonVariant.accent,
                              onPressed: () => Navigator.pop(context, true),
                              child: const Text('应用设置'),
                            ),
                          ],
                          child: const Text(
                            '持有连接密码的人可直接控制本机、同步剪贴板、浏览当前账号可访问的全部目录并收发文件。现有文件管理授权会失效，远程终端和文件通道覆盖、改名、删除将关闭。',
                          ),
                        ),
                      );
                      if (ok == true &&
                          context.mounted &&
                          (host == null ||
                              identical(host.settingsDraft, config))) {
                        await onReceiverChanged(config.recommendedAccess());
                      }
                    },
              child: const Text('使用推荐设置'),
            ),
          ),
        _row(
          '可信设备',
          '可查看和撤销远控、文件管理授权。文件管理设为「每次询问」时无法免确认。',
          NdButton(
            onPressed: enabled && host != null
                ? () => NdModal.show<void>(
                    context,
                    builder: (_) => TrustedDevicesDialog(host: host),
                  )
                : null,
            child: const Text('管理可信设备'),
          ),
        ),
        _receiverToggle(
          '连接时提供本机设备身份',
          '本机作为主控时，向对方提供可识别本机的设备公钥，便于对方单独记住远控或文件权限。下次连接生效。',
          value: permissions.deviceAuthorization,
          onChanged: enabled
              ? (value) => onReceiverChanged(
                  config.withLanListener(
                    permissions: DesktopPermissions(
                      deviceAuthorization: value,
                      allowFileChanges: permissions.allowFileChanges,
                      incoming: incoming,
                      outgoing: permissions.outgoing,
                    ),
                  ),
                )
              : null,
        ),
        _toggle(
          '保存历史连接密码',
          '保存连接成功输入过的密码，下次连接无需再次输入。',
          'save_passwords',
          fallback: true,
        ),
      ]),
      _group('本机被控权限', '接入审批可在下列权限范围内授权。', [
        _receiverToggle(
          '允许远程键鼠控制',
          '关闭后，来访者仅可观看屏幕，无法操作本机键鼠。',
          value: incoming.control,
          onChanged: enabled
              ? (allow) => setIncoming(
                  allow,
                  allow
                      ? incoming.capabilities
                      : incoming.capabilities &
                            ~CollaborationCapability.text.bit,
                )
              : null,
        ),
        _receiverToggle(
          '允许共享系统声音',
          '允许对方收听本机播放的声音。',
          value: incoming.capabilities & CollaborationCapability.audio.bit != 0,
          onChanged: enabled
              ? (on) => setCapability(CollaborationCapability.audio.bit, on)
              : null,
        ),
        _receiverToggle(
          '允许同步剪贴板',
          '同步文字和图片。文件粘贴遵循文件传输设置，关闭同步后仍能拖入文件。',
          value: incoming.capabilities & clipboard != 0,
          onChanged: enabled
              ? (allow) => setCapability(clipboard, allow)
              : null,
        ),
        _receiverToggle(
          '允许接收文件',
          trustedOnly
              ? '仅可信设备模式下暂停独立收件。已信任设备的远控传文件权限可在「可信设备」中撤销。'
              : directFiles
              ? '验证密码后直接收件，保存到基本设置的接收位置。同名保留两份。'
              : '收件保存到基本设置的接收位置。独立发送需逐批确认。',
          value: !trustedOnly && incoming.capabilities & receive != 0,
          onChanged: enabled && !trustedOnly
              ? (allow) => setCapability(receive, allow)
              : null,
        ),
        _receiverToggle(
          '允许远程终端（PTY）',
          trustedOnly ? '仅可信设备模式下，远程终端不可用。' : '仅适用于设备 ID 会话，每次终端接入均需单独授权。',
          value: config.allowShell,
          onChanged: enabled && !trustedOnly
              ? (allow) =>
                    onReceiverChanged(config.withLanListener(allowShell: allow))
              : null,
        ),
      ]),
      _group('隐私与锁屏', '控制远控期间及结束时的屏幕状态。', [
        _toggle(
          '远控结束后自动锁定被控屏幕',
          '新会话获得控制权限后默认开启，断开远控时自动锁定被控端屏幕。',
          WorkspacePreferences.lockRemoteOnDisconnectKey,
        ),
        if (NativeDesktop.supportsPreventSleep)
          _toggle(
            '本机被控时屏幕常亮',
            '被控制期间保持本机屏幕常亮，避免因息屏导致黑屏或连接中断。',
            WorkspacePreferences.keepScreenAwakeKey,
          ),
      ]),
      if (host != null &&
          defaultTargetPlatform == TargetPlatform.macOS &&
          host.supportsMacPermissions)
        Padding(
          padding: const EdgeInsets.only(bottom: NdSpace.lg),
          child: NdCard(child: MacPermissionPanel(host: host, settings: true)),
        ),
      _group('屏幕共享', '选择被控时共享的画面。', [
        _row(
          '初始共享显示器',
          host?.sourceIssue ?? '新来访会话首先看到的画面。',
          _receiverSelection(
            value: config.source,
            options: {
              '': '自动选择显示器',
              for (final source in host?.sources ?? const <HostSource>[])
                if (!config.usesNativeUdp || source.id != 'picker')
                  source.id: source.label,
              if (config.usesNativeUdp && config.source == 'picker')
                'picker': '系统选屏（仅 WebRTC）'
              else if (config.source.isNotEmpty &&
                  host?.sources.any((source) => source.id == config.source) !=
                      true)
                config.source: '之前的显示器暂不可用',
            },
            onChanged: enabled
                ? (value) =>
                      onReceiverChanged(config.withLanListener(source: value))
                : null,
            refreshLabel: '刷新显示器列表',
            onRefresh: enabled ? host?.refreshDevices : null,
          ),
        ),
      ]),
      _group('文件传输', '远控拖入使用接收目录，双栏上传使用当前目录。文件权限不限制对方通过远程键鼠进行的操作。', [
        _receiverToggle(
          '允许文件传输',
          filesOn ? '关闭后停用拖放、文件粘贴、双栏和独立收件。' : '开启后允许双向传输及浏览所选范围，默认不允许修改已有文件。',
          value: filesOn,
          onChanged: !enabled
              ? null
              : (on) => setCapability(
                  on &&
                          config.fileAccessScope == FileAccessScope.shareRoot &&
                          config.shareRoot.trim().isEmpty
                      ? receive
                      : fileMask,
                  on,
                ),
        ),
        if (filesOn && admission == ApprovalPolicy.passwordAccess)
          _receiverToggle(
            '密码验证后直接传文件',
            [
              directFiles
                  ? '新连接按已开放的文件权限直接传输。'
                  : '当前仅桌面免确认。开启后，持有连接密码的人可直接使用已开放的文件权限。',
              if (asksForManager) '双栏仍需确认，请在「高级设置」选择全部目录或指定有效文件夹。',
              if (permissions.allowFileChanges) '当前权限包括覆盖、重命名和删除已有文件。',
            ].join(),
            value: directFiles,
            onChanged: enabled
                ? (on) => onReceiverChanged(
                    config.withLanListener(
                      approvalPolicy: on
                          ? ApprovalPolicy.passwordAccess
                          : ApprovalPolicy.password,
                    ),
                  )
                : null,
          ),
        if (incoming.capabilities & CollaborationCapability.fileWrite.bit != 0)
          _receiverToggle(
            '允许覆盖、重命名和删除',
            '仅适用于文件管理通道。开启后可永久删除文件，已有文件管理授权将失效。',
            value: permissions.allowFileChanges,
            onChanged: enabled
                ? (on) => onReceiverChanged(
                    config.withLanListener(
                      permissions: permissions.withIncoming(
                        incoming,
                        changes: on,
                      ),
                    ),
                  )
                : null,
          ),
        _toggle(
          '文件传入/传出时显示桌面提示',
          '本机接收或被下载文件时在右下角显示进度与完成通知，支持一键中止。',
          WorkspacePreferences.hostFileTransferNoticeKey,
          fallback: true,
        ),
        _AdvancedFileManagement(
          host: host,
          config: config,
          enabled: enabled,
          onChanged: onReceiverChanged,
        ),
      ]),
    ];
  }

  List<Widget> _networkGroups(
    HostController? host,
    DesktopSettings? config,
    bool enabled,
  ) {
    final canApply = enabled && config != null;
    final proxy =
        preferences.get<Map>('proxy')?.cast<String, Object?>() ??
        const <String, Object?>{};

    return [
      _group('传输协议与路由', '为新会话选择传输方式。', [
        _row(
          '连接方式',
          preferences.supportsAutomatic
              ? '自动模式优先使用桌面连接，也允许网页连接本机。选择单一方式后不会自动切换。'
              : !preferences.supportsWebRtc
              ? '此版本仅支持桌面连接，不接受网页连接。'
              : !TransportEnginePreference.supportsNative
              ? '当前平台仅支持一种连接方式。'
              : '当前组件不支持自动选择。仅使用桌面连接时，网页无法连接本机。',
          NdSegmented<TransportEnginePreference>(
            key: const ValueKey('settings-transport-engine'),
            value: preferences.transportPolicy,
            options: {
              if (preferences.supportsAutomatic)
                TransportEnginePreference.automatic:
                    TransportEnginePreference.automatic.label,
              if (TransportEnginePreference.supportsNative)
                TransportEnginePreference.nativeUdp:
                    TransportEnginePreference.nativeUdp.label,
              if (preferences.supportsWebRtc)
                TransportEnginePreference.webRtc:
                    TransportEnginePreference.webRtc.label,
            },
            onChanged: saving
                ? null
                : (engine) async {
                    if (engine != preferences.transportPolicy) {
                      await onSave(preferences.withTransportEngine(engine));
                    }
                  },
          ),
        ),
        _receiverToggle(
          '仅通过中继服务连接',
          '强制所有新发起的设备 ID 会话经由中继服务器转发。',
          value: config?.forceRelay == true,
          onChanged: canApply
              ? (value) =>
                    onReceiverChanged(config.withLanListener(forceRelay: value))
              : null,
        ),
      ]),
      _group('局域网直连', '控制同一局域网内的接入和设备发现。', [
        _receiverToggle(
          '允许局域网设备连接本机',
          '通过局域网监听网卡接受连接。',
          value: config?.lanAllowed == true,
          onChanged: canApply
              ? (value) =>
                    onReceiverChanged(config.withLanListener(lanAllowed: value))
              : null,
        ),
        _receiverToggle(
          '局域网自动发现',
          '在设备页查找同一 IPv4 子网内的设备。开启局域网接收时，本机也可被发现。',
          value: config?.lanDiscoveryDisabled != true,
          onChanged: canApply
              ? (value) => onReceiverChanged(
                  config.withLanListener(lanDiscoveryDisabled: !value),
                )
              : null,
        ),
        if (config != null && config.lanAllowed) ...[
          _row(
            '监听网卡',
            '自动模式选择一个可用的私网地址。',
            _receiverSelection(
              value: config.address,
              options: {
                '': '自动选择私网地址',
                for (final address in host?.interfaces ?? const <String>[])
                  address: address,
                if (config.address.isNotEmpty &&
                    host?.interfaces.contains(config.address) != true)
                  config.address: '${config.address}（当前不可用）',
              },
              onChanged: canApply
                  ? (address) => onReceiverChanged(
                      config.withLanListener(address: address),
                    )
                  : null,
              refreshLabel: '刷新网卡列表',
              onRefresh: canApply ? host?.refreshDevices : null,
            ),
          ),
          _LanPortSetting(
            port: config.port,
            enabled: canApply,
            onApply: (port) => onReceiverChanged(
              (host?.settingsDraft ?? config).withLanListener(port: port),
            ),
          ),
        ],
      ]),
      _group('自托管 ID 服务', '设备 ID 连接使用当前生效的目录服务。', [
        _SelfHostedSettings(
          host: host,
          enabled: canApply,
          suggestedDirectory: suggestedDirectory,
          onSave: onReceiverChanged,
        ),
      ]),
      if (suggestedDirectory == null)
        _group('网络代理', '代理密码保存在系统凭据库。', [
          _ProxySettings(
            key: ValueKey((
              proxy['enabled'],
              proxy['socks5'],
              proxy['host'],
              proxy['port'],
              proxy['username'],
            )),
            initial: proxy,
            saving: saving,
            onSave: onSaveProxy,
            onTest: switch (host?.directoryOrigin) {
              final String origin => () => host!.checkDirectory(origin),
              _ => null,
            },
          ),
        ]),
    ];
  }

  Widget _receiverToggle(
    String title,
    String description, {
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) => _row(
    title,
    description,
    NdSwitch(value: value, label: title, onChanged: onChanged),
  );

  Widget _receiverSelection({
    required String value,
    required Map<String, String> options,
    required ValueChanged<String>? onChanged,
    required String refreshLabel,
    required VoidCallback? onRefresh,
  }) => Wrap(
    spacing: NdSpace.xs,
    runSpacing: NdSpace.xs,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      NdSelect<String>(
        width: 216,
        value: value,
        options: options,
        onChanged: onChanged == null
            ? null
            : (next) {
                if (next != null && next != value) onChanged(next);
              },
      ),
      NdIconButton(
        size: NdButtonSize.sm,
        glyph: NdGlyph.refresh,
        tooltip: refreshLabel,
        onPressed: onRefresh,
      ),
    ],
  );

  List<Widget> _appearanceSettings(BuildContext context) {
    final blocked = appearanceSaving ?? saving;
    final save = onAppearanceChanged ?? onSave;
    ValueChanged<T>? select<T extends Enum>(String key, T current) {
      if (blocked) return null;
      return (value) {
        if (value != current) save(preferences.withValue(key, value.name));
      };
    }

    final setCover = select(
      WorkspacePreferences.deviceCoverStyleKey,
      preferences.deviceCoverStyle,
    );
    return [
      _group('主题与视觉', '', [
        _row(
          '明暗模式',
          '跟随系统会在系统外观改变时自动切换。',
          NdSegmented<ThemeMode>(
            key: const ValueKey('settings-theme-mode'),
            value: preferences.themeMode,
            options: const {
              ThemeMode.system: '跟随系统',
              ThemeMode.light: '亮色',
              ThemeMode.dark: '暗色',
            },
            onChanged: blocked
                ? null
                : (mode) {
                    if (mode != preferences.themeMode) {
                      save(preferences.withThemeMode(mode));
                    }
                  },
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _row(
              '设备卡片封面',
              '同步应用于最近连接、设备和文件中心的卡片视图。',
              NdSegmented<DeviceCoverStyle>(
                value: preferences.deviceCoverStyle,
                options: const {
                  DeviceCoverStyle.soft: '柔光微景',
                  DeviceCoverStyle.slate: '深邃石板',
                },
                onChanged: setCover,
              ),
            ),
            Row(
              spacing: NdSpace.md,
              children: [
                for (final style in DeviceCoverStyle.values)
                  Expanded(
                    child: _CoverPreview(
                      style: style,
                      selected: style == preferences.deviceCoverStyle,
                      onPressed: setCover == null
                          ? null
                          : () => setCover(style),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ]),
      _group('工作台布局与窗口', '', [
        _row(
          '远程协助布局',
          '左右双核并排显示本机凭证与控制区，最多展示 6 台最近连接的设备。',
          NdSegmented<AssistLayout>(
            value: preferences.assistLayout,
            options: const {
              AssistLayout.stacked: '上下标准',
              AssistLayout.split: '左右双核',
            },
            onChanged: select(
              WorkspacePreferences.assistLayoutKey,
              preferences.assistLayout,
            ),
          ),
        ),
        _row(
          '设备页布局',
          '列表为全宽工作台，可在列表右上角切换卡片视图与列表视图。',
          NdSegmented<DevicesLayout>(
            value: preferences.devicesLayout,
            options: const {
              DevicesLayout.split: '分栏详情',
              DevicesLayout.list: '列表',
            },
            onChanged: select(
              WorkspacePreferences.devicesLayoutKey,
              preferences.devicesLayout,
            ),
          ),
        ),
        if (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.macOS)
          _toggle(
            '使用多标签模式打开新连接',
            '开启后弹出多台设备合并在同一个窗口内以标签页切换；关闭后每台设备打开各自独立的系统窗口。',
            WorkspacePreferences.multiTabWindowKey,
            fallback: true,
          ),
        _toggle(
          '标签页显示设备代码',
          '在远控标签页和屏幕墙标签上优先显示设备代码（设备 ID / 地址），便于按编号区分。',
          WorkspacePreferences.tabShowDeviceCodeKey,
        ),
        Padding(
          padding: const EdgeInsets.only(top: NdSpace.md),
          child: Text(
            '界面使用 Inter 和 HarmonyOS Sans SC 字体。',
            style: NdTextStyle.caption.copyWith(color: context.nd.textMuted),
          ),
        ),
      ]),
    ];
  }

  Widget _macModifierSettings() {
    final keys = preferences.macModifierKeys;
    final labels = {
      for (final key in MacModifierKey.values) key.name: key.label,
    };
    return _group(
      '远控 macOS 按键映射',
      '从 Windows / Linux 远控 macOS 设备时，将本地修饰键自动映射为 Mac 对应按键。',
      [
        _toggle(
          '启用跨平台修饰键映射',
          '仅在连接 macOS 时生效。',
          WorkspacePreferences.mapModifiersKey,
          fallback: true,
        ),
        if (preferences.mapModifiers) ...[
          _select(
            'Ctrl 键',
            '',
            WorkspacePreferences.macCtrlKey,
            keys.ctrl.name,
            labels,
          ),
          _select(
            'Windows 键',
            '',
            WorkspacePreferences.macMetaKey,
            keys.meta.name,
            labels,
          ),
          _select(
            'Alt 键',
            '',
            WorkspacePreferences.macAltKey,
            keys.alt.name,
            labels,
          ),
        ],
      ],
    );
  }

  Widget _windowsModifierSettings() {
    final keys = preferences.windowsModifierKeys;
    final labels = {
      for (final key in WindowsModifierKey.values) key.name: key.label,
    };
    return _group(
      '远控 Windows / Linux 按键映射',
      '连接 Windows / Linux 时，默认用 Command 代替 Ctrl 执行复制、粘贴等操作。',
      [
        _toggle(
          '启用跨平台按键映射',
          '连接其他 Mac 时保留原按键。',
          WorkspacePreferences.mapWindowsModifiersKey,
          fallback: true,
        ),
        if (preferences.mapWindowsModifiers) ...[
          _select(
            'Command 键',
            '',
            WorkspacePreferences.windowsCommandKey,
            keys.command.name,
            labels,
          ),
          _select(
            'Control 键',
            '',
            WorkspacePreferences.windowsControlKey,
            keys.control.name,
            labels,
          ),
          _select(
            'Option 键',
            '',
            WorkspacePreferences.windowsOptionKey,
            keys.option.name,
            labels,
          ),
          _select(
            '退格键 (⌫)',
            '选择删除光标前或光标后的字符。',
            WorkspacePreferences.windowsBackspaceKey,
            keys.backspace,
            const {'backspace': 'Backspace', 'delete': 'Delete'},
          ),
        ],
      ],
    );
  }

  Widget _ignoredShortcutSettings(BuildContext context) {
    final ignored = preferences.ignoredShortcuts;
    return _group('忽略快捷键', '按本机键盘录制。下列组合键仅在本机使用，不转发给远端。', [
      _row(
        '本机快捷键',
        '最多添加 ${WorkspacePreferences.maxIgnoredShortcuts} 个组合键。',
        NdButton(
          onPressed:
              saving ||
                  ignored.length >= WorkspacePreferences.maxIgnoredShortcuts
              ? null
              : () => _record(context, null),
          child: const Text('添加忽略快捷键'),
        ),
      ),
      for (final binding in ignored)
        _row(
          binding.label,
          '',
          NdButton(
            onPressed: saving
                ? null
                : () => onSave(
                    preferences.withIgnoredShortcuts(
                      ignored.where((item) => item != binding),
                    ),
                  ),
            child: const Text('移除'),
          ),
        ),
    ]);
  }

  Future<void> _restore(BuildContext context) async {
    final choice = await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '恢复默认设置？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复默认'),
          ),
        ],
        child: const Text('恢复工作台偏好。设备记录、密码和本机接入配置会保留。'),
      ),
    );
    if (choice == true) await onSave(const WorkspacePreferences());
  }

  Future<void> _record(BuildContext context, SessionShortcut? action) async {
    final value = await NdModal.show<SessionHotkey>(
      context,
      builder: (context) => _RecordShortcut(
        action: action,
        unavailable: [
          for (final other in SessionShortcut.values)
            if (other != action) preferences.shortcut(other),
          ...preferences.ignoredShortcuts,
        ],
      ),
    );
    if (value != null) {
      await onSave(
        action == null
            ? preferences.withIgnoredShortcuts([
                ...preferences.ignoredShortcuts,
                value,
              ])
            : preferences.withShortcut(action, value),
      );
    }
  }

  void _set(String field, Object value) =>
      onSave(preferences.withValue(field, value));

  Widget _upcoming(PlannedFeature feature) => _row(
    feature.label,
    feature.description,
    PlannedFeatureInfo(feature),
    tag: feature.status,
  );

  Widget _toggle(
    String title,
    String description,
    String field, {
    bool fallback = false,
    List<String>? selector,
  }) {
    final value = preferences.enabled(field, defaultValue: fallback);
    return _row(
      title,
      description,
      selector == null
          ? NdSwitch(
              value: value,
              label: title,
              onChanged: saving ? null : (value) => _set(field, value),
            )
          : NdSelect(
              width: 216,
              value: value,
              options: {false: selector[0], true: selector[1]},
              onChanged: saving
                  ? null
                  : (value) {
                      if (value != null) _set(field, value);
                    },
            ),
    );
  }

  Widget _select<T extends Object>(
    String title,
    String description,
    String field,
    T value,
    Map<T, String> labels,
  ) => _row(
    title,
    description,
    NdSelect<T>(
      width: 216,
      value: value,
      options: labels,
      onChanged: saving
          ? null
          : (value) {
              if (value != null) _set(field, value);
            },
    ),
  );

  Widget _slider(
    String name,
    String description,
    String field,
    int min,
    int max,
    int fallback, {
    String? tag,
  }) => _row(
    name,
    description,
    _PercentSlider(
      value: preferences.get<int>(field) ?? fallback,
      min: min,
      max: max,
      onChanged: saving ? null : (value) => _set(field, value),
    ),
    tag: tag,
  );

  Widget _group(String title, String description, List<Widget> rows) =>
      _SettingsGroup(title: title, description: description, rows: rows);
  Widget _row(
    String title,
    String description,
    Widget control, {
    String? tag,
  }) => _SettingRow(
    title: title,
    description: description,
    control: control,
    tag: tag,
  );
}
