/// 播放器缓冲窗口配置，单位毫秒。
///
/// 四项对应 Android ExoPlayer 的 `minBufferMs` / `maxBufferMs` /
/// `bufferForPlaybackMs` / `bufferForPlaybackAfterRebufferMs`；
/// iOS 与 OHOS 无一一对应字段，映射见 README。
class PlayerKitBufferConfig {
  const PlayerKitBufferConfig({
    this.minMs = 1000,
    this.maxMs = 4000,
    this.forPlaybackMs = 1000,
    this.forPlaybackAfterRebufferMs = 2000,
  });

  /// 起播所需的最小缓冲量。
  final int minMs;

  /// 缓冲上限，超过后原生端停止继续下载。
  final int maxMs;

  /// 起播前额外等待的缓冲量。
  final int forPlaybackMs;

  /// 缓冲耗尽后恢复播放所需的缓冲量。
  final int forPlaybackAfterRebufferMs;

  /// 规则：>= 2 分钟用 10s，否则 4s。
  factory PlayerKitBufferConfig.forDuration(Duration duration) =>
      duration >= const Duration(minutes: 2)
          ? const PlayerKitBufferConfig(minMs: 1000, maxMs: 10000)
          : const PlayerKitBufferConfig(minMs: 1000, maxMs: 4000);

  @override
  bool operator ==(Object other) =>
      other is PlayerKitBufferConfig &&
      other.minMs == minMs &&
      other.maxMs == maxMs &&
      other.forPlaybackMs == forPlaybackMs &&
      other.forPlaybackAfterRebufferMs == forPlaybackAfterRebufferMs;

  @override
  int get hashCode => Object.hash(minMs, maxMs, forPlaybackMs, forPlaybackAfterRebufferMs);

  @override
  String toString() => 'PlayerKitBufferConfig(minMs: $minMs, maxMs: $maxMs, '
      'forPlaybackMs: $forPlaybackMs, '
      'forPlaybackAfterRebufferMs: $forPlaybackAfterRebufferMs)';
}
