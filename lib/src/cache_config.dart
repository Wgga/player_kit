import 'package:flutter/services.dart';

import 'channel.dart';

/// 本地缓存配置，进程级单例。
///
/// Android / iOS / OHOS 均生效；OHOS 当前只启动本地代理，[maxBytes] 预留未参与淘汰。
/// 需要在创建第一个播放器之前调用一次。
abstract final class PlayerKitCache {
  static const int defaultMaxBytes = 200 * 1024 * 1024;

  static bool _enabled = false;
  static int _maxBytes = defaultMaxBytes;

  static bool get isEnabled => _enabled;

  static int get maxBytes => _maxBytes;

  /// 开启/关闭本地缓存并设置 LRU 容量上限。
  ///
  /// 返回是否真正生效：Android/iOS/OHOS 返回 true；OHOS 的 [maxBytes] 未生效。
  static Future<bool> configure({
    bool enabled = true,
    int maxBytes = defaultMaxBytes,
  }) async {
    _maxBytes = maxBytes;
    _enabled = false;
    try {
      final bool? applied = await PlayerKitChannel.methods.invokeMethod<bool>(
        'cacheConfigure',
        <String, dynamic>{'enabled': enabled, 'maxBytes': maxBytes},
      );
      _enabled = enabled && (applied ?? false);
    } on MissingPluginException {
      _enabled = false;
    } on PlatformException {
      _enabled = false;
    }
    return _enabled;
  }
}
