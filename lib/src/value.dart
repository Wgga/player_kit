import 'dart:ui' show Size;

/// 已缓冲的时间区间，单位与 [Duration] 一致。
class DurationRange {
  const DurationRange(this.start, this.end);

  final Duration start;
  final Duration end;

  Duration get duration => end - start;

  bool contains(Duration position) => position >= start && position <= end;

  @override
  bool operator ==(Object other) =>
      other is DurationRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'DurationRange($start, $end)';
}

/// 播放器对外暴露的不可变状态。
class PlayerKitValue {
  const PlayerKitValue({
    this.isInitialized = false,
    this.size = Size.zero,
    this.rotation = 0,
    this.duration = Duration.zero,
    this.position = Duration.zero,
    this.buffered = const <DurationRange>[],
    this.isPlaying = false,
    this.isBuffering = false,
    this.isCompleted = false,
    this.errorDescription,
  });

  final bool isInitialized;

  /// 显示尺寸，竖版/横版由它区分（含平台已应用的旋转）。
  final Size size;

  /// 画面还需要渲染层旋转的角度，取值 0 / 90 / 180 / 270。
  final int rotation;

  final Duration duration;
  final Duration position;
  final List<DurationRange> buffered;
  final bool isPlaying;
  final bool isBuffering;
  final bool isCompleted;
  final String? errorDescription;

  PlayerKitValue copyWith({
    bool? isInitialized,
    Size? size,
    int? rotation,
    Duration? duration,
    Duration? position,
    List<DurationRange>? buffered,
    bool? isPlaying,
    bool? isBuffering,
    bool? isCompleted,
    String? errorDescription,
    bool clearError = false,
  }) {
    return PlayerKitValue(
      isInitialized: isInitialized ?? this.isInitialized,
      size: size ?? this.size,
      rotation: rotation ?? this.rotation,
      duration: duration ?? this.duration,
      position: position ?? this.position,
      buffered: buffered ?? this.buffered,
      isPlaying: isPlaying ?? this.isPlaying,
      isBuffering: isBuffering ?? this.isBuffering,
      isCompleted: isCompleted ?? this.isCompleted,
      errorDescription: clearError
          ? null
          : (errorDescription ?? this.errorDescription),
    );
  }

  @override
  String toString() =>
      'PlayerKitValue(initialized: $isInitialized, duration: $duration, '
      'position: $position, rotation: $rotation, playing: $isPlaying, '
      'buffering: $isBuffering, completed: $isCompleted, buffered: $buffered, '
      'error: $errorDescription)';
}
