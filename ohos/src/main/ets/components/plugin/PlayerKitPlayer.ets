import media from '@ohos.multimedia.media';
import {
  BinaryMessenger,
  EventChannel,
  EventSink,
  Log,
  StreamHandler,
  SurfaceTextureEntry,
  TextureRegistry
} from '@ohos/flutter_ohos';
import { BusinessError } from '@kit.BasicServicesKit';
import { audio } from '@kit.AudioKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import PlayerKitCacheServer from './PlayerKitCacheServer';

const TAG: string = 'PlayerKitPlayer';
const BUFFER_POLL_MS: number = 500;
const POSITION_FALLBACK_MS: number = 1000;
const MAX_PENDING_EVENTS: number = 50;
const MIN_BUFFER_MB: number = 20;
const RETRY_TIMEOUT_MS: number = 10000;

export default class PlayerKitPlayer implements StreamHandler {
  readonly textureId: number;

  private url: string;
  private headers: Record<string, string>;
  private looping: boolean;
  private speed: number;
  private volume: number;
  private source: string;
  private context: common.Context | null;
  private mixWithOthers: boolean;
  private bufferMb: number;

  private avPlayer: media.AVPlayer | null = null;
  private fileFd: number = -1;
  private assetName: string = '';
  private surfaceEntry: SurfaceTextureEntry;
  private eventChannel: EventChannel;
  private eventSink: EventSink | null = null;
  private pendingEvents: ESObject[] = [];

  private initialized: boolean = false;
  private surfaceAttached: boolean = false;
  private disposed: boolean = false;
  private pollingBuffered: boolean = false;
  private bufferedEndMs: number = 0;
  private lastPositionAt: number = 0;
  private resumeAfterInterrupt: boolean = false;
  private timerId: number = -1;
  private playIntent: boolean = false;
  private lastPositionMs: number = 0;
  private retrying: boolean = false;
  private gaveUp: boolean = false;
  private retryAttempt: number = 0;
  private retryPositionMs: number = 0;
  private retryTimerId: number = -1;
  private retryTimeoutTimerId: number = -1;

  constructor(
    playerId: number,
    messenger: BinaryMessenger,
    textureRegistry: TextureRegistry,
    url: string,
    headers: Record<string, string>,
    bufferMaxMs: number,
    looping: boolean,
    speed: number,
    volume: number,
    source: string,
    context: common.Context | null,
    mixWithOthers: boolean
  ) {
    this.url = url;
    this.headers = headers;
    // 与官方长视频示例一致：preferredBufferDuration 以 MB 计，下限 20MB；按起播倍速放大一次
    this.bufferMb = Math.max(
      MIN_BUFFER_MB,
      Math.round(bufferMaxMs * Math.max(speed, 1) / 1000)
    );
    this.looping = looping;
    this.speed = speed;
    this.volume = volume;
    this.source = source;
    this.context = context;
    this.mixWithOthers = mixWithOthers;
    this.surfaceEntry = textureRegistry.registerTexture(textureRegistry.getTextureId());
    this.textureId = this.surfaceEntry.getTextureId();
    this.eventChannel = new EventChannel(messenger, 'player_kit/events/' + playerId);
    this.eventChannel.setStreamHandler(this);
  }

  async start(): Promise<void> {
    const avPlayer: media.AVPlayer = await media.createAVPlayer();
    if (this.disposed) {
      avPlayer.release().catch((error: BusinessError) => {
        Log.e(TAG, 'release after dispose failed: ' + error.message);
      });
      return;
    }
    this.avPlayer = avPlayer;
    this.bindListeners(avPlayer);
    if (this.disposed) {
      return;
    }
    await this.applySource(avPlayer);
    if (this.disposed) {
      return;
    }
  }

  private async applySource(avPlayer: media.AVPlayer): Promise<void> {
    let playUrl: string = this.url;
    if (this.source == 'network') {
      playUrl = PlayerKitCacheServer.getInstance().proxyUrl(this.url, this.headers);
    }
    if (this.source == 'file') {
      this.openFileSource(avPlayer);
    } else if (this.source == 'asset') {
      await this.openAssetSource(avPlayer);
    } else if (Object.keys(this.headers).length > 0) {
      const source: media.MediaSource = media.createMediaSourceWithUrl(playUrl, this.headers);
      await avPlayer.setMediaSource(source);
    } else {
      avPlayer.url = playUrl;
    }
  }

  private openFileSource(avPlayer: media.AVPlayer): void {
    try {
      const file = fileIo.openSync(this.url, fileIo.OpenMode.READ_ONLY);
      this.fileFd = file.fd;
      const descriptor: media.AVFileDescriptor = {
        fd: file.fd,
        offset: 0,
        length: fileIo.statSync(file.fd).size
      };
      avPlayer.fdSrc = descriptor;
    } catch (error) {
      this.notifyError('file', JSON.stringify(error));
    }
  }

  // rawfile 在 HAP 里带 offset，必须用 fdSrc 把 fd/offset/length 一起交给 AVPlayer
  private async openAssetSource(avPlayer: media.AVPlayer): Promise<void> {
    const context = this.context;
    if (context == null) {
      this.notifyError('asset', 'context is null');
      return;
    }
    try {
      const raw = await context.resourceManager.getRawFd(this.url);
      this.fileFd = raw.fd;
      this.assetName = this.url;
      avPlayer.fdSrc = raw;
    } catch (error) {
      this.notifyError('asset', JSON.stringify(error));
    }
  }

  private closeFileSource(): void {
    const assetName = this.assetName;
    if (assetName.length > 0) {
      this.assetName = '';
      this.fileFd = -1;
      const context = this.context;
      if (context != null) {
        context.resourceManager.closeRawFd(assetName).catch((error: BusinessError) => {
          Log.e(TAG, 'close raw fd failed: ' + error.message);
        });
      }
      return;
    }
    if (this.fileFd < 0) {
      return;
    }
    try {
      fileIo.closeSync(this.fileFd);
    } catch (error) {
      Log.e(TAG, 'close file failed: ' + JSON.stringify(error));
    }
    this.fileFd = -1;
  }

  play(): void {
    this.playIntent = true;
    if (this.gaveUp) {
      this.gaveUp = false;
      this.retrying = false;
      this.retryAttempt = 0;
      if (this.retryPositionMs <= 0) {
        this.retryPositionMs = this.lastPositionMs;
      }
      this.scheduleRetry();
      return;
    }
    const avPlayer = this.avPlayer;
    if (avPlayer == null || !this.canControl()) {
      return;
    }
    avPlayer.play().catch((error: BusinessError) => {
      this.notifyError('playback', error.message);
    });
  }

  pause(): void {
    this.playIntent = false;
    const avPlayer = this.avPlayer;
    if (avPlayer == null || !this.canControl()) {
      return;
    }
    avPlayer.pause().catch((error: BusinessError) => {
      this.notifyError('playback', error.message);
    });
  }

  setMixWithOthers(mixWithOthers: boolean): void {
    this.mixWithOthers = mixWithOthers;
    const avPlayer = this.avPlayer;
    if (avPlayer != null && this.canControl()) {
      this.applyInterruptMode(avPlayer);
    }
  }

  private applyInterruptMode(avPlayer: media.AVPlayer): void {
    avPlayer.audioInterruptMode = this.mixWithOthers
      ? audio.InterruptMode.SHARE_MODE
      : audio.InterruptMode.INDEPENDENT_MODE;
  }

  seekTo(positionMs: number): void {
    const target: number = positionMs < 0 ? 0 : positionMs;
    this.lastPositionMs = target;
    if (this.retrying || this.gaveUp) {
      this.retryPositionMs = target;
    }
    const avPlayer = this.avPlayer;
    if (avPlayer == null || !this.canControl()) {
      return;
    }
    this.bufferedEndMs = target;
    avPlayer.seek(target, media.SeekMode.SEEK_CLOSEST);
    this.send({
      type: 'position',
      positionMs: target
    });
  }

  setLooping(looping: boolean): void {
    this.looping = looping;
    const avPlayer = this.avPlayer;
    if (avPlayer != null && this.canControl()) {
      avPlayer.loop = looping;
    }
  }

  setSpeed(speed: number): void {
    this.speed = speed;
    const avPlayer = this.avPlayer;
    if (avPlayer == null || !this.canControl()) {
      return;
    }
    try {
      avPlayer.setSpeed(this.toPlaybackSpeed(speed));
    } catch (error) {
      Log.e(TAG, 'setSpeed failed: ' + JSON.stringify(error));
    }
  }

  setVolume(volume: number): void {
    this.volume = volume;
    const avPlayer = this.avPlayer;
    if (avPlayer != null && this.canControl()) {
      avPlayer.setVolume(volume);
    }
  }

  notifyError(code: string, message: string): void {
    this.send({
      type: 'error',
      code: code,
      message: message
    });
  }

  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    if (this.retryTimerId >= 0) {
      clearTimeout(this.retryTimerId);
      this.retryTimerId = -1;
    }
    if (this.retryTimeoutTimerId >= 0) {
      clearTimeout(this.retryTimeoutTimerId);
      this.retryTimeoutTimerId = -1;
    }
    const avPlayer = this.avPlayer;
    this.avPlayer = null;
    this.eventSink = null;
    this.pendingEvents = [];
    if (avPlayer != null) {
      avPlayer.off('stateChange');
      avPlayer.off('timeUpdate');
      avPlayer.off('bufferingUpdate');
      avPlayer.off('audioInterrupt');
      avPlayer.off('videoSizeChange');
      avPlayer.off('error');
      avPlayer.release().then(() => {
        this.closeFileSource();
      }).catch((error: BusinessError) => {
        Log.e(TAG, 'release failed: ' + error.message);
        this.closeFileSource();
      });
    }
    this.surfaceEntry.release();
  }

  onListen(args: Object, eventSink: EventSink): void {
    this.eventSink = eventSink;
    const pending: ESObject[] = this.pendingEvents;
    this.pendingEvents = [];
    pending.forEach((event: ESObject) => {
      eventSink.success(event);
    });
  }

  onCancel(args: Object): void {
    this.eventSink = null;
  }

  private bindListeners(avPlayer: media.AVPlayer): void {
    avPlayer.on('stateChange', (state: media.AVPlayerState) => {
      this.onStateChange(state);
    });
    avPlayer.on('timeUpdate', (time: number) => {
      this.lastPositionAt = Date.now();
      const position: number = time > 0 ? time : 0;
      this.lastPositionMs = position;
      this.send({
        type: 'position',
        positionMs: position
      });
    });
    avPlayer.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
      this.onBufferingUpdate(infoType, value);
    });
    avPlayer.on('audioInterrupt', (event: audio.InterruptEvent) => {
      this.onAudioInterrupt(event);
    });
    avPlayer.on('videoSizeChange', () => {
      if (this.initialized) {
        this.emitInitialized();
      }
    });
    avPlayer.on('error', (error: BusinessError) => {
      if (this.disposed) {
        return;
      }
      const message: string = error.code + ': ' + error.message;
      if (this.initialized && this.source === 'network') {
        let current: number = 0;
        try {
          current = avPlayer.currentTime > 0 ? avPlayer.currentTime : 0;
        } catch (err) {
          Log.e(TAG, 'read position failed: ' + JSON.stringify(err));
          current = 0;
        }
        this.retryPositionMs = current > 0 ? current : this.lastPositionMs;
        this.scheduleRetry();
      } else {
        this.notifyError('playback', message);
      }
      avPlayer.reset().catch((err: BusinessError) => {
        Log.e(TAG, 'reset failed: ' + err.message);
      });
    });
    this.startBufferTimer();
  }

  private scheduleRetry(): void {
    if (this.disposed) {
      return;
    }
    if (!this.retrying) {
      this.retrying = true;
      this.gaveUp = false;
      this.retryAttempt = 0;
      if (this.retryTimeoutTimerId >= 0) {
        clearTimeout(this.retryTimeoutTimerId);
        this.retryTimeoutTimerId = -1;
      }
      this.retryTimeoutTimerId = setTimeout(() => {
        this.retryTimeoutTimerId = -1;
        this.giveUpRetry();
      }, RETRY_TIMEOUT_MS);
    }
    this.retryAttempt++;
    if (this.retryTimerId >= 0) {
      clearTimeout(this.retryTimerId);
      this.retryTimerId = -1;
    }
    const delay: number = Math.min(this.retryAttempt * 1000, 3000);
    this.send({
      type: 'isPlaying',
      value: false
    });
    this.send({
      type: 'buffering',
      value: true
    });
    this.retryTimerId = setTimeout(() => {
      this.retryTimerId = -1;
      this.retryLoad();
    }, delay);
  }

  private giveUpRetry(): void {
    if (this.disposed || !this.retrying) {
      return;
    }
    if (this.retryTimerId >= 0) {
      clearTimeout(this.retryTimerId);
      this.retryTimerId = -1;
    }
    if (this.retryTimeoutTimerId >= 0) {
      clearTimeout(this.retryTimeoutTimerId);
      this.retryTimeoutTimerId = -1;
    }
    this.retrying = false;
    this.gaveUp = true;
    this.retryAttempt = 0;
    const avPlayer = this.avPlayer;
    if (avPlayer != null && avPlayer.state !== 'idle') {
      avPlayer.reset().catch((err: BusinessError) => {
        Log.e(TAG, 'reset after timeout failed: ' + err.message);
      });
    }
    this.send({
      type: 'isPlaying',
      value: false
    });
    this.send({
      type: 'buffering',
      value: false
    });
    this.send({
      type: 'error',
      code: 'network',
      message: 'network retry timeout'
    });
  }

  private retryLoad(): void {
    if (this.disposed || this.gaveUp || !this.retrying) {
      return;
    }
    const avPlayer = this.avPlayer;
    if (avPlayer == null) {
      return;
    }
    if (avPlayer.state !== 'idle') {
      this.scheduleRetry();
      return;
    }
    this.surfaceAttached = false;
    this.applySource(avPlayer).catch((error: BusinessError) => {
      Log.e(TAG, 'retry source failed: ' + error.message);
      this.scheduleRetry();
    });
  }

  private onStateChange(state: media.AVPlayerState): void {
    if (this.disposed) {
      return;
    }
    switch (state) {
      case 'initialized':
        this.attachSurfaceAndPrepare();
        break;
      case 'prepared':
        this.initialized = true;
        this.applyPlaybackOptions();
        this.emitInitialized();
        if (this.retrying) {
          this.retrying = false;
          this.gaveUp = false;
          this.retryAttempt = 0;
          if (this.retryTimeoutTimerId >= 0) {
            clearTimeout(this.retryTimeoutTimerId);
            this.retryTimeoutTimerId = -1;
          }
          const target: number = this.retryPositionMs;
          this.retryPositionMs = 0;
          if (target > 0) {
            try {
              this.avPlayer?.seek(target, media.SeekMode.SEEK_CLOSEST);
            } catch (error) {
              Log.e(TAG, 'retry seek failed: ' + JSON.stringify(error));
            }
          }
          this.send({
            type: 'buffering',
            value: false
          });
          if (this.playIntent) {
            this.play();
          } else {
            this.send({
              type: 'isPlaying',
              value: false
            });
          }
          break;
        }
        break;
      case 'playing':
        this.send({
          type: 'isPlaying',
          value: true
        });
        this.send({
          type: 'buffering',
          value: false
        });
        break;
      case 'paused':
      case 'stopped':
        this.send({
          type: 'isPlaying',
          value: false
        });
        break;
      case 'completed':
        if (!this.looping) {
          this.playIntent = false;
        }
        this.send({
          type: 'completed'
        });
        this.send({
          type: 'isPlaying',
          value: false
        });
        break;
      default:
        break;
    }
  }

  // 官方长视频示例：initialized 状态设 surfaceId、缓冲策略，再 prepare
  private attachSurfaceAndPrepare(): void {
    const avPlayer = this.avPlayer;
    if (avPlayer == null || this.surfaceAttached || this.disposed) {
      return;
    }
    try {
      avPlayer.surfaceId = this.surfaceEntry.getSurfaceId().toString();
    } catch (error) {
      Log.e(TAG, 'attach surface failed: ' + JSON.stringify(error));
      return;
    }
    this.surfaceAttached = true;
    const strategy: media.PlaybackStrategy = {
      preferredBufferDuration: this.bufferMb,
      showFirstFrameOnPrepare: true
    };
    avPlayer.setPlaybackStrategy(strategy).then(() => {
      avPlayer.prepare().catch((error: BusinessError) => {
        this.notifyError('playback', error.code + ': ' + error.message);
      });
    }).catch((error: BusinessError) => {
      Log.e(TAG, 'setPlaybackStrategy failed: ' + error.message);
      avPlayer.prepare().catch((err: BusinessError) => {
        this.notifyError('playback', err.code + ': ' + err.message);
      });
    });
  }

  private applyPlaybackOptions(): void {
    const avPlayer = this.avPlayer;
    if (avPlayer == null || this.disposed) {
      return;
    }
    try {
      this.applyInterruptMode(avPlayer);
      avPlayer.loop = this.looping;
      avPlayer.setVolume(this.volume);
      avPlayer.setSpeed(this.toPlaybackSpeed(this.speed));
    } catch (error) {
      Log.e(TAG, 'apply options failed: ' + JSON.stringify(error));
    }
  }

  private onBufferingUpdate(infoType: media.BufferingInfoType, value: number): void {
    const avPlayer = this.avPlayer;
    if (this.disposed || avPlayer == null) {
      return;
    }
    if (infoType == media.BufferingInfoType.CACHED_DURATION) {
      // CACHED_DURATION 是当前位置前方已缓存的毫秒数，直接作为缓冲终点
      const position: number = avPlayer.currentTime > 0 ? avPlayer.currentTime : 0;
      this.bufferedEndMs = position + Math.max(value, 0);
      this.emitBufferedRange();
      return;
    }
    if (infoType == media.BufferingInfoType.BUFFERING_START) {
      this.send({
        type: 'buffering',
        value: true
      });
      return;
    }
    if (infoType == media.BufferingInfoType.BUFFERING_END) {
      this.send({
        type: 'buffering',
        value: false
      });
    }
  }

  private onAudioInterrupt(event: audio.InterruptEvent): void {
    if (this.disposed) {
      return;
    }
    if (event.forceType === audio.InterruptForceType.INTERRUPT_FORCE) {
      if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE) {
        this.resumeAfterInterrupt = true;
        this.send({
          type: 'isPlaying',
          value: false
        });
      } else if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP) {
        // 强停后位置已归零，此时恢复会从头播，交给上层决定
        this.resumeAfterInterrupt = false;
        this.send({
          type: 'isPlaying',
          value: false
        });
      }
      return;
    }
    if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_RESUME && this.resumeAfterInterrupt) {
      this.resumeAfterInterrupt = false;
      this.play();
    }
  }

  // buffered 由 CACHED_DURATION 驱动；getPlaybackInfo 只用于 timeUpdate 停更时的位置兜底
  private startBufferTimer(): void {
    if (this.timerId >= 0) {
      return;
    }
    this.timerId = setInterval(() => {
      this.pollBufferedDuration();
    }, BUFFER_POLL_MS);
  }

  private pollBufferedDuration(): void {
    const avPlayer = this.avPlayer;
    if (avPlayer == null || this.disposed || this.pollingBuffered || !this.canControl()) {
      return;
    }
    this.pollingBuffered = true;
    avPlayer.getPlaybackInfo().then((info: media.PlaybackInfo) => {
      this.pollingBuffered = false;
      if (this.disposed) {
        return;
      }
      const now: number = Date.now();
      const position: number = avPlayer.currentTime > 0 ? avPlayer.currentTime : 0;
      // timeUpdate 在部分状态下不回调，用轮询兜底位置
      if (now - this.lastPositionAt > POSITION_FALLBACK_MS) {
        this.lastPositionAt = now;
        this.send({
          type: 'position',
          positionMs: position
        });
      }
    }).catch((error: BusinessError) => {
      this.pollingBuffered = false;
      Log.e(TAG, 'getPlaybackInfo failed: ' + error.message);
    });
  }

  private emitBufferedRange(): void {
    const avPlayer = this.avPlayer;
    if (avPlayer == null || !this.canControl()) {
      return;
    }
    const position: number = avPlayer.currentTime > 0 ? avPlayer.currentTime : 0;
    const duration: number = avPlayer.duration > 0 ? avPlayer.duration : 0;
    let end: number = this.bufferedEndMs;
    if (duration > 0 && end > duration) {
      end = duration;
    }
    if (end <= position) {
      // 没有前方缓存时清空，避免 Dart 侧保留旧区间造成“已缓冲落后于播放位置”
      this.send({
        type: 'buffered',
        ranges: []
      });
      return;
    }
    this.send({
      type: 'buffered',
      ranges: [[position, end]]
    });
  }

  private emitInitialized(): void {
    const avPlayer = this.avPlayer;
    if (avPlayer == null) {
      return;
    }
    const duration: number = avPlayer.duration > 0 ? avPlayer.duration : 0;
    const width: number = avPlayer.width > 0 ? avPlayer.width : 0;
    const height: number = avPlayer.height > 0 ? avPlayer.height : 0;
    this.send({
      type: 'initialized',
      width: width,
      height: height,
      // AVPlayer 已把旋转应用到 surface，宽高也是显示尺寸，无需上层再转
      rotation: 0,
      durationMs: duration
    });
  }

  private canControl(): boolean {
    const avPlayer = this.avPlayer;
    if (avPlayer == null || this.disposed) {
      return false;
    }
    const state: media.AVPlayerState = avPlayer.state;
    return state == 'prepared' || state == 'playing' || state == 'paused'
      || state == 'completed' || state == 'stopped';
  }

  private toPlaybackSpeed(speed: number): media.PlaybackSpeed {
    if (speed <= 0.5) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
    }
    if (speed <= 0.75) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    }
    if (speed <= 1.0) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    }
    if (speed <= 1.25) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    }
    if (speed <= 1.5) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
    }
    if (speed <= 1.75) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    }
    return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
  }

  private send(event: ESObject): void {
    if (this.disposed) {
      return;
    }
    const sink = this.eventSink;
    if (sink != null) {
      sink.success(event);
      return;
    }
    if (this.pendingEvents.length >= MAX_PENDING_EVENTS) {
      this.pendingEvents.shift();
    }
    this.pendingEvents.push(event);
  }
}
