# player_kit

三端原生薄播放器插件：只提供「画面 + 状态 + 缓冲区间」，不含任何 UI、手势、控制栏。

当前版本：**1.0.0**（首个发布版本）。

| 平台 | 内核 | 纹理 | 本地缓存 |
|---|---|---|---|
| Android | ExoPlayer / Media3 1.11.1 | `TextureRegistry.createSurfaceProducer()` | Media3 `SimpleCache` + LRU |
| iOS | AVPlayer | `AVPlayerItemVideoOutput` + `CADisplayLink` → `FlutterTexture` | KTVHTTPCache 3.1.0 本地代理 |
| OHOS | AVPlayer（`media.createAVPlayer`） | `TextureRegistry.createSurfaceTexture()` | native C++ 本地代理 + 磁盘分片缓存与 LRU |

- 不依赖、不包含 `fvp` / `media_kit` / `video_player` / `flutter_aliplayer` / FFmpeg；
- Android 走 ExoPlayer 网络栈；iOS 默认 AVPlayer，开启缓存后走 KTV 本地代理；OHOS 网络源默认走设备内 native HTTP 代理（带磁盘缓存），再交给 AVPlayer；
- `buffered` 上报原生最近一次缓冲区间，三端语义一致；
- 1.0.0 不含 DRM、HDR、PiP、字幕、音轨切换、播放列表、投屏、后台播放。

## 环境要求

- Android：`minSdk 24`
- iOS：`15.0+`
- OHOS：`compatibleSdkVersion 5.0.5(17)` 及以上

## 安装

```yaml
dependencies:
  player_kit:
    git:
      url: https://github.com/Wgga/player_kit.git
      ref: v1.0.0
```

本地开发可直接用路径依赖：

```yaml
dependencies:
  player_kit:
    path: ../plugins/player_kit
```

## 快速开始

```dart
final controller = PlayerKitController.network(
  url,
  headers: const {'Referer': 'https://example.com'},
  buffer: const PlayerKitBufferConfig(
    minMs: 3000,
    maxMs: 10000,
    forPlaybackMs: 1000,
    forPlaybackAfterRebufferMs: 2000,
  ),
  looping: false,
  speed: 1.0,
  mixWithOthers: false,
);

await controller.initialize(); // 等待 initialized / error，默认 15s 超时
// UI：controller.buildVideo()
await controller.play();
await controller.pause();
await controller.seekTo(const Duration(seconds: 30));
await controller.setSpeed(1.5);
await controller.setVolume(0.5);
await controller.setLooping(true);
await controller.setMixWithOthers(true); // 不抢音频焦点，默认 false
await controller.dispose(); // 幂等
```

- `initialize()` 默认 15s 超时；超时会释放原生 player，写入 `errorDescription`，并以 `PlatformException(code: initialization_timeout)` 结束。
- 已起播后的网络错误会自动重试：按 1s / 2s / 3s 退避，10s 内恢复；期间 `isBuffering=true`、`isPlaying=false`，重试成功会保留原播放位置并清空 `errorDescription`，最终超时上报 `network retry timeout`。
- `seekTo()` 后 2s 内会丢弃偏差超过 400ms 的旧 `position` 事件，避免松手时进度条先回跳。
- 初始化完成前的 `play/pause/seek/setSpeed/...` 会先排队，`initialized` 后按序补发。

## 播放源

```dart
// 网络
final network = PlayerKitController.network(
  'https://example.com/video.mp4',
  headers: const {'Referer': 'https://example.com'},
);

// 应用沙箱内的绝对路径
final file = PlayerKitController.file('/data/.../video.mp4');

// HAP 内的 rawfile 资源（仅 OHOS）
final asset = PlayerKitController.asset('1.mp4');
```

| 平台 | `file` | `asset` |
|---|---|---|
| Android | `MediaItem.fromUri(path)`，支持绝对路径 | 不支持 |
| iOS | 绝对路径自动转 `fileURLWithPath` | 不支持 |
| OHOS | `fdSrc` | rawfile `fdSrc`（保留 offset/length） |

`headers` 在 Android / iOS / OHOS 均可用；OHOS 带 headers 的网络源不走本地代理，直接交给 AVPlayer。

## API 概览

| 成员 | 说明 |
|---|---|
| `PlayerKitController.network/file/asset` | 三种播放源 |
| `initialize({timeout})` | 初始化，默认 15s 超时 |
| `play/pause/seekTo/setLooping/setSpeed/setVolume/setMixWithOthers` | 播放控制 |
| `dispose()` | 释放 player、纹理和事件通道，幂等 |
| `buildVideo()` | 返回内部 `Texture` 组件 |
| `value` | 当前 `PlayerKitValue` |
| `isInitialized` | 是否已完成初始化 |

### PlayerKitValue

| 字段 | 说明 |
|---|---|
| `isInitialized` | 是否初始化完成 |
| `size` | 视频分辨率 |
| `rotation` | 旋转角度；iOS 已把 transform 烘焙进像素，恒为 0 |
| `duration` | 总时长 |
| `position` | 当前播放位置 |
| `buffered` | 最近一次缓冲区间（`DurationRange` 列表），每次事件整体替换 |
| `isPlaying` | 是否正在播放 |
| `isBuffering` | 是否处于缓冲中 |
| `isCompleted` | 是否播放完成 |
| `errorDescription` | 最近一次错误描述；恢复播放/缓冲后清空，初始化超时与最终失败时保留 |

### 事件

`EventChannel` 推送以下事件，Dart 侧已转换为 `PlayerKitValue`：

- `initialized`
- `position`
- `buffered`
- `isPlaying`
- `buffering`
- `completed`
- `error`

## 缓冲配置

四项参数全部由宿主通过 `PlayerKitBufferConfig` 下发：

| `PlayerKitBufferConfig` | Android（ExoPlayer） | iOS（AVPlayer） | OHOS（AVPlayer） |
|---|---|---|---|
| `minMs` | `minBufferMs` | 无对应，忽略 | 无对应，忽略 |
| `maxMs` | `maxBufferMs` | `preferredForwardBufferDuration = maxMs / 1000 * max(rate, 1)` | `preferredBufferDuration = max(20, maxMs / 1000 * max(speed, 1))`（MB） |
| `forPlaybackMs` | `bufferForPlaybackMs` | 无对应，忽略 | 无对应，忽略 |
| `forPlaybackAfterRebufferMs` | `bufferForPlaybackAfterRebufferMs` | 无对应，忽略 | 无对应，忽略 |

默认值 `1000 / 4000 / 1000 / 2000`；`PlayerKitBufferConfig.forDuration()` 只按视频时长切换 `maxMs`（≥2 分钟 10s，否则 4s）。

Android 端会对越界值就地钳制，保证 `maxBufferMs >= minBufferMs >= bufferForPlaybackMs / bufferForPlaybackAfterRebufferMs >= 0`。OHOS 的 MB / 秒换算按 1MB≈1s 估算，与实际码率无关。

## 本地缓存

宿主只需在创建第一个播放器之前配置一次：

```dart
final bool enabled = await PlayerKitCache.configure(
  enabled: true,
  maxBytes: 150 * 1024 * 1024,
);
```

- `maxBytes` 会被原生端钳制到 **16MB – 2GB**，默认 200MB。
- 缓存是进程级单例；运行中修改 `maxBytes` 不会重建，关闭缓存前需 `dispose` 所有播放器。
- 默认按完整 URL 做 key：带时效签名/token 的 URL 每次不同会无法命中，需要服务端提供稳定地址。

### Android

- Media3 `SimpleCache` + `LeastRecentlyUsedCacheEvictor(maxBytes)`；
- 目录：`cacheDir/player_kit_video`；
- 对 `http(s)` 源自动包一层 `CacheDataSource`，失败时 `FLAG_IGNORE_CACHE_ON_ERROR` 降级直连；
- 未引入 `media3-exoplayer-hls`，HLS 直链不支持。

### iOS

- KTVHTTPCache 3.1.0 本地代理：AVPlayer 播放 `http://127.0.0.1:<port>/...`；
- 支持 `http(s)` 源（包括 `.m3u8`）；**MP4 已真机验证，HLS 未做专项验证**；
- KTV 在下载前会校验「现有缓存 + 本次请求长度 ≤ maxCacheLength」，单视频超过上限会报 `-192701` 并播放失败。因此 iOS 侧会先探测视频大小，超过 `maxBytes` 时临时把内部上限抬到视频大小 + 16MB，保证边播边存；磁盘峰值约等于该视频大小；
- 全部播放器销毁 60s 后（或启动后 60s 仍空闲）按 LRU 回收到 `maxBytes` 以内，回收时跳过正在播放的条目；
- 需要本地回环的 ATS 例外，宿主 `Info.plist` 加：

```xml
<key>NSAppTransportSecurity</key>
<dict>
  <key>NSAllowsLocalNetworking</key>
  <true/>
</dict>
```

- `headers` 是 KTV 代理的全局回源头，多个不同鉴权头的视频并发播放会互相覆盖（按后创建者生效）。

### OHOS

- native C++ 本地代理 `libplayer_kit_proxy.so`，AVPlayer 播放 `http://127.0.0.1:<port>/...`；
- 目录：`cacheDir/player_kit_video`，按 URL + 2MB 分段写入 `<key>.<idx>.seg` 与 `.meta`，重启后扫描元数据恢复已缓存分段；
- 命中已缓存区间直接由磁盘响应 `206/200`；未命中则回源并把响应边转发边落盘，支持多个 Range 请求并发写入不同偏移；
- 超出 `maxBytes` 时按分段最近访问时间做区间级 LRU 淘汰，跳过正在读写中的条目：单视频超过预算时只淘汰头部旧分段，保留最近播放的尾部滚动窗口；不支持 `Transfer-Encoding: chunked` 的响应落盘；
- 缓存文件被系统清理导致缺失时自动视为未命中并回源；
- 为绕开 native TLS 依赖，上游把 `https://` 降级为明文 `http://`；
- `.m3u8` 和带 `headers` 的源不走代理，直接交给 AVPlayer；
- `cacheConfigure` 返回 `true` 表示代理已启动。

**OHOS 已知限制**：高码率长视频（例如 12Mbps 的 1080×1920 MP4）仍可能出现周期性 **4–8s 停顿**。已定位到与片源 `moov` 在尾部、音视频物理交织差有关；建议服务端做 `ffmpeg -c copy -movflags +faststart` 重封装（faststart + 紧密交织），或改用低码率档/HLS。客户端代理只能消除 HTTPS/HTTP2 下的 31s 永久死锁，不能保证零停顿。

## 平台细节与已知限制

### Android

- Media3 ExoPlayer 1.11.1，`SurfaceProducer` 优先，`SurfaceTexture` 兜底；
- `DefaultHttpDataSource` 支持 headers、跨协议重定向、UA；
- 解码器过滤 `hisi`，回退默认列表；禁用异步 MediaCodec 入队；
- 音频焦点由 `AudioAttributes` 控制，`mixWithOthers = true` 不抢焦点；
- `looping = true` 使用 `REPEAT_MODE_ALL`，不会上报 `completed`；
- 未引入 `media3-exoplayer-hls`，HLS 直链不支持。

### iOS

- `AVURLAsset` + `AVPlayerItem`，headers 走 `AVURLAssetHTTPHeaderFieldsKey`；
- `AVPlayerItemVideoOutput` + `CADisplayLink` 输出纹理；
- `preferredForwardBufferDuration` 由 `maxMs` 换算，`setSpeed` 时按倍速重算；
- KVO `status` / `timeControlStatus` / `loadedTimeRanges` + 250ms 周期观察者；
- `AVMutableVideoComposition` 把 `preferredTransform` 烘焙进像素，`rotation` 恒为 0；
- 播放结束暂停并 seek 到末尾，循环时回 0；
- `AVAudioSession` 控制混音/焦点。

### OHOS

- `media.createAVPlayer()` 负责解码和渲染，纹理通过 `TextureRegistry` 接入；
- 本地文件与 rawfile 使用 `fdSrc`，rawfile 保留 offset/length；
- 网络源默认经 native 代理并启用磁盘缓存，`headers` / `.m3u8` 直连；
- `preferredBufferDuration` 以 MB 为单位，下限 20MB，无法按毫秒精确控制；
- `buffered` 来自 `bufferingUpdate` 的 `CACHED_DURATION`；没有前方缓存时上报空区间；
- 音频中断、error 先上报再 reset、dispose 竞态、rawfile fd 关闭均已处理。

## 通道协议

**MethodChannel `player_kit/methods`**

| 方法 | 参数 |
|---|---|
| `create` | `{url, source, headers, bufferMinMs, bufferMaxMs, bufferForPlaybackMs, bufferForPlaybackAfterRebufferMs, looping, speed, mixWithOthers}` → `{playerId, textureId}`；`source` 取 `network`（默认）/ `file` / `asset`，仅 OHOS 区分 `asset` |
| `cacheConfigure` | `{enabled, maxBytes}` → 是否生效；Android / iOS / OHOS 均返回 `true` |
| `dispose` | `{playerId}` |
| `play` / `pause` | `{playerId}` |
| `seekTo` | `{playerId, positionMs}` |
| `setLooping` | `{playerId, looping}` |
| `setSpeed` | `{playerId, speed}` |
| `setVolume` | `{playerId, volume}` |
| `setMixWithOthers` | `{playerId, mixWithOthers}`；true 不抢音频焦点，false 独占（默认） |

**EventChannel `player_kit/events/<playerId>`**

```json
{"type":"initialized","width":1920,"height":1080,"rotation":0,"durationMs":178000}
{"type":"position","positionMs":12000}
{"type":"buffered","ranges":[[12000,22000]]}
{"type":"isPlaying","value":true}
{"type":"buffering","value":false}
{"type":"completed"}
{"type":"error","code":"playback","message":"..."}
```

节流：`position` 由系统播放回调驱动（OHOS 为 `timeUpdate`，1s 无回调时轮询兜底）、`buffered` 500ms；所有回调在主线程。原生端会缓存 `create` 到首个 `onListen` 之间的事件，避免初始化竞态。

## 示例与测试

```bash
cd example
flutter run -d android   # Android
flutter run -d ios       # iOS
flutter run -d ohos      # OHOS
```

```bash
flutter analyze
flutter test
```

示例默认播放一个 CDN 上的高码率 MP4（12Mbps），用于验证 OHOS 的代理/缓冲行为；日常演示建议换成本地文件或低码率源。

## License

Apache License 2.0，详见 [LICENSE](LICENSE)。
