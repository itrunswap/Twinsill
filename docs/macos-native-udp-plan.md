# macOS Native UDP · FEC（NMP v1 + VideoToolbox 零拷贝）接入方案

> **目标**：让 macOS 端彻底摆脱 WebRTC 抖动缓冲（12–30 ms）与 H.264 Baseline 限制，像 Windows 端一样原生运行自研 **NMP v1（UDP + ChaCha20-Poly1305 + RS-FEC + P0 抢占 + 稳态排队拥塞控制）**，并对接苹果原生 **VideoToolbox 硬编/硬解 + Metal `CVPixelBuffer` 零拷贝渲染**。

---

## 一、当前代码现状评估

| 层级 | 当前状态 | 改造工作量 |
| :--- | :--- | :--- |
| **传输引擎** (`crates/nexdesk-transport`) | 100% 纯 Rust 跨平台，已在 macOS 可编译运行 | **0 改动** |
| **ICE / 会话协商** (`crates/nexdesk-session`) | `native_ice.rs`、`transport.rs` 均为纯 Rust 跨平台 | **0 改动** |
| **macOS 零拷贝渲染** (`apps/desktop/macos/Runner/MainFlutterWindow.swift`) | `presentNative()` 已完整打通 `backend.acquireCV → CVPixelBuffer → Metal/CoreImage → FlutterTexture` | **几乎 0 改动**（仅核对 Full Range NV12 / 4:4:4 色彩标志透传） |
| **媒体桥接层** (`crates/nexdesk-media`) | `ViewLink::Native`、`HostLink::Native`、`supports_native()` 等多处被 `#[cfg(target_os = "windows")]` 门控 | **核心改造区** |
| **macOS 原生编解码** (`native/macos/`) | 仅有 `event_capture.m`（ScreenCaptureKit）、`video_pixels.c`、`system_cursor.m`；缺少 VideoToolbox 裸流硬解/硬编 | **新增 `vt_decode.{h,m}` 与 `vt_encode.{h,m}`** |

---

## 二、分两步实施路线

### Step 1（最高优先）：Mac 主控端 Native UDP · FEC + VideoToolbox 硬解（立刻打通 Mac → Windows）
完成后，**Mac 控制 Windows** 将直接跑通：
`Windows (DXGI 零拷贝 → MF/NVENC H.264 High / HEVC · BT.709 Full) → NMP v1 UDP·FEC → macOS (VideoToolbox 硬解 → CVPixelBuffer → Metal 纹理直出)`。

1. **新增 `native/macos/vt_decode.h` 与 `native/macos/vt_decode.m`**：
   - **Annex-B 解析与参数集管理**：
     * 解析 H.264（NALU type 7 SPS / 8 PPS / 5 IDR）与 HEVC（NALU type 32 VPS / 33 SPS / 34 PPS / 19–21 IRAP）Annex-B 起始码（`00 00 01` / `00 00 00 01`）；
     * 用 `CMVideoFormatDescriptionCreateFromH264ParameterSets` / `CMVideoFormatDescriptionCreateFromHEVCParameterSets` 构建格式描述，参数集变化时平滑重建 `VTDecompressionSession`；
     * 将切片 NALU 打包为 4 字节大端长度前缀（AVCC / HVCC）`CMBlockBuffer` + `CMSampleBuffer`（携带 `presentationTimeStamp`）。
   - **低延迟硬解配置**：
     * 开启 `kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder = kCFBooleanTrue`；
     * 像素格式按帧标志选用 `kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`（BT.709 Full，对应 Windows `bt709_full = true`）或 `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`；
     * 输出属性附带 `kCVPixelBufferMetalCompatibilityKey = kCFBooleanTrue` 与空字典 `kCVPixelBufferIOSurfacePropertiesKey`，确保输出的 `CVPixelBufferRef` 可被现有 Metal 渲染器零拷贝消费；
     * 同步出帧（`VTDecompressionSessionDecodeFrame` + `VTDecompressionSessionWaitForAsynchronousFrames` 或无重排同步回调，严禁缓冲多帧引入延迟）；
     * 未收到首帧关键帧前返回 `NEEDS_KEY_FRAME`，输入超过 16 MiB 或解码出错返回错误码触发恢复/回退。
   - **能力探测函数**：
     * 导出 `nexdesk_vt_decode_probe(codec)`，使用 `VTIsHardwareDecodeSupported` 探测 H.264 / HEVC 硬解能力。

2. **构建脚本与 Rust 绑定（`crates/nexdesk-media`）**：
   - 更新 `crates/nexdesk-media/build.rs`：
     * macOS 下无条件（不限于 `feature = "webrtc"`）编译 `native/macos/vt_decode.m`（及不依赖 WebRTC 的 `video_pixels.c` 子集），链接框架 `VideoToolbox`、`CoreMedia`、`CoreVideo`、`CoreFoundation`、`IOSurface`。
   - 新增 `crates/nexdesk-media/src/macos_decode.rs` 与 `crates/nexdesk-media/src/macos_receive.rs`：
     * 对称复用 `windows_receive.rs` 的解帧元数据剥离、时间戳队列匹配、关键帧请求与统计上报逻辑；
     * 将 `VTDecompressionSession` 产出的 `CVPixelBufferRef`（`CFRetain` 持有、`Drop` 时 `CFRelease`）包装为 FFI 可获取的原生帧租约，直接对接 `MainFlutterWindow.swift` 的 `presentNative()` 零拷贝渲染，并保留 CPU RGB 读取回退路径；
     * 准确上报诊断字段：解码器名 `VideoToolbox`、颜色格式 `NV12 · BT.709 Full (0–255)`、渲染路径 `GPU 纹理直出`、实时解码耗时。
   - 放开 `peer.rs` 与 `nexdesk-ffi` 主控端门禁：
     * `ViewerPeer` 的 `ViewLink::Native`、`native_decode_codecs()`（返回 `[HEVC, H264]` 或 `[H264]`）与 `connect_native()` 放开到 `#[cfg(any(target_os = "windows", target_os = "macos"))]`；
     * 保持 Windows 构建与既有 WebRTC 兼容回退 100% 不受影响。

---

### Step 2（双向完整闭环）：Mac 被控端 Native UDP · FEC + VideoToolbox 硬编
完成后，**Windows → Mac** 与 **Mac → Mac** 也全面跑通 Native UDP · FEC。

1. **新增 `native/macos/vt_encode.h` 与 `native/macos/vt_encode.m`**：
   - 使用 `VTCompressionSessionCreate` 编码 H.264 High / HEVC（开启 `kVTCompressionPropertyKey_RealTime = true`、`AllowFrameReordering = false`、`ProfileLevel`、`AverageBitRate`、`DataRateLimits` 峰值受限 VBR、`MaxKeyFrameInterval = infinite`、按需强制关键帧 `kVTEncodeFrameOptionKey_ForceKeyFrame`）；
   - 写入 BT.709 Full Range VUI（`ColorPrimaries_ITU_R_709_2`、`TransferFunction_ITU_R_709_2`、`YCbCrMatrix_ITU_R_709_2`）；
   - 将输出 `CMSampleBuffer` 的 AVCC/HVCC 转为 Annex-B（关键帧前置 SPS/PPS/VPS）喂给 `nexdesk-transport::Endpoint`；
   - 直接消费现有 `ScreenCaptureKit`（`event_capture.m`）产出的 `CVPixelBuffer` 实现零拷贝采集到编码，并支持 `Endpoint::queued_video_frames() >= 2` 背压跳帧（与 Windows `windows_h264.rs` 一致）。
2. **放开 `HostLink::Native` 到 macOS**：
   - `peer.rs` 的 `supports_native()`、`native_encode_codecs()`、`HostPeer::connect_native()` 放开到 `#[cfg(any(target_os = "windows", target_os = "macos"))]`；
   - 复用 `nexdesk-transport` 拥塞控制目标码率实时调用 `VTSessionSetProperty(AverageBitRate / DataRateLimits)` 动态调码率。

---

## 三、验收标准
- **Windows 编译零破坏**：所有 macOS 代码严格 `#[cfg(target_os = "macos")]` 隔离，Windows 上 `cargo check` / `cargo test -p nexdesk-transport` 与原生测试全绿；
- **macOS CI / 真机编译与测试**：在 macOS 上通过 `cargo test --workspace` 与独立 `vt_decode` / `vt_encode` 环回单测；
- **Mac → Windows 真机实测**：统计面板显示 `传输引擎 Native UDP · FEC`、`会话加密 ChaCha20-Poly1305`、`解码 VideoToolbox`、`渲染路径 GPU 纹理直出`、`平均抖动缓冲 — ms`（告别 WebRTC 12.7 ms 缓冲）。
