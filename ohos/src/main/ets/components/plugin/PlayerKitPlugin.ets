import {
  BinaryMessenger,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  TextureRegistry
} from '@ohos/flutter_ohos';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import PlayerKitPlayer from './PlayerKitPlayer';
import PlayerKitCacheServer from './PlayerKitCacheServer';

const CHANNEL_NAME: string = 'player_kit/methods';

export default class PlayerKitPlugin implements FlutterPlugin, MethodCallHandler {
  private channel: MethodChannel | null = null;
  private messenger: BinaryMessenger | null = null;
  private textureRegistry: TextureRegistry | null = null;
  private context: common.Context | null = null;
  private players: Map<number, PlayerKitPlayer> = new Map<number, PlayerKitPlayer>();
  private nextPlayerId: number = 1;

  getUniqueClassName(): string {
    return 'PlayerKitPlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.messenger = binding.getBinaryMessenger();
    this.textureRegistry = binding.getTextureRegistry();
    this.context = binding.getApplicationContext();
    this.channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL_NAME);
    this.channel.setMethodCallHandler(this);
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
    this.players.forEach((player: PlayerKitPlayer) => {
      player.dispose();
    });
    this.players.clear();
    PlayerKitCacheServer.getInstance().stop();
    this.messenger = null;
    this.textureRegistry = null;
    this.context = null;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method == 'cacheConfigure') {
      const enabled: boolean = call.argument('enabled') ?? false;
      const maxBytes: number = call.argument('maxBytes') ?? 200 * 1024 * 1024;
      const context = this.context;
      const ready: boolean = context != null &&
        PlayerKitCacheServer.getInstance().configure(context, enabled, maxBytes);
      result.success(ready);
      return;
    }
    if (call.method == 'create') {
      this.create(call, result);
      return;
    }
    const playerId: number = call.argument('playerId') ?? -1;
    const player = this.players.get(playerId);
    if (player == null) {
      result.error('player_not_found', 'No player for ' + playerId, null);
      return;
    }
    switch (call.method) {
      case 'dispose':
        this.players.delete(playerId);
        player.dispose();
        break;
      case 'play':
        player.play();
        break;
      case 'pause':
        player.pause();
        break;
      case 'seekTo':
        player.seekTo(call.argument('positionMs') ?? 0);
        break;
      case 'setLooping':
        player.setLooping(call.argument('looping') ?? false);
        break;
      case 'setSpeed':
        player.setSpeed(call.argument('speed') ?? 1.0);
        break;
      case 'setVolume':
        player.setVolume(call.argument('volume') ?? 1.0);
        break;
      case 'setMixWithOthers':
        player.setMixWithOthers(call.argument('mixWithOthers') ?? false);
        break;
      default:
        result.notImplemented();
        return;
    }
    result.success(null);
  }

  private create(call: MethodCall, result: MethodResult): void {
    const url: string = call.argument('url') ?? '';
    const messenger = this.messenger;
    const textureRegistry = this.textureRegistry;
    if (url.length == 0 || messenger == null || textureRegistry == null) {
      result.error('invalid_arguments', 'url is required', null);
      return;
    }
    let headers: Record<string, string> = {};
    const rawHeaders: ESObject = call.argument('headers');
    if (rawHeaders != null) {
      headers = rawHeaders as Record<string, string>;
    }
    const playerId: number = this.nextPlayerId++;
    const player = new PlayerKitPlayer(
      playerId,
      messenger,
      textureRegistry,
      url,
      headers,
      call.argument('bufferMaxMs') ?? 4000,
      call.argument('looping') ?? false,
      call.argument('speed') ?? 1.0,
      call.argument('volume') ?? 1.0,
      call.argument('source') ?? 'network',
      this.context,
      call.argument('mixWithOthers') ?? false
    );
    this.players.set(playerId, player);
    result.success({
      playerId: playerId,
      textureId: player.textureId
    });
    player.start().catch((error: BusinessError) => {
      player.notifyError('playback', error.code + ': ' + error.message);
    });
  }
}
