import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:player_kit/player_kit.dart';

const String _defaultUrl =
    'https://v.xssdcdn.com/sv/597f8671-1a21735f388/597f8671-1a21735f388.mp4';
const List<double> _speeds = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
const PlayerKitBufferConfig _longBufferConfig = PlayerKitBufferConfig(
  minMs: 3000,
  maxMs: 10000,
  forPlaybackMs: 1000,
  forPlaybackAfterRebufferMs: 2000,
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await PlayerKitCache.configure(maxBytes: 64 * 1024 * 1024);
  runApp(const PlayerKitExampleApp());
}

class PlayerKitExampleApp extends StatelessWidget {
  const PlayerKitExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'player_kit',
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const PlayerPage(),
    );
  }
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key});

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  final TextEditingController _url = TextEditingController(text: _defaultUrl);
  PlayerKitController? _controller;
  PlayerKitBufferConfig _buffer = const PlayerKitBufferConfig();
  String? _error;
  bool _longBuffer = false;
  bool _looping = false;
  bool _mixWithOthers = false;
  double _speed = 1.0;
  Duration? _dragPosition;

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  void dispose() {
    _url.dispose();
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    final String source = _url.text.trim();
    if (source.isEmpty) {
      return;
    }
    final PlayerKitController? previous = _controller;
    setState(() {
      _controller = null;
      _error = null;
    });
    await previous?.dispose();

    final PlayerKitBufferConfig buffer =
        _longBuffer ? _longBufferConfig : const PlayerKitBufferConfig();
    final PlayerKitController controller = PlayerKitController.network(
      source,
      buffer: buffer,
      looping: _looping,
      speed: _speed,
      mixWithOthers: _mixWithOthers,
    );
    setState(() {
      _controller = controller;
      _buffer = buffer;
    });
    try {
      await controller.initialize();
      if (mounted && identical(_controller, controller)) {
        await controller.play();
      }
    } catch (error) {
      if (mounted && identical(_controller, controller)) {
        setState(() => _error = error.toString());
      }
    }
  }

  void _showCacheStatus() {
    final String text = PlayerKitCache.isEnabled
        ? '本地缓存已开启，上限 ${PlayerKitCache.maxBytes ~/ (1024 * 1024)}MB'
        : '本地缓存未开启';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final PlayerKitController? controller = _controller;
    return Scaffold(
      appBar: AppBar(
        title: const Text('player_kit'),
        actions: <Widget>[
          IconButton(
            tooltip: '本地缓存',
            onPressed: _showCacheStatus,
            icon: const Icon(Icons.sd_storage_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          _buildSourceField(),
          const SizedBox(height: 16),
          if (controller == null)
            const SizedBox(
              height: 200,
              child: Center(child: CircularProgressIndicator()),
            )
          else
            AnimatedBuilder(
              animation: controller,
              builder: (BuildContext context, Widget? child) =>
                  _buildPlayer(controller),
            ),
          const SizedBox(height: 16),
          _buildOptions(),
        ],
      ),
    );
  }

  Widget _buildSourceField() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        TextField(
          controller: _url,
          decoration: const InputDecoration(
            labelText: '视频地址',
            border: OutlineInputBorder(),
          ),
          minLines: 1,
          maxLines: 2,
          onSubmitted: (_) => _open(),
        ),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            Expanded(
              child: FilledButton.icon(
                onPressed: _open,
                icon: const Icon(Icons.play_circle_outline),
                label: const Text('加载'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _controller == null ? null : _restart,
                icon: const Icon(Icons.replay),
                label: const Text('重新加载'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  void _restart() {
    final PlayerKitController? controller = _controller;
    if (controller == null) {
      return;
    }
    controller.seekTo(Duration.zero);
    controller.play();
  }

  Widget _buildPlayer(PlayerKitController controller) {
    final PlayerKitValue value = controller.value;
    final bool hasSize = value.size.width > 0 && value.size.height > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: AspectRatio(
            aspectRatio: hasSize ? value.size.width / value.size.height : 16 / 9,
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                controller.buildVideo(),
                if (!value.isInitialized && value.errorDescription == null)
                  const Center(child: CircularProgressIndicator()),
                if (value.isBuffering)
                  const Positioned(
                    top: 8,
                    right: 8,
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _buildProgress(controller, value),
        _buildControls(controller, value),
        const SizedBox(height: 12),
        _buildStatus(value),
      ],
    );
  }

  Widget _buildProgress(PlayerKitController controller, PlayerKitValue value) {
    final double maxMs = value.duration.inMilliseconds.toDouble();
    final bool seekable = maxMs > 0;
    final double positionMs = (_dragPosition ?? value.position).inMilliseconds
        .toDouble()
        .clamp(0, math.max(maxMs, 0));
    final double bufferedMs = value.buffered.isEmpty
        ? 0
        : value.buffered
              .map((DurationRange range) => range.end.inMilliseconds.toDouble())
              .reduce(math.max)
              .clamp(0, math.max(maxMs, 0));
    return Column(
      children: <Widget>[
        Slider(
          value: positionMs,
          max: seekable ? maxMs : 1,
          secondaryTrackValue: bufferedMs,
          onChanged: seekable
              ? (double position) => setState(
                  () => _dragPosition = Duration(milliseconds: position.round()),
                )
              : null,
          onChangeEnd: seekable
              ? (double position) {
                  setState(() => _dragPosition = null);
                  controller.seekTo(Duration(milliseconds: position.round()));
                }
              : null,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                '${_format(value.position)} / ${_format(value.duration)}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Text(
                '已缓冲 ${_format(Duration(milliseconds: bufferedMs.round()))}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildControls(PlayerKitController controller, PlayerKitValue value) {
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      children: <Widget>[
        IconButton(
          tooltip: '-10s',
          onPressed: () =>
              controller.seekTo(value.position - const Duration(seconds: 10)),
          icon: const Icon(Icons.replay_10),
        ),
        IconButton.filled(
          tooltip: value.isPlaying ? '暂停' : '播放',
          onPressed: value.isPlaying ? controller.pause : controller.play,
          icon: Icon(value.isPlaying ? Icons.pause : Icons.play_arrow),
        ),
        IconButton(
          tooltip: '+10s',
          onPressed: () =>
              controller.seekTo(value.position + const Duration(seconds: 10)),
          icon: const Icon(Icons.forward_10),
        ),
        IconButton(
          tooltip: '循环',
          isSelected: _looping,
          onPressed: () {
            setState(() => _looping = !_looping);
            controller.setLooping(_looping);
          },
          icon: const Icon(Icons.repeat),
          selectedIcon: const Icon(Icons.repeat_on),
        ),
        PopupMenuButton<double>(
          tooltip: '倍速',
          initialValue: _speed,
          onSelected: (double speed) {
            setState(() => _speed = speed);
            controller.setSpeed(speed);
          },
          itemBuilder: (BuildContext context) => _speeds
              .map(
                (double speed) => PopupMenuItem<double>(
                  value: speed,
                  child: Text('${speed}x'),
                ),
              )
              .toList(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Text('${_speed}x'),
          ),
        ),
      ],
    );
  }

  Widget _buildOptions() {
    final PlayerKitController? controller = _controller;
    return Card(
      child: Column(
        children: <Widget>[
          SwitchListTile(
            title: const Text('长缓冲'),
            subtitle: Text(
              '关闭时 ${_bufferConfigLabel(const PlayerKitBufferConfig())}，'
              '开启时 ${_bufferConfigLabel(_longBufferConfig)}',
            ),
            value: _longBuffer,
            onChanged: (bool value) {
              setState(() => _longBuffer = value);
              _open();
            },
          ),
          SwitchListTile(
            title: const Text('与其它音频混播'),
            subtitle: const Text('关闭时独占音频焦点'),
            value: _mixWithOthers,
            onChanged: (bool value) {
              setState(() => _mixWithOthers = value);
              controller?.setMixWithOthers(value);
            },
          ),
        ],
      ),
    );
  }

  Widget _buildStatus(PlayerKitValue value) {
    final String state = value.errorDescription != null
        ? '错误'
        : value.isCompleted
        ? '播放完成'
        : value.isBuffering
        ? '缓冲中'
        : value.isPlaying
        ? '播放中'
        : value.isInitialized
        ? '已就绪'
        : '初始化中';
    final String resolution = value.size.width > 0
        ? '${value.size.width.round()}x${value.size.height.round()}'
        : '-';
    return Card(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: <Widget>[
            _row('状态', state),
            _row('分辨率', resolution),
            _row('旋转', '${value.rotation}°'),
            _row('时长', _format(value.duration)),
            _row('缓冲配置', _bufferConfigLabel(_buffer)),
            if (value.errorDescription != null)
              _row('错误', value.errorDescription!),
            if (_error != null) _row('初始化失败', _error!),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 88,
            child: Text(label, style: Theme.of(context).textTheme.bodySmall),
          ),
          Expanded(
            child: Text(text, style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      ),
    );
  }

  static String _bufferConfigLabel(PlayerKitBufferConfig config) {
    return '${config.minMs}/${config.maxMs}/'
        '${config.forPlaybackMs}/${config.forPlaybackAfterRebufferMs}ms';
  }

  static String _format(Duration duration) {
    final Duration safe = duration < Duration.zero ? Duration.zero : duration;
    final int hours = safe.inHours;
    final String minutes = (safe.inMinutes % 60).toString().padLeft(2, '0');
    final String seconds = (safe.inSeconds % 60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}
