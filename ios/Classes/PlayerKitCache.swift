import Foundation
import KTVHTTPCache

/// 进程级 HTTP 代理缓存。KTVHTTPCache 的代理、缓存目录都是全局单例，
/// 必须在创建第一个播放器之前配置。
///
/// KTV 在下载前会校验「现有缓存 + 本次请求长度」不超过 maxCacheLength，
/// 单视频大于上限时它会直接报错，所以这里按视频大小临时抬高上限，
/// 空闲后再按宿主的 maxBytes 做 LRU 回收。
final class PlayerKitCache {
  static let shared = PlayerKitCache()

  static let defaultMaxBytes: Int64 = 200 * 1024 * 1024

  private static let minMaxBytes: Int64 = 16 * 1024 * 1024
  private static let maxMaxBytes: Int64 = 2 * 1024 * 1024 * 1024
  private static let capSlackBytes: Int64 = 16 * 1024 * 1024
  private static let pruneDelay: TimeInterval = 60

  private let lock = NSLock()
  private var enabled = false
  private var budget = PlayerKitCache.defaultMaxBytes
  private var cap = PlayerKitCache.defaultMaxBytes
  private var activeURLs: Set<String> = []
  private var lastAccess: [String: Date] = [:]
  private var pruneWorkItem: DispatchWorkItem?

  private init() {}

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return enabled
  }

  /// 开启/关闭代理缓存并设置 LRU 预算，返回代理是否真正可用。
  @discardableResult
  func configure(enabled: Bool, maxBytes: Int64) -> Bool {
    lock.lock()
    budget = min(max(maxBytes, Self.minMaxBytes), Self.maxMaxBytes)
    cancelPruneLocked()

    guard enabled else {
      self.enabled = false
      if KTVHTTPCache.proxyIsRunning() {
        KTVHTTPCache.proxyStop()
      }
      lock.unlock()
      return false
    }

    if activeURLs.isEmpty {
      setCapLocked(budget)
    }
    let started: Bool
    if KTVHTTPCache.proxyIsRunning() {
      started = true
    } else {
      // ObjC 的 NSError** 在 Swift 里导入为 throws
      do {
        try KTVHTTPCache.proxyStart()
        started = KTVHTTPCache.proxyIsRunning()
      } catch {
        NSLog("player_kit cache proxy start failed: \(error.localizedDescription)")
        started = false
      }
    }
    self.enabled = started
    lock.unlock()

    // 上次进程被杀可能留下超预算的缓存，空闲一会儿再按 LRU 回收
    if started {
      schedulePrune()
    }
    return started
  }

  /// 解析可播放地址：必要时先探测视频大小并调整 KTV 上限，再换成代理地址。
  /// 探测失败时退回直连，保证播放不被缓存拖累。
  func prepare(url: URL, headers: [String: String], completion: @escaping (URL) -> Void) {
    guard isEnabled else {
      completion(url)
      return
    }
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
      completion(url)
      return
    }

    let key = url.absoluteString
    contentLength(for: url, headers: headers) { [weak self] length in
      guard let self else {
        completion(url)
        return
      }
      guard self.isEnabled else {
        completion(url)
        return
      }
      self.lock.lock()
      if let length, length > self.budget {
        // 单视频超过预算时临时抬高上限，否则 KTV 会以 -192701 拒绝请求
        self.setCapLocked(max(length + Self.capSlackBytes, self.cap))
      }
      self.lastAccess[key] = Date()
      self.activeURLs.insert(key)
      self.cancelPruneLocked()
      self.lock.unlock()

      let proxied = self.proxyURL(for: url)
      completion(proxied)
    }
  }

  /// 播放器销毁后解除占用；全部空闲时延迟回收，避免刚退出又进入时缓存被删。
  func release(url: URL) {
    let key = url.absoluteString
    lock.lock()
    activeURLs.remove(key)
    lastAccess[key] = Date()
    let idle = activeURLs.isEmpty && enabled
    lock.unlock()
    if idle {
      schedulePrune()
    }
  }

  /// 回源请求头。KTV 的 additional headers 是全局状态，调用方需合并所有在用播放器的头。
  func setHeaders(_ headers: [String: String]) {
    KTVHTTPCache.downloadSetAdditionalHeaders(headers)
  }

  func stop() {
    lock.lock()
    defer { lock.unlock() }
    enabled = false
    activeURLs.removeAll()
    cancelPruneLocked()
    if KTVHTTPCache.proxyIsRunning() {
      KTVHTTPCache.proxyStop()
    }
  }

  // MARK: - Private

  private func proxyURL(for url: URL) -> URL {
    guard let proxied = KTVHTTPCache.proxyURL(withOriginalURL: url) else { return url }
    // KTV 生成的是 localhost，AVPlayer 可能优先解析到 ::1；统一改成回环 IPv4
    var components = URLComponents(url: proxied, resolvingAgainstBaseURL: false)
    if components?.host == "localhost" {
      components?.host = "127.0.0.1"
    }
    return components?.url ?? proxied
  }

  private func setCapLocked(_ value: Int64) {
    cap = value
    KTVHTTPCache.cacheSetMaxCacheLength(value)
  }

  private func schedulePrune() {
    lock.lock()
    cancelPruneLocked()
    let item = DispatchWorkItem { [weak self] in
      self?.pruneToBudget()
    }
    pruneWorkItem = item
    lock.unlock()
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.pruneDelay, execute: item)
  }

  private func cancelPruneLocked() {
    pruneWorkItem?.cancel()
    pruneWorkItem = nil
  }

  /// 空闲时把缓存总量回收宿主配置的预算内，保留最近播放的条目
  private func pruneToBudget() {
    lock.lock()
    guard enabled, activeURLs.isEmpty else {
      lock.unlock()
      return
    }
    pruneWorkItem = nil
    var total = KTVHTTPCache.cacheTotalCacheLength()
    if total > budget {
      let allItems: [KTVHCDataCacheItem] = KTVHTTPCache.cacheAllCacheItems()
      var expired: [KTVHCDataCacheItem] = []
      for item in allItems {
        if !activeURLs.contains(item.url.absoluteString) {
          expired.append(item)
        }
      }
      expired.sort { lhs, rhs in
        let left = lastAccess[lhs.url.absoluteString] ?? .distantPast
        let right = lastAccess[rhs.url.absoluteString] ?? .distantPast
        return left < right
      }
      for item in expired {
        if total <= budget {
          break
        }
        KTVHTTPCache.cacheDelete(with: item.url)
        total -= item.cacheLength
      }
    }
    // 有正在写入、删不掉的条目时不要把上限压回预算，否则下一次请求会被 KTV 拒绝
    setCapLocked(max(budget, total))
    lock.unlock()
  }

  /// HEAD 取 Content-Length，部分 CDN 不支持 HEAD 时退回 Range 0-0 读 Content-Range
  private func contentLength(
    for url: URL,
    headers: [String: String],
    completion: @escaping (Int64?) -> Void
  ) {
    var head = URLRequest(url: url)
    head.httpMethod = "HEAD"
    head.timeoutInterval = 3
    headers.forEach { head.setValue($1, forHTTPHeaderField: $0) }
    URLSession.shared.dataTask(with: head) { [weak self] _, response, _ in
      if let http = response as? HTTPURLResponse,
         (200..<400).contains(http.statusCode),
         let value = http.value(forHTTPHeaderField: "Content-Length"),
         let length = Int64(value) {
        self?.finishProbe(length, completion: completion)
        return
      }
      self?.probeWithRange(url: url, headers: headers, completion: completion)
    }.resume()
  }

  private func probeWithRange(
    url: URL,
    headers: [String: String],
    completion: @escaping (Int64?) -> Void
  ) {
    var request = URLRequest(url: url)
    request.timeoutInterval = 3
    request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
    headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
    Task { [weak self] in
      var length: Int64?
      do {
        // 只拿响应头，读到头就取消，避免服务端不支持 Range 时把整个文件拉下来
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        bytes.task.cancel()
        if let http = response as? HTTPURLResponse,
           let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let totalPart = contentRange.split(separator: "/").last,
           let value = Int64(totalPart.trimmingCharacters(in: .whitespaces)) {
          length = value
        }
      } catch {
        length = nil
      }
      self?.finishProbe(length, completion: completion)
    }
  }

  private func finishProbe(_ length: Int64?, completion: @escaping (Int64?) -> Void) {
    DispatchQueue.main.async {
      completion(length)
    }
  }
}
