import AVFoundation
import Flutter
import UIKit

final class PlayerKitPlayer: NSObject, FlutterTexture, FlutterStreamHandler {
  private(set) var textureId: Int64 = 0

  private let playerId: Int64
  private let registry: FlutterTextureRegistry
  private let eventChannel: FlutterEventChannel
  private let player: AVPlayer
  private let url: URL
  private let headers: [String: String]?
  private var item: AVPlayerItem
  private var output: AVPlayerItemVideoOutput

  private var eventSink: FlutterEventSink?
  private var pendingEvents: [[String: Any]] = []
  private var displayLink: CADisplayLink?
  private var timeObserver: Any?
  private var playerObservances: [NSKeyValueObservation] = []
  private var itemObservances: [NSKeyValueObservation] = []
  private var endObserver: NSObjectProtocol?
  private var isLooping: Bool
  private var desiredRate: Float
  private var bufferMaxMs: Int64
  private var lastBufferedEmit: CFTimeInterval = 0
  private var tick: Int = 0
  private var initialized = false
  private var disposed = false
  private var renderSize: CGSize?
  private var compositionApplied = false
  private var compositionLoadRequested = false
  private var playIntent = false
  private var lastPositionMs: Int64 = 0
  private var isRetrying = false
  private var gaveUp = false
  private var retryAttempt = 0
  private var retryTimer: Timer?
  private var retryTimeoutTimer: Timer?
  private var pendingSeekMs: Int64?
  private let retryTimeout: CFTimeInterval = 10.0

  init(
    playerId: Int64,
    registry: FlutterTextureRegistry,
    messenger: FlutterBinaryMessenger,
    url: URL,
    headers: [String: String]?,
    bufferMaxMs: Int,
    looping: Bool,
    speed: Float,
    mixWithOthers: Bool
  ) {
    self.playerId = playerId
    self.registry = registry
    self.url = url
    self.headers = headers
    var options: [String: Any] = [:]
    if let headers = headers, !headers.isEmpty {
      options["AVURLAssetHTTPHeaderFieldsKey"] = headers
    }
    let asset = AVURLAsset(url: url, options: options)
    item = AVPlayerItem(asset: asset)
    self.bufferMaxMs = Int64(max(bufferMaxMs, 0))
    player = AVPlayer(playerItem: item)
    output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA)
    ])
    eventChannel = FlutterEventChannel(
      name: "player_kit/events/\(playerId)",
      binaryMessenger: messenger
    )
    isLooping = looping
    desiredRate = speed
    super.init()

    textureId = registry.register(self)
    applyPreferredBuffer(rate: speed)
    player.actionAtItemEnd = .none
    item.add(output)
    eventChannel.setStreamHandler(self)
    applyAudioSession(mixWithOthers: mixWithOthers)
    applyVideoComposition()
    startObservers()
    startDisplayLink()
    lastBufferedEmit = CACurrentMediaTime()
  }

  func setMixWithOthers(_ mixWithOthers: Bool) {
    guard !disposed else { return }
    applyAudioSession(mixWithOthers: mixWithOthers)
  }

  /// 把 preferredTransform 烘进像素：AVPlayerItemVideoOutput 输出的是未旋转的解码帧
  private func applyVideoComposition() {
    guard !disposed, !compositionApplied else { return }
    guard let asset = item.asset as? AVURLAsset else { return }
    let tracks = asset.tracks(withMediaType: .video)
    guard let track = tracks.first else {
      requestCompositionAfterLoading(asset)
      return
    }
    compositionApplied = true
    let transform = normalizedTransform(track.preferredTransform, naturalSize: track.naturalSize)
    guard !transform.isIdentity else {
      renderSize = track.naturalSize
      return
    }
    let composition = AVMutableVideoComposition()
    composition.frameDuration = CMTime(value: 1, timescale: 30)
    let rect = CGRect(origin: .zero, size: track.naturalSize).applying(transform)
    composition.renderSize = CGSize(
      width: abs(rect.width).rounded(),
      height: abs(rect.height).rounded()
    )
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(
      start: .zero,
      duration: CMTime(seconds: 3600, preferredTimescale: 600)
    )
    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    layerInstruction.setTransform(transform, at: .zero)
    instruction.layerInstructions = [layerInstruction]
    composition.instructions = [instruction]
    item.videoComposition = composition
    renderSize = composition.renderSize
    if initialized {
      emitInitialized()
    }
  }

  private func requestCompositionAfterLoading(_ asset: AVURLAsset) {
    guard !compositionLoadRequested else { return }
    compositionLoadRequested = true
    asset.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak self] in
      self?.onMain { self?.applyVideoComposition() }
    }
  }

  /// preferredTransform 的 tx/ty 常常不可靠，按旋转角重算平移量
  private func normalizedTransform(_ transform: CGAffineTransform, naturalSize: CGSize) -> CGAffineTransform {
    let radians = atan2(transform.b, transform.a)
    let degrees = (Int((radians * 180 / .pi).rounded()) + 360) % 360
    switch degrees {
    case 90:
      return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: naturalSize.height, ty: 0)
    case 180:
      return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: naturalSize.width, ty: naturalSize.height)
    case 270:
      return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: naturalSize.width)
    default:
      return transform
    }
  }

  private func applyAudioSession(mixWithOthers: Bool) {
    let session = AVAudioSession.sharedInstance()
    let options: AVAudioSession.CategoryOptions = mixWithOthers ? [.mixWithOthers] : []
    do {
      try session.setCategory(.playback, mode: .moviePlayback, options: options)
      try session.setActive(true)
    } catch {
      NSLog("player_kit audio session error: \(error)")
    }
  }

  func play() {
    guard !disposed else { return }
    playIntent = true
    if gaveUp {
      gaveUp = false
      isRetrying = false
      retryAttempt = 0
      scheduleRetry()
      return
    }
    player.play()
    if desiredRate != 1 {
      player.rate = desiredRate
    }
  }

  func pause() {
    guard !disposed else { return }
    playIntent = false
    player.pause()
  }

  func seek(toMilliseconds milliseconds: Int64) {
    guard !disposed else { return }
    lastPositionMs = max(milliseconds, 0)
    let time = CMTime(value: CMTimeValue(max(milliseconds, 0)), timescale: 1000)
    player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
  }

  func setLooping(_ looping: Bool) {
    isLooping = looping
  }

  func setSpeed(_ speed: Float) {
    desiredRate = speed
    applyPreferredBuffer(rate: speed)
    if player.timeControlStatus != .paused {
      player.rate = speed
    }
  }

  /// 前向缓冲按媒体时长计，倍速越高同等墙钟余量需要的媒体越多
  private func applyPreferredBuffer(rate: Float) {
    item.preferredForwardBufferDuration = Double(bufferMaxMs) / 1000.0 * Double(max(rate, 1))
  }

  func setVolume(_ volume: Float) {
    player.volume = max(min(volume, 1), 0)
  }

  func dispose() {
    guard !disposed else { return }
    disposed = true
    retryTimer?.invalidate()
    retryTimer = nil
    retryTimeoutTimer?.invalidate()
    retryTimeoutTimer = nil
    displayLink?.invalidate()
    displayLink = nil
    if let timeObserver = timeObserver {
      player.removeTimeObserver(timeObserver)
      self.timeObserver = nil
    }
    playerObservances.forEach { $0.invalidate() }
    playerObservances.removeAll()
    unbindItemObservers()
    player.pause()
    item.remove(output)
    eventChannel.setStreamHandler(nil)
    eventSink = nil
    registry.unregisterTexture(textureId)
  }

  // MARK: - FlutterTexture

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    guard !disposed else { return nil }
    let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
    guard output.hasNewPixelBuffer(forItemTime: itemTime),
          let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
    else {
      return nil
    }
    return Unmanaged.passRetained(buffer)
  }

  // MARK: - FlutterStreamHandler

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    let pending = pendingEvents
    pendingEvents.removeAll()
    pending.forEach { events($0) }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  // MARK: - Observers

  private func startObservers() {
    playerObservances.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
      self?.onMain { self?.handleTimeControlStatus(player.timeControlStatus) }
    })
    let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
      self?.handleTick(time)
    }
    bindItemObservers()
  }

  private func bindItemObservers() {
    itemObservances.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
      self?.onMain { self?.handleStatus(item.status, failedItem: item) }
    })
    itemObservances.append(item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
      self?.onMain { self?.emitBufferedRanges(force: false) }
    })
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.handlePlaybackEnd()
    }
  }

  private func unbindItemObservers() {
    itemObservances.forEach { $0.invalidate() }
    itemObservances.removeAll()
    if let endObserver = endObserver {
      NotificationCenter.default.removeObserver(endObserver)
      self.endObserver = nil
    }
  }

  private func handleStatus(_ status: AVPlayerItem.Status, failedItem: AVPlayerItem? = nil) {
    switch status {
    case .readyToPlay:
      guard failedItem == nil || failedItem === item else { return }
      finishRetryIfNeeded()
      initialized = true
      emitInitialized()
    case .failed:
      guard failedItem == nil || failedItem === item else { return }
      // 已起播后的网络错误可恢复：换新 AVPlayerItem 重新加载，避免 failed 态永久失效。
      if initialized && isNetworkError(item.error) {
        scheduleRetry()
        return
      }
      let error = item.error as NSError?
      let detail = error.map { "\($0.domain) \($0.code): \($0.localizedDescription)" }
      emit([
        "type": "error",
        "code": "playback",
        "message": detail ?? item.error?.localizedDescription ?? "playback failed",
      ])
    default:
      break
    }
  }

  private func handleTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
    switch status {
    case .playing:
      emit(["type": "isPlaying", "value": true])
      emit(["type": "buffering", "value": false])
    case .waitingToPlayAtSpecifiedRate:
      emit(["type": "buffering", "value": true])
    case .paused:
      emit(["type": "isPlaying", "value": false])
      if !isRetrying {
        emit(["type": "buffering", "value": false])
      }
    default:
      break
    }
  }

  private func handleTick(_ time: CMTime) {
    guard !disposed else { return }
    if isRetrying || gaveUp { return }
    let seconds = CMTimeGetSeconds(time)
    if seconds.isFinite {
      let positionMs = Int64(max(seconds, 0) * 1000)
      lastPositionMs = positionMs
      emit(["type": "position", "positionMs": positionMs])
    }
    tick += 1
    if tick % 2 == 0 {
      emitBufferedRanges(force: true)
    }
  }

  private func handlePlaybackEnd() {
    if isLooping {
      player.seek(to: .zero)
      player.play()
      if desiredRate != 1 {
        player.rate = desiredRate
      }
      return
    }
    playIntent = false
    // actionAtItemEnd = .none 时播放结束后 rate 仍为 1，currentTime 会越过 duration
    player.pause()
    let end = item.duration
    if end.isValid && !end.isIndefinite {
      player.seek(to: end, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    emit(["type": "completed"])
    emit(["type": "isPlaying", "value": false])
  }

  private func scheduleRetry() {
    guard !disposed else { return }
    if !isRetrying {
      isRetrying = true
      gaveUp = false
      retryAttempt = 0
      retryTimeoutTimer?.invalidate()
      retryTimeoutTimer = Timer.scheduledTimer(withTimeInterval: retryTimeout, repeats: false) { [weak self] _ in
        self?.onMain { self?.giveUpRetry() }
      }
    }
    retryAttempt += 1
    let delay = min(Double(retryAttempt), 3.0)
    retryTimer?.invalidate()
    retryTimer = nil
    emit(["type": "isPlaying", "value": false])
    emit(["type": "buffering", "value": true])
    retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
      self?.onMain { self?.retryLoad() }
    }
  }

  private func giveUpRetry() {
    guard !disposed, isRetrying else { return }
    retryTimer?.invalidate()
    retryTimer = nil
    retryTimeoutTimer?.invalidate()
    retryTimeoutTimer = nil
    isRetrying = false
    gaveUp = true
    retryAttempt = 0
    unbindItemObservers()
    item.remove(output)
    player.pause()
    player.replaceCurrentItem(with: nil)
    emit(["type": "isPlaying", "value": false])
    emit(["type": "buffering", "value": false])
    emit(["type": "error", "code": "network", "message": "network retry timeout"])
  }

  private func retryLoad() {
    guard !disposed, isRetrying, !gaveUp else { return }
    retryTimer = nil
    let currentSeconds = CMTimeGetSeconds(player.currentTime())
    let positionMs = currentSeconds.isFinite && currentSeconds >= 0
      ? Int64(currentSeconds * 1000)
      : lastPositionMs
    let resumeMs = max(positionMs, 0) > 0 ? max(positionMs, 0) : lastPositionMs
    pendingSeekMs = resumeMs

    unbindItemObservers()
    item.remove(output)
    var options: [String: Any] = [:]
    if let headers = headers, !headers.isEmpty {
      options["AVURLAssetHTTPHeaderFieldsKey"] = headers
    }
    let asset = AVURLAsset(url: url, options: options)
    let newItem = AVPlayerItem(asset: asset)
    let newOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA)
    ])
    item = newItem
    output = newOutput
    item.add(output)
    applyPreferredBuffer(rate: desiredRate)
    compositionApplied = false
    compositionLoadRequested = false
    renderSize = nil
    bindItemObservers()
    applyVideoComposition()
    player.replaceCurrentItem(with: item)
  }

  private func finishRetryIfNeeded() {
    guard isRetrying || retryTimer != nil else { return }
    retryTimer?.invalidate()
    retryTimer = nil
    retryTimeoutTimer?.invalidate()
    retryTimeoutTimer = nil
    isRetrying = false
    gaveUp = false
    retryAttempt = 0
    if let seekMs = pendingSeekMs {
      pendingSeekMs = nil
      let target = CMTime(value: CMTimeValue(max(seekMs, 0)), timescale: 1000)
      player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    if playIntent {
      player.play()
      if desiredRate != 1 {
        player.rate = desiredRate
      }
    } else {
      emit(["type": "isPlaying", "value": false])
      emit(["type": "buffering", "value": false])
    }
  }

  private func isNetworkError(_ error: Error?) -> Bool {
    guard let nsError = error as NSError? else { return false }
    if nsError.domain == NSURLErrorDomain {
      return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
      return isNetworkError(underlying)
    }
    return false
  }

  private func emitInitialized() {
    guard item.status == .readyToPlay else { return }
    let duration = item.duration
    let seconds = CMTimeGetSeconds(duration)
    let size = renderSize ?? item.presentationSize
    let width = size.width.isFinite ? Int(size.width) : 0
    let height = size.height.isFinite ? Int(size.height) : 0
    var event: [String: Any] = [
      "type": "initialized",
      "width": width,
      "height": height,
      // 旋转已通过 videoComposition 烘焙进像素
      "rotation": 0,
    ]
    if seconds.isFinite && seconds >= 0 {
      event["durationMs"] = Int64(seconds * 1000)
    }
    emit(event)
  }

  private func emitBufferedRanges(force: Bool) {
    guard !disposed else { return }
    let now = CACurrentMediaTime()
    if !force && now - lastBufferedEmit < 0.5 {
      return
    }
    lastBufferedEmit = now
    let ranges: [[Int64]] = item.loadedTimeRanges.compactMap { value in
      let range = value.timeRangeValue
      let startSeconds = CMTimeGetSeconds(range.start)
      let durationSeconds = CMTimeGetSeconds(range.duration)
      guard startSeconds.isFinite, durationSeconds.isFinite else { return nil }
      let start = Int64(max(startSeconds, 0) * 1000)
      let end = start + Int64(max(durationSeconds, 0) * 1000)
      return end > start ? [start, end] : nil
    }
    guard !ranges.isEmpty else { return }
    emit(["type": "buffered", "ranges": ranges])
  }

  // MARK: - Display link

  private func startDisplayLink() {
    let link = CADisplayLink(target: self, selector: #selector(onDisplayLink))
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  @objc private func onDisplayLink() {
    guard !disposed else { return }
    let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
    if output.hasNewPixelBuffer(forItemTime: itemTime) {
      registry.textureFrameAvailable(textureId)
    }
  }

  // MARK: - Helpers

  private func emit(_ event: [String: Any]) {
    guard !disposed else { return }
    guard let sink = eventSink else {
      if pendingEvents.count >= 50 {
        pendingEvents.removeFirst()
      }
      pendingEvents.append(event)
      return
    }
    onMain { sink(event) }
  }

  private func onMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread {
      block()
    } else {
      DispatchQueue.main.async(execute: block)
    }
  }
}
