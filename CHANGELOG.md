# Changelog

## 1.0.0

首个发布版本。

### 核心能力

- 三端原生薄播放器：Android（ExoPlayer / Media3）、iOS（AVPlayer）、OHOS（AVPlayer）。
- 三种播放源：`network` / `file`（应用沙箱绝对路径）/ `asset`（仅 OHOS rawfile）。
- 播放控制：`initialize`、`play`、`pause`、`seekTo`、`setLooping`、`setSpeed`、`setVolume`、`setMixWithOthers`、`dispose`。
- 画面：`buildVideo()` 基于 Flutter Texture，按 `rotation` 自动旋转。
- 状态：`PlayerKitValue` 提供 `isInitialized`、`size`、`rotation`、`duration`、`position`、`buffered`、`isPlaying`、`isBuffering`、`isCompleted`、`errorDescription`。
- 事件：`initialized` / `position` / `buffered` / `isPlaying` / `buffering` / `completed` / `error`。
- `PlayerKitBufferConfig` 四项缓冲参数，支持 `forDuration()` 按时长切换。
- `PlayerKitCache.configure(enabled, maxBytes)` 统一缓存开关与 LRU 容量。

### 平台实现

- **Android**：Media3 ExoPlayer 1.11.1；`SurfaceProducer` 优先、`SurfaceTexture` 兜底；`DefaultHttpDataSource` 支持 headers / 跨协议重定向 / UA；四项缓冲参数全部生效；音频焦点由 `AudioAttributes` 控制；禁用异步 MediaCodec 入队。未引入 `media3-exoplayer-hls`，HLS 直链不支持。
- **iOS**：AVPlayer + `AVPlayerItemVideoOutput` + `CADisplayLink`；`preferredForwardBufferDuration` 由 `maxMs` 换算；`AVMutableVideoComposition` 把 `preferredTransform` 烘焙进像素；`AVAudioSession` 控制混音/焦点。
- **OHOS**：`media.createAVPlayer()`；Flutter Texture 接入；本地文件/rawfile 使用 `fdSrc`；网络源默认走 native C++ 本地代理；`preferredBufferDuration` 以 MB 计、下限 20MB；`buffered` 来自 `CACHED_DURATION`。

### 本地缓存

- **Android**：Media3 `SimpleCache` + `LeastRecentlyUsedCacheEvictor`，目录 `cacheDir/player_kit_video`；对 `http(s)` 源自动走 `CacheDataSource`，失败时降级直连。
- **iOS**：KTVHTTPCache 3.1.0 本地代理；单视频大于 `maxBytes` 时临时抬高内部上限保证可播，空闲 60s 后按 LRU 回收到预算内；需要 `NSAllowsLocalNetworking` ATS 例外；`headers` 为全局回源头。
- **OHOS**：native C++ 本地代理 `libplayer_kit_proxy.so`，目录 `cacheDir/player_kit_video`，按 URL + 2MB 分段写入并支持 Range 命中、重启恢复与 `maxBytes` 分段级 LRU 淘汰；上游把 `https://` 降级为 `http://`，`.m3u8` 与带 `headers` 的源不走代理。

### 稳定性

- `initialize()` 默认 15s 超时；超时释放原生 player 并抛 `initialization_timeout`。
- 已起播后的网络错误三端统一自动重试：1s / 2s / 3s 退避，10s 超时；期间上报 `isBuffering=true` 与 `isPlaying=false`，重试时保留当前位置，成功后重新上报 `initialized` 并恢复播放。
  - Android / OHOS：重新 `prepare()` 并 seek 回原位；
  - iOS：替换 `AVPlayerItem`、重建 video output 与 KVO 监听，避免 failed 态永久失效。
- `PlayerKitValue.copyWith(clearError:)` 在恢复播放或缓冲时清空 `errorDescription`；`initialized` 事件不再用 0 覆盖已知时长。
- `seekTo()` 后 2s 内丢弃偏差超过 400ms 的旧 `position` 事件。
- 初始化完成前的控制指令排队，`initialized` 后按序补发。
- OHOS 修复 `buffered` 落后于播放位置的问题（改用 `CACHED_DURATION`）。
- iOS 修复本地文件绝对路径未转 file URL 的问题。

### 已知限制

- 1.0.0 不含 DRM、HDR、PiP、字幕、音轨切换、播放列表、投屏、后台播放。
- Android 不支持 HLS；iOS 的 HLS 会走 KTV 代理，但**未做专项真机验证**。
- iOS 的 KTV `headers` 是全局状态，多个不同鉴权头并发播放会互相覆盖。
- OHOS 代理只消除 HTTPS/HTTP2 下的 31s 永久死锁；高码率长视频（如 12Mbps 1080p）仍可能出现周期性 4–8s 停顿。根治方案是服务端 `ffmpeg -c copy -movflags +faststart` 重封装（faststart + 紧密交织）。
- 缓存默认按完整 URL 做 key，带时效签名/token 的 URL 无法命中。
