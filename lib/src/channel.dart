import 'package:flutter/services.dart';

/// 与原生端约定的通道名，协议见 README。
abstract final class PlayerKitChannel {
  static const MethodChannel methods = MethodChannel('player_kit/methods');

  static EventChannel events(int playerId) =>
      EventChannel('player_kit/events/$playerId');
}
