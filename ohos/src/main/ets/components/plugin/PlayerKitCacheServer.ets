import proxy from 'libplayer_kit_proxy.so';
import { common } from '@kit.AbilityKit';

const TAG: string = 'PlayerKitCacheServer';
const CACHE_SUBDIR: string = 'player_kit_video';

// 设备内 native HTTP/1.1 代理，磁盘缓存与 LRU 回收在 native 侧完成
export default class PlayerKitCacheServer {
  private static instance: PlayerKitCacheServer | null = null;

  static getInstance(): PlayerKitCacheServer {
    if (PlayerKitCacheServer.instance == null) {
      PlayerKitCacheServer.instance = new PlayerKitCacheServer();
    }
    return PlayerKitCacheServer.instance;
  }

  private enabled: boolean = false;
  private port: number = 0;

  private constructor() {
  }

  configure(context: common.Context, enabled: boolean, maxBytes: number): boolean {
    if (!enabled) {
      this.stop();
      return false;
    }
    const port: number = proxy.start(context.cacheDir + '/' + CACHE_SUBDIR, maxBytes) as number;
    this.port = port;
    this.enabled = port > 0;
    console.info(`${TAG} start port=${port} max=${maxBytes}`);
    return this.enabled;
  }

  // 带 headers 的源暂不走代理；m3u8 交给 AVPlayer 直连
  proxyUrl(url: string, headers: Record<string, string>): string {
    if (!this.enabled) {
      return url;
    }
    if (Object.keys(headers).length > 0 || url.toLowerCase().includes('.m3u8')) {
      return url;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return url;
    }
    const proxied: string = proxy.proxyUrl(url) as string;
    console.info(`${TAG} proxy=${proxied}`);
    return proxied.length > 0 ? proxied : url;
  }

  stop(): void {
    if (this.port > 0) {
      proxy.stop();
      console.info(`${TAG} stop`);
    }
    this.enabled = false;
    this.port = 0;
  }
}
