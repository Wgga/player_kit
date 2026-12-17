import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:player_kit/player_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('seek 与初始化', () {
    const MethodChannel methods = MethodChannel('player_kit/methods');
    const EventChannel events = EventChannel('player_kit/events/1');
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    Future<void> emit(Map<String, dynamic> event) async {
      await messenger.handlePlatformMessage(
        events.name,
        const StandardMethodCodec().encodeSuccessEnvelope(event),
        (data) {},
      );
      await Future<void>.delayed(Duration.zero);
    }

    setUp(() {
      messenger.setMockMethodCallHandler(methods, (MethodCall call) async {
        if (call.method == 'create') {
          return <String, dynamic>{'playerId': 1, 'textureId': 1};
        }
        return null;
      });
      messenger.setMockMessageHandler(
        events.name,
        (message) async => const StandardMethodCodec().encodeSuccessEnvelope(null),
      );
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(methods, null);
      messenger.setMockMessageHandler(events.name, null);
    });

    test('seek 完成前的旧位置被丢弃', () async {
      final controller = PlayerKitController.network('https://example.com/a.mp4');
      addTearDown(controller.dispose);

      final Future<void> init = controller.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await emit(<String, dynamic>{
        'type': 'initialized',
        'width': 854,
        'height': 480,
        'rotation': 0,
        'durationMs': 60000,
      });
      await init;

      await emit(<String, dynamic>{'type': 'position', 'positionMs': 10000});
      expect(controller.value.position, const Duration(seconds: 10));

      await controller.seekTo(const Duration(seconds: 40));
      expect(controller.value.position, const Duration(seconds: 40));

      await emit(<String, dynamic>{'type': 'position', 'positionMs': 12000});
      expect(
        controller.value.position,
        const Duration(seconds: 40),
        reason: 'seek 完成前的旧位置不应覆盖目标',
      );

      await emit(<String, dynamic>{'type': 'position', 'positionMs': 40100});
      expect(controller.value.position, const Duration(milliseconds: 40100));

      await controller.seekTo(const Duration(seconds: 5));
      await emit(<String, dynamic>{'type': 'position', 'positionMs': 40100});
      expect(controller.value.position, const Duration(seconds: 5));
      await emit(<String, dynamic>{'type': 'position', 'positionMs': 5200});
      expect(controller.value.position, const Duration(milliseconds: 5200));
    });

    test('buffered 区间按原生上报直接替换', () async {
      final controller = PlayerKitController.network('https://example.com/a.mp4');
      addTearDown(controller.dispose);

      final Future<void> init = controller.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await emit(<String, dynamic>{
        'type': 'initialized',
        'width': 854,
        'height': 480,
        'rotation': 0,
        'durationMs': 60000,
      });
      await init;

      await emit(<String, dynamic>{
        'type': 'buffered',
        'ranges': <List<int>>[<int>[0, 10000]],
      });
      expect(controller.value.buffered.single.end, const Duration(seconds: 10));

      await emit(<String, dynamic>{
        'type': 'buffered',
        'ranges': <List<int>>[<int>[0, 7000]],
      });
      expect(controller.value.buffered.single.end, const Duration(seconds: 7));

      await emit(<String, dynamic>{
        'type': 'buffered',
        'ranges': <List<int>>[
          <int>[4000, 12000],
          <int>[20000, 25000],
        ],
      });
      expect(controller.value.buffered.length, 2);
      expect(controller.value.buffered.first.end, const Duration(seconds: 12));
      expect(controller.value.buffered.last.end, const Duration(seconds: 25));

      await emit(<String, dynamic>{
        'type': 'buffered',
        'ranges': <List<int>>[<int>[22000, 23000]],
      });
      expect(controller.value.buffered.single.end, const Duration(seconds: 23));

      await emit(<String, dynamic>{
        'type': 'buffered',
        'ranges': <List<int>>[<int>[0, 70000]],
      });
      expect(controller.value.buffered.single.end, const Duration(seconds: 70));
    });

    test('initialize 超时会报错并释放原生 player', () async {
      final controller = PlayerKitController.network('https://example.com/a.mp4');
      addTearDown(controller.dispose);

      await expectLater(
        controller.initialize(timeout: const Duration(milliseconds: 40)),
        throwsA(isA<PlatformException>()),
      );
      expect(controller.value.errorDescription, 'initialization timed out');
    });
  });

  group('PlayerKitCache', () {
    const MethodChannel channel = MethodChannel('player_kit/methods');
    late List<MethodCall> calls;
    bool supported = true;

    setUp(() {
      supported = true;
      calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        return supported;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('configure 透传开关与容量', () async {
      expect(
        await PlayerKitCache.configure(maxBytes: 150 * 1024 * 1024),
        isTrue,
      );
      expect(PlayerKitCache.isEnabled, isTrue);
      expect(PlayerKitCache.maxBytes, 150 * 1024 * 1024);
      expect(calls.last.method, 'cacheConfigure');
      expect(calls.last.arguments['enabled'], isTrue);
      expect(calls.last.arguments['maxBytes'], 150 * 1024 * 1024);
    });

    test('不支持的平台返回 false', () async {
      supported = false;
      expect(await PlayerKitCache.configure(), isFalse);
      expect(PlayerKitCache.isEnabled, isFalse);
    });

    test('关闭缓存返回 false', () async {
      expect(await PlayerKitCache.configure(), isTrue);
      expect(await PlayerKitCache.configure(enabled: false), isFalse);
      expect(PlayerKitCache.isEnabled, isFalse);
      expect(calls.last.arguments['enabled'], isFalse);
    });
  });

  group('PlayerKitBufferConfig', () {
    test('短视频默认 1s/4s，起播 1s、恢复 2s', () {
      const config = PlayerKitBufferConfig();
      expect(config.minMs, 1000);
      expect(config.maxMs, 4000);
      expect(config.forPlaybackMs, 1000);
      expect(config.forPlaybackAfterRebufferMs, 2000);
    });

    test('四项参数独立生效且参与相等判断', () {
      const config = PlayerKitBufferConfig(
        minMs: 3000,
        maxMs: 10000,
        forPlaybackMs: 1000,
        forPlaybackAfterRebufferMs: 2000,
      );
      expect(config.maxMs, 10000);
      expect(config, const PlayerKitBufferConfig(minMs: 3000, maxMs: 10000));
      expect(
        config,
        isNot(const PlayerKitBufferConfig(minMs: 3000, maxMs: 10000, forPlaybackMs: 2000)),
      );
    });

    test('时长不足 2 分钟使用 4s', () {
      final config = PlayerKitBufferConfig.forDuration(
        const Duration(minutes: 1, seconds: 59),
      );
      expect(config.minMs, 1000);
      expect(config.maxMs, 4000);
    });

    test('时长达到 2 分钟使用 10s', () {
      for (final duration in <Duration>[
        const Duration(minutes: 2),
        const Duration(minutes: 10),
      ]) {
        final config = PlayerKitBufferConfig.forDuration(duration);
        expect(config.minMs, 1000);
        expect(config.maxMs, 10000);
      }
    });
  });

  group('PlayerKitValue', () {
    test('默认值', () {
      const value = PlayerKitValue();
      expect(value.isInitialized, isFalse);
      expect(value.size, Size.zero);
      expect(value.duration, Duration.zero);
      expect(value.position, Duration.zero);
      expect(value.buffered, isEmpty);
      expect(value.isPlaying, isFalse);
      expect(value.isBuffering, isFalse);
      expect(value.isCompleted, isFalse);
      expect(value.errorDescription, isNull);
    });

    test('copyWith 保留未指定字段', () {
      const initial = PlayerKitValue(
        isInitialized: true,
        size: Size(1920, 1080),
        duration: Duration(seconds: 178),
        buffered: <DurationRange>[
          DurationRange(Duration(seconds: 12), Duration(seconds: 22)),
        ],
      );
      final updated = initial.copyWith(
        position: const Duration(seconds: 5),
        isPlaying: true,
      );
      expect(updated.isInitialized, isTrue);
      expect(updated.size, const Size(1920, 1080));
      expect(updated.duration, const Duration(seconds: 178));
      expect(updated.buffered, initial.buffered);
      expect(updated.position, const Duration(seconds: 5));
      expect(updated.isPlaying, isTrue);
    });
  });

  group('DurationRange', () {
    test('区间长度与包含判断', () {
      const range = DurationRange(
        Duration(milliseconds: 12000),
        Duration(milliseconds: 22000),
      );
      expect(range.duration, const Duration(seconds: 10));
      expect(range.contains(const Duration(seconds: 15)), isTrue);
      expect(range.contains(const Duration(seconds: 5)), isFalse);
      expect(range, const DurationRange(Duration(seconds: 12), Duration(seconds: 22)));
    });
  });
}
