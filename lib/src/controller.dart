import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'buffer_config.dart';
import 'channel.dart';
import 'value.dart';

/// 薄播放器控制器：只负责画面与状态，不含任何 UI 与手势。
class PlayerKitController extends ChangeNotifier {
  PlayerKitController.network(
    String url, {
    Map<String, String>? headers,
    PlayerKitBufferConfig buffer = const PlayerKitBufferConfig(),
    bool looping = false,
    double speed = 1.0,
    bool mixWithOthers = false,
  })  : _url = url,
        _headers = headers,
        _source = 'network',
        _buffer = buffer,
        _looping = looping,
        _speed = speed,
        _mixWithOthers = mixWithOthers;

  /// 播本地文件，[path] 为应用沙箱内的绝对路径。
  PlayerKitController.file(
    String path, {
    PlayerKitBufferConfig buffer = const PlayerKitBufferConfig(),
    bool looping = false,
    double speed = 1.0,
    bool mixWithOthers = false,
  })  : _url = path,
        _headers = null,
        _source = 'file',
        _buffer = buffer,
        _looping = looping,
        _speed = speed,
        _mixWithOthers = mixWithOthers;

  /// 播 HAP 内 rawfile 资源，[name] 为 rawfile 文件名。
  PlayerKitController.asset(
    String name, {
    PlayerKitBufferConfig buffer = const PlayerKitBufferConfig(),
    bool looping = false,
    double speed = 1.0,
    bool mixWithOthers = false,
  })  : _url = name,
        _headers = null,
        _source = 'asset',
        _buffer = buffer,
        _looping = looping,
        _speed = speed,
        _mixWithOthers = mixWithOthers;

  final String _url;
  final Map<String, String>? _headers;
  final String _source;
  final PlayerKitBufferConfig _buffer;

  PlayerKitValue _value = const PlayerKitValue();
  int? _playerId;
  int? _textureId;
  StreamSubscription<dynamic>? _eventSubscription;
  Completer<void>? _initialization;
  bool _looping;
  double _speed;
  double _volume = 1.0;
  bool _mixWithOthers;
  bool _disposed = false;
  final List<_PendingInvoke> _pending = <_PendingInvoke>[];

  Duration? _pendingSeek;
  DateTime? _pendingSeekAt;
  Timer? _initTimer;

  // 原生 seek 完成前会先上报旧位置，偏差超过容差的位置直接丢弃
  static const Duration _seekTolerance = Duration(milliseconds: 400);
  static const Duration _seekTimeout = Duration(seconds: 2);

  PlayerKitValue get value => _value;

  /// 原生纹理 id，未完成 [initialize] 前为 null。
  int? get textureId => _textureId;

  bool get isInitialized => _playerId != null;

  Widget buildVideo() {
    final textureId = _textureId;
    if (textureId == null) {
      return const ColoredBox(color: Color(0xFF000000));
    }
    final Widget video = Texture(textureId: textureId);
    final int quarterTurns = (_value.rotation ~/ 90) % 4;
    if (quarterTurns == 0) {
      return video;
    }
    return RotatedBox(quarterTurns: quarterTurns, child: video);
  }

  /// [timeout] 到期仍未收到 initialized 时释放原生 player 并抛错。
  Future<void> initialize({Duration timeout = const Duration(seconds: 15)}) {
    if (_disposed) {
      return Future<void>.error(StateError('PlayerKitController has been disposed'));
    }
    final pending = _initialization;
    if (pending != null) {
      return pending.future;
    }
    final completer = _initialization = Completer<void>();
    _armInitTimer(timeout);
    unawaited(_create(completer));
    return completer.future;
  }

  Future<void> _create(Completer<void> completer) async {
    try {
      final result = await PlayerKitChannel.methods.invokeMapMethod<String, dynamic>(
        'create',
        <String, dynamic>{
          'url': _url,
          if (_headers != null && _headers.isNotEmpty) 'headers': _headers,
          if (_source != 'network') 'source': _source,
          'bufferMinMs': _buffer.minMs,
          'bufferMaxMs': _buffer.maxMs,
          'bufferForPlaybackMs': _buffer.forPlaybackMs,
          'bufferForPlaybackAfterRebufferMs': _buffer.forPlaybackAfterRebufferMs,
          'looping': _looping,
          'speed': _speed,
          if (_mixWithOthers) 'mixWithOthers': true,
        },
      );
      final playerId = result?['playerId'];
      final textureId = result?['textureId'];
      if (playerId is! int || textureId is! int) {
        throw PlatformException(
          code: 'invalid_response',
          message: 'create returned $result',
        );
      }
      if (_disposed || completer.isCompleted) {
        await _invoke('dispose', <String, dynamic>{'playerId': playerId});
        return;
      }
      _playerId = playerId;
      _textureId = textureId;
      _eventSubscription = PlayerKitChannel.events(playerId)
          .receiveBroadcastStream()
          .listen(_handleEvent, onError: _handleStreamError);
      if (_volume != 1.0) {
        await _invoke('setVolume', <String, dynamic>{'playerId': playerId, 'volume': _volume});
      }
      _notify();
    } catch (error) {
      _value = _value.copyWith(errorDescription: error.toString());
      _completeInitialization(error);
      _notify();
    }
  }

  void _armInitTimer(Duration timeout) {
    _initTimer?.cancel();
    _initTimer = Timer(timeout, _handleInitTimeout);
  }

  void _handleInitTimeout() {
    final completer = _initialization;
    if (_disposed || completer == null || completer.isCompleted) {
      return;
    }
    final playerId = _playerId;
    _playerId = null;
    _textureId = null;
    _pending.clear();
    unawaited(_eventSubscription?.cancel());
    _eventSubscription = null;
    if (playerId != null) {
      unawaited(_invoke('dispose', <String, dynamic>{'playerId': playerId}));
    }
    _value = _value.copyWith(
      errorDescription: 'initialization timed out',
      isPlaying: false,
      isBuffering: false,
    );
    _completeInitialization(PlatformException(
      code: 'initialization_timeout',
      message: 'initialization timed out',
    ));
    _notify();
  }

  Future<void> play() async {
    if (_value.isCompleted && _value.position >= _value.duration) {
      await seekTo(Duration.zero);
    }
    _value = _value.copyWith(isCompleted: false);
    await _invokeForPlayer('play');
  }

  Future<void> pause() => _invokeForPlayer('pause');

  Future<void> seekTo(Duration position) {
    final target = position < Duration.zero ? Duration.zero : position;
    _pendingSeek = target;
    _pendingSeekAt = DateTime.now();
    _value = _value.copyWith(position: target, isCompleted: false);
    _notify();
    return _invokeForPlayer('seekTo', <String, dynamic>{'positionMs': target.inMilliseconds});
  }

  Future<void> setLooping(bool looping) {
    _looping = looping;
    return _invokeForPlayer('setLooping', <String, dynamic>{'looping': looping});
  }

  Future<void> setSpeed(double speed) {
    assert(speed > 0);
    _speed = speed;
    return _invokeForPlayer('setSpeed', <String, dynamic>{'speed': speed});
  }

  Future<void> setVolume(double volume) {
    _volume = volume.clamp(0.0, 1.0);
    return _invokeForPlayer('setVolume', <String, dynamic>{'volume': _volume});
  }

  /// 与其它音频 App 混播：true 表示不抢音频焦点，false 表示独占（默认）。
  Future<void> setMixWithOthers(bool mixWithOthers) {
    _mixWithOthers = mixWithOthers;
    return _invokeForPlayer('setMixWithOthers', <String, dynamic>{
      'mixWithOthers': mixWithOthers,
    });
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _pending.clear();
    _pendingSeek = null;
    _pendingSeekAt = null;
    _initTimer?.cancel();
    _initTimer = null;
    final playerId = _playerId;
    _playerId = null;
    _textureId = null;
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    _completeInitialization(StateError('PlayerKitController has been disposed'));
    if (playerId != null) {
      await _invoke('dispose', <String, dynamic>{'playerId': playerId});
    }
    super.dispose();
  }

  Future<void> _invokeForPlayer(String method, [Map<String, dynamic>? arguments]) {
    if (_disposed) {
      return Future<void>.value();
    }
    final playerId = _playerId;
    // 三端一致：prepared 之前下发的控制指令先排队，收到 initialized 后按序补发
    if (playerId == null || !_value.isInitialized) {
      _pending.add(_PendingInvoke(method, arguments ?? const <String, dynamic>{}));
      return Future<void>.value();
    }
    return _invoke(method, <String, dynamic>{'playerId': playerId, ...?arguments});
  }

  Future<void> _flushPending() async {
    final playerId = _playerId;
    if (playerId == null || _pending.isEmpty) {
      return;
    }
    final commands = List<_PendingInvoke>.of(_pending);
    _pending.clear();
    for (final command in commands) {
      await _invoke(command.method, <String, dynamic>{
        'playerId': playerId,
        ...command.arguments,
      });
    }
  }

  Future<void> _invoke(String method, Map<String, dynamic> arguments) async {
    try {
      await PlayerKitChannel.methods.invokeMethod<void>(method, arguments);
    } on PlatformException catch (error) {
      _value = _value.copyWith(errorDescription: error.message ?? error.code);
      _notify();
    } on MissingPluginException {
      _value = _value.copyWith(errorDescription: 'player_kit is not supported on this platform');
      _notify();
    }
  }

  void _handleEvent(Object? event) {
    if (_disposed || event is! Map) {
      return;
    }
    switch (event['type']) {
      case 'initialized':
        final incomingSize = _sizeOf(event);
        final rawDurationMs = event['durationMs'];
        final incomingDuration = _durationOf(rawDurationMs);
        final keepDuration =
            rawDurationMs is! num ||
            (incomingDuration == Duration.zero && _value.duration > Duration.zero);
        _value = _value.copyWith(
          isInitialized: true,
          size: incomingSize.isEmpty ? _value.size : incomingSize,
          rotation: _rotationOf(event['rotation']),
          duration: keepDuration ? _value.duration : incomingDuration,
        );
        unawaited(_flushPending());
        _completeInitialization();
      case 'position':
        final raw = _durationOf(event['positionMs']);
        final pendingSeek = _pendingSeek;
        if (pendingSeek != null) {
          final startedAt = _pendingSeekAt;
          final duration = _value.duration;
          final expired =
              startedAt == null || DateTime.now().difference(startedAt) > _seekTimeout;
          final reachedEnd = duration > Duration.zero && raw >= duration;
          if (!expired && !reachedEnd && (raw - pendingSeek).abs() > _seekTolerance) {
            return;
          }
          _pendingSeek = null;
          _pendingSeekAt = null;
        }
        final reachedEnd = _value.duration > Duration.zero && raw >= _value.duration;
        _value = _value.copyWith(
          position: raw,
          isCompleted: reachedEnd ? _value.isCompleted : false,
        );
      case 'buffered':
        final ranges = _rangesOf(event['ranges']);
        if (ranges != null) {
          _value = _value.copyWith(buffered: ranges);
        }
      case 'isPlaying':
        final playing = event['value'] == true;
        _value = _value.copyWith(isPlaying: playing, clearError: playing);
      case 'buffering':
        final buffering = event['value'] == true;
        _value = _value.copyWith(isBuffering: buffering, clearError: buffering);
      case 'completed':
        _pendingSeek = null;
        _pendingSeekAt = null;
        _value = _value.copyWith(isCompleted: true, isPlaying: false, isBuffering: false);
      case 'error':
        _pendingSeek = null;
        _pendingSeekAt = null;
        final message = event['message'] ?? event['code'] ?? 'unknown';
        _value = _value.copyWith(
          errorDescription: message.toString(),
          isPlaying: false,
          isBuffering: false,
        );
        _completeInitialization(
          PlatformException(code: '${event['code']}', message: message.toString()),
        );
      default:
        return;
    }
    _notify();
  }

  void _handleStreamError(Object error) {
    if (_disposed) {
      return;
    }
    _value = _value.copyWith(errorDescription: error.toString(), isPlaying: false);
    _completeInitialization(error);
    _notify();
  }

  void _completeInitialization([Object? error]) {
    _initTimer?.cancel();
    _initTimer = null;
    final completer = _initialization;
    if (completer == null || completer.isCompleted) {
      return;
    }
    if (error == null) {
      completer.complete();
    } else {
      completer.completeError(error);
    }
  }

  void _notify() {
    if (_disposed) {
      return;
    }
    notifyListeners();
  }

  static Size _sizeOf(Map<dynamic, dynamic> event) {
    final width = event['width'];
    final height = event['height'];
    if (width is num && height is num && width > 0 && height > 0) {
      return Size(width.toDouble(), height.toDouble());
    }
    return Size.zero;
  }

  static int _rotationOf(Object? raw) {
    if (raw is num) {
      final int degrees = raw.toInt() % 360;
      if (degrees == 90 || degrees == 180 || degrees == 270) {
        return degrees;
      }
    }
    return 0;
  }

  static Duration _durationOf(Object? milliseconds) {
    if (milliseconds is num && milliseconds >= 0) {
      return Duration(milliseconds: milliseconds.round());
    }
    return Duration.zero;
  }

  static List<DurationRange>? _rangesOf(Object? raw) {
    if (raw is! List) {
      return null;
    }
    final ranges = <DurationRange>[];
    for (final item in raw) {
      if (item is List && item.length >= 2) {
        final start = item[0];
        final end = item[1];
        if (start is num && end is num) {
          ranges.add(DurationRange(
            Duration(milliseconds: start.round()),
            Duration(milliseconds: end.round()),
          ));
        }
      }
    }
    return ranges;
  }
}

class _PendingInvoke {
  const _PendingInvoke(this.method, this.arguments);

  final String method;
  final Map<String, dynamic> arguments;
}
