enum VideoProfile {
  auto('自动'),
  clear('文字清晰'),
  smooth('操作流畅');

  const VideoProfile(this.label);

  final String label;

  static VideoProfile parse(Object? value) =>
      values.firstWhere((profile) => profile.name == value, orElse: () => auto);
}

enum StreamResolution {
  native(null, '按远端尺寸', 0, 0),
  hd('hd', '720p', 1280, 720),
  fullHd('full_hd', '1080p', 1920, 1080),
  qhd('qhd', '1440p · 2K', 2560, 1440),
  uhd('uhd', '2160p · 4K', 3840, 2160);

  const StreamResolution(this.value, this.label, this.longSide, this.shortSide);

  final String? value;
  final String label;

  final int longSide, shortSide;

  bool limits(int width, int height) =>
      this != native &&
      (width >= height
          ? width > longSide || height > shortSide
          : height > longSide || width > shortSide);

  static StreamResolution parse(Object? value) => values.firstWhere(
    (resolution) => resolution.value == value,
    orElse: () => native,
  );
}

enum DesktopVideoCodec {
  auto(null, '自动（优先 H.264）'),
  h264('h264', 'H.264'),
  hevc('hevc', 'HEVC Main（两端支持时）'),
  av1('av1', 'AV1（可用时）'),
  vp8('vp8', 'VP8');

  const DesktopVideoCodec(this.value, this.label);

  final String? value;
  final String label;

  static DesktopVideoCodec parse(Object? value) =>
      values.firstWhere((codec) => codec.value == value, orElse: () => auto);
}

enum SessionQualityPreset {
  automatic('自动', VideoProfile.auto, StreamResolution.native, null),
  smooth('流畅', VideoProfile.smooth, StreamResolution.fullHd, 6),
  high('高清', VideoProfile.auto, StreamResolution.fullHd, 12),
  ultra('超清', VideoProfile.clear, StreamResolution.qhd, 24),
  original('原画', VideoProfile.clear, StreamResolution.native, 48);

  const SessionQualityPreset(
    this.label,
    this.profile,
    this.resolution,
    this.mbps,
  );
  final String label;
  final VideoProfile profile;
  final StreamResolution resolution;
  final int? mbps;

  VideoQuality at(
    int fps, {
    bool fixedFps = false,
    bool lowLatency = false,
    bool? chroma444,
  }) => VideoQuality(
    selectedPreset: this,
    profile: profile,
    resolution: resolution,
    fps: fps,
    maxMbps: mbps,
    fixedFps: fixedFps,
    lowLatency: lowLatency,
    chroma444: chroma444,
  );

  // Only infer a missing selection from a known, unmodified legacy setting.
  // A manual bandwidth cap alone doesn't identify the original mode.
  static SessionQualityPreset? of(VideoQuality quality) =>
      quality.selectedPreset ??
      values
          .where(
            (item) =>
                item.profile == quality.profile &&
                item.resolution == quality.resolution &&
                (quality.maxMbps == null || item.mbps == quality.maxMbps),
          )
          .firstOrNull;
}

final class VideoQuality {
  static const maxFps = 240;
  static const frameRates = [0, 30, 60, 120, 144, 160, maxFps];
  static const bandwidthLimits = [1, 3, 5, 10, 20, 30, 40, 50];

  static String frameRateLabel(int fps) => fps == 0 ? '自动' : '$fps FPS';

  static Map<int, String> frameRateOptions(int selected, {int? limit}) => {
    for (final fps in <int>{
      ...frameRates,
      if (selected >= 10 && selected <= maxFps) selected,
      if (limit != null && limit >= 10 && limit <= maxFps) limit,
    }.toList()..sort())
      if (limit == null || fps <= limit || fps == selected)
        fps: frameRateLabel(fps),
  };

  const VideoQuality({
    this.selectedPreset,
    this.profile = VideoProfile.auto,
    this.fps = 30,
    this.resolution = StreamResolution.native,
    this.maxMbps,
    bool fixedFps = false,
    this.lowLatency = false,
    this.chroma444,
  }) : fixedFps = fps != 0 && fixedFps;

  factory VideoQuality.fromJson(Map<String, Object?> json) {
    final fps = json['fps'];
    final maxMbps = json['max_mbps'];
    return VideoQuality(
      profile: VideoProfile.parse(json['preset']),
      fps: fps is int && (fps == 0 || fps >= 10 && fps <= maxFps) ? fps : 30,
      resolution: StreamResolution.parse(json['resolution']),
      maxMbps: maxMbps is int && maxMbps >= 1 && maxMbps <= 80 ? maxMbps : null,
      fixedFps: json['fixed_fps'] == true,
      lowLatency: json['low_latency'] == true,
      chroma444: json['chroma_444'] as bool?,
    );
  }

  // selected_preset is local UI state. Keep local persistence distinct from
  // the quality request and from a remote peer's acknowledgment.
  factory VideoQuality.fromPreference(Map<String, Object?> json) {
    final quality = VideoQuality.fromJson(json);
    final selected = SessionQualityPreset.values
        .where(
          (item) =>
              item.name == json['selected_preset'] &&
              item.profile == quality.profile,
        )
        .firstOrNull;
    if (selected == null) return quality;
    return VideoQuality(
      selectedPreset: selected,
      profile: quality.profile,
      fps: quality.fps,
      resolution: quality.resolution,
      maxMbps: quality.maxMbps,
      fixedFps: quality.fixedFps,
      lowLatency: quality.lowLatency,
      chroma444: quality.chroma444,
    );
  }

  final SessionQualityPreset? selectedPreset;
  final VideoProfile profile;
  final int fps;
  final StreamResolution resolution;
  final int? maxMbps;
  final bool fixedFps, lowLatency;
  final bool? chroma444;

  bool get wantsChroma444 => chroma444 ?? profile != VideoProfile.smooth;
  String get presetLabel => SessionQualityPreset.of(this)?.label ?? '已手动调整';
  bool get manualBandwidth => maxMbps != SessionQualityPreset.of(this)?.mbps;

  VideoQuality selectPreset(SessionQualityPreset preset) => preset.at(
    fps,
    fixedFps: fixedFps,
    lowLatency: lowLatency,
    chroma444: chroma444,
  );

  // A negotiated FPS is expected when auto was requested. It is a target,
  // separate from measured decode FPS and from the persisted preference.
  bool accepts(VideoQuality applied) =>
      (fps == 0 ? withCaps(fps: applied.fps) : this).matches(applied);

  int? confirmedLimit(VideoQuality? applied) {
    final rate = applied?.fps;
    if (rate == null || rate <= 0) return null;
    return fps == 0 || rate < fps ? rate : null;
  }

  bool get isDefault =>
      profile == VideoProfile.auto &&
      fps == 30 &&
      resolution == StreamResolution.native &&
      maxMbps == null &&
      !fixedFps &&
      !lowLatency &&
      chroma444 == null;

  VideoQuality withCaps({
    int? fps,
    StreamResolution? resolution,
    bool? fixedFps,
    bool? lowLatency,
    bool? chroma444,
  }) => VideoQuality(
    selectedPreset: SessionQualityPreset.of(this),
    profile: profile,
    fps: fps ?? this.fps,
    resolution: resolution ?? this.resolution,
    maxMbps: maxMbps,
    fixedFps: fixedFps ?? this.fixedFps,
    lowLatency: lowLatency ?? this.lowLatency,
    chroma444: chroma444 ?? this.chroma444,
  );

  VideoQuality withMaxMbps(int? maxMbps) => VideoQuality(
    selectedPreset: SessionQualityPreset.of(this),
    profile: profile,
    fps: fps,
    resolution: resolution,
    maxMbps: maxMbps,
    fixedFps: fixedFps,
    lowLatency: lowLatency,
    chroma444: chroma444,
  );

  bool matches(VideoQuality other) =>
      other.profile == profile &&
      other.fps == fps &&
      other.resolution == resolution &&
      other.maxMbps == maxMbps &&
      other.fixedFps == fixedFps &&
      other.lowLatency == lowLatency &&
      other.chroma444 == chroma444;

  Map<String, Object?> toPreference() => {
    ...toJson(),
    if (SessionQualityPreset.of(this) case final preset?)
      'selected_preset': preset.name,
  };

  Map<String, Object?> toJson() => {
    'preset': profile.name,
    'fps': fps,
    'resolution': ?resolution.value,
    'max_mbps': ?maxMbps,
    if (fixedFps) 'fixed_fps': true,
    if (lowLatency) 'low_latency': true,
    'chroma_444': ?chroma444,
  };
}
