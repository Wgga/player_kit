import AVFoundation
import Flutter
import UIKit

public class PlayerKitPlugin: NSObject, FlutterPlugin {
  private let registrar: FlutterPluginRegistrar
  private var players: [Int64: PlayerKitPlayer] = [:]
  private var playerHeaders: [Int64: [String: String]] = [:]
  private var playerSources: [Int64: URL] = [:]
  private var detached = false
  private var nextPlayerId: Int64 = 1

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    super.init()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "player_kit/methods",
      binaryMessenger: registrar.messenger()
    )
    let instance = PlayerKitPlugin(registrar: registrar)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "cacheConfigure" {
      let arguments = call.arguments as? [String: Any] ?? [:]
      let enabled = arguments["enabled"] as? Bool ?? false
      let maxBytes = (arguments["maxBytes"] as? NSNumber)?.int64Value
        ?? PlayerKitCache.defaultMaxBytes
      result(PlayerKitCache.shared.configure(enabled: enabled, maxBytes: maxBytes))
      return
    }
    if call.method == "create" {
      create(call, result: result)
      return
    }
    let arguments = call.arguments as? [String: Any] ?? [:]
    guard let playerId = (arguments["playerId"] as? NSNumber)?.int64Value,
          let player = players[playerId] else {
      result(FlutterError(
        code: "player_not_found",
        message: "No player for arguments \(arguments)",
        details: nil
      ))
      return
    }
    switch call.method {
    case "dispose":
      players.removeValue(forKey: playerId)
      player.dispose()
      playerHeaders.removeValue(forKey: playerId)
      refreshCacheHeaders()
      if let source = playerSources.removeValue(forKey: playerId) {
        PlayerKitCache.shared.release(url: source)
      }
    case "play":
      player.play()
    case "pause":
      player.pause()
    case "seekTo":
      player.seek(toMilliseconds: (arguments["positionMs"] as? NSNumber)?.int64Value ?? 0)
    case "setLooping":
      player.setLooping(arguments["looping"] as? Bool ?? false)
    case "setSpeed":
      player.setSpeed((arguments["speed"] as? NSNumber)?.floatValue ?? 1)
    case "setVolume":
      player.setVolume((arguments["volume"] as? NSNumber)?.floatValue ?? 1)
    case "setMixWithOthers":
      player.setMixWithOthers(arguments["mixWithOthers"] as? Bool ?? false)
    default:
      result(FlutterMethodNotImplemented)
      return
    }
    result(nil)
  }

  private func create(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    guard let urlString = arguments["url"] as? String, !urlString.isEmpty else {
      result(FlutterError(code: "invalid_arguments", message: "url is required", details: nil))
      return
    }
    let url: URL
    if let parsed = URL(string: urlString), parsed.scheme != nil {
      url = parsed
    } else {
      // PlayerKitController.file 传的是沙箱绝对路径，必须转成 file URL 才能给 AVURLAsset
      url = URL(fileURLWithPath: urlString)
    }
    let playerId = nextPlayerId
    nextPlayerId += 1
    let headers = arguments["headers"] as? [String: String] ?? [:]
    if !headers.isEmpty {
      playerHeaders[playerId] = headers
      refreshCacheHeaders()
    }
    // 探测视频大小可能要等一次网络往返，创建播放器放到回调里完成
    PlayerKitCache.shared.prepare(url: url, headers: headers) { [weak self] playbackURL in
      guard let self else { return }
      guard !self.detached else {
        result(FlutterError(code: "detached", message: "Plugin detached", details: nil))
        return
      }
      let proxied = playbackURL != url
      let player = PlayerKitPlayer(
        playerId: playerId,
        registry: self.registrar.textures(),
        messenger: self.registrar.messenger(),
        url: playbackURL,
        // 走代理时回源头由 KTV 统一注入，传给 AVURLAsset 只会发给本地代理
        headers: proxied ? nil : headers,
        bufferMaxMs: (arguments["bufferMaxMs"] as? NSNumber)?.intValue ?? 4000,
        looping: arguments["looping"] as? Bool ?? false,
        speed: (arguments["speed"] as? NSNumber)?.floatValue ?? 1,
        mixWithOthers: arguments["mixWithOthers"] as? Bool ?? false
      )
      self.players[playerId] = player
      self.playerSources[playerId] = url
      result(["playerId": playerId, "textureId": player.textureId])
    }
  }

  /// KTV 的 additional headers 是全局的，按当前所有播放器合并，避免无头播放器把鉴权头清掉
  private func refreshCacheHeaders() {
    let merged = playerHeaders.values.reduce(into: [String: String]()) { result, headers in
      result.merge(headers) { _, new in new }
    }
    PlayerKitCache.shared.setHeaders(merged)
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    detached = true
    players.values.forEach { $0.dispose() }
    players.removeAll()
    playerHeaders.removeAll()
    playerSources.removeAll()
    PlayerKitCache.shared.stop()
  }
}
