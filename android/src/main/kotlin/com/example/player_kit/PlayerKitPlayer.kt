package com.example.player_kit

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.Surface
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.Util
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.upstream.DefaultAllocator
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.view.TextureRegistry

internal class PlayerKitPlayer(
    context: Context,
    messenger: BinaryMessenger,
    textureRegistry: TextureRegistry,
    val playerId: Long,
    url: String,
    headers: Map<String, String>,
    bufferMinMs: Int,
    bufferMaxMs: Int,
    bufferForPlaybackMs: Int,
    bufferForPlaybackAfterRebufferMs: Int,
    looping: Boolean,
    speed: Float,
    volume: Float,
    mixWithOthers: Boolean,
) : Player.Listener, EventChannel.StreamHandler {

    private val output = createVideoOutput(textureRegistry)
    val textureId: Long = output.textureId
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL_PREFIX + playerId)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val player: ExoPlayer

    private var eventSink: EventChannel.EventSink? = null
    private val pendingEvents = mutableListOf<Map<String, Any>>()
    private var initialized = false
    private var prepared = false
    private var disposed = false
    private var tick = 0
    private var playIntent = false
    private var retrying = false
    private var gaveUp = false
    private var retryAttempt = 0
    private var retryPositionMs = 0L
    private var lastPositionMs = 0L

    private val retryRunnable = Runnable { retryLoad() }
    private val retryTimeoutRunnable = Runnable { if (retrying) giveUpRetry() }

    private val pollRunnable = object : Runnable {
        override fun run() {
            if (disposed) {
                return
            }
            sendPosition()
            tick++
            if (tick % 2 == 0) {
                sendBuffered()
            }
            mainHandler.postDelayed(this, POSITION_INTERVAL_MS)
        }
    }

    init {
        val httpDataSourceFactory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setUserAgent(Util.getUserAgent(context, "player_kit"))
        if (headers.isNotEmpty()) {
            httpDataSourceFactory.setDefaultRequestProperties(headers)
        }
        val cache = if (url.startsWith("http", ignoreCase = true)) {
            PlayerKitCache.obtain(context)
        } else {
            null
        }
        val dataSourceFactory: DataSource.Factory = if (cache == null) {
            httpDataSourceFactory
        } else {
            CacheDataSource.Factory()
                .setCache(cache)
                .setUpstreamDataSourceFactory(httpDataSourceFactory)
                .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
        }
        val loadControl = buildLoadControl(
            bufferMinMs,
            bufferMaxMs,
            bufferForPlaybackMs,
            bufferForPlaybackAfterRebufferMs,
        )
        val codecSelector = object : MediaCodecSelector {
            override fun getDecoderInfos(
                mimeType: String,
                requiresSecureDecoder: Boolean,
                requiresTunnelingDecoder: Boolean,
            ): MutableList<MediaCodecInfo> {
                val all = MediaCodecSelector.DEFAULT
                    .getDecoderInfos(mimeType, requiresSecureDecoder, requiresTunnelingDecoder)
                val filtered = all.filterNot { it.name.contains("hisi") }
                return (if (filtered.isEmpty()) all else filtered).toMutableList()
            }
        }
        val renderersFactory = DefaultRenderersFactory(context)
            .setMediaCodecSelector(codecSelector)
            .forceDisableMediaCodecAsynchronousQueueing()
        player = ExoPlayer.Builder(context)
            .setRenderersFactory(renderersFactory)
            .setMediaSourceFactory(DefaultMediaSourceFactory(dataSourceFactory))
            .setLoadControl(loadControl)
            .build()
        player.addListener(this)
        player.repeatMode = if (looping) Player.REPEAT_MODE_ALL else Player.REPEAT_MODE_OFF
        player.setPlaybackSpeed(speed)
        player.volume = volume
        player.setAudioAttributes(mediaAudioAttributes(), !mixWithOthers)

        output.setSurfaceChangedCallback { surface ->
            if (disposed) return@setSurfaceChangedCallback
            if (surface == null) {
                player.setVideoSurface(null)
            } else {
                attachSurface()
            }
        }
        player.setMediaItem(MediaItem.fromUri(url))
        attachSurface()

        eventChannel.setStreamHandler(this)
        mainHandler.postDelayed(pollRunnable, POSITION_INTERVAL_MS)
    }

    private fun attachSurface() {
        if (disposed) {
            return
        }
        val surface = output.surface ?: return
        player.setVideoSurface(surface)
        if (!prepared) {
            prepared = true
            player.prepare()
        }
    }

    fun play() {
        if (!disposed) {
            playIntent = true
            if (gaveUp) {
                gaveUp = false
                retrying = false
                retryAttempt = 0
                if (retryPositionMs <= 0) {
                    retryPositionMs = lastPositionMs
                }
                scheduleRetry()
                return
            }
            player.play()
        }
    }

    fun pause() {
        if (!disposed) {
            playIntent = false
            player.pause()
        }
    }

    fun seekTo(positionMs: Long) {
        if (!disposed) {
            val target = positionMs.coerceAtLeast(0L)
            lastPositionMs = target
            if (retrying || gaveUp) {
                retryPositionMs = target
            }
            player.seekTo(target)
        }
    }

    fun setLooping(looping: Boolean) {
        if (!disposed) {
            player.repeatMode = if (looping) Player.REPEAT_MODE_ALL else Player.REPEAT_MODE_OFF
        }
    }

    fun setSpeed(speed: Float) {
        if (!disposed) {
            player.setPlaybackSpeed(speed)
        }
    }

    fun setVolume(volume: Float) {
        if (!disposed) {
            player.volume = volume
        }
    }

    fun setMixWithOthers(mixWithOthers: Boolean) {
        if (!disposed) {
            player.setAudioAttributes(mediaAudioAttributes(), !mixWithOthers)
        }
    }

    private fun mediaAudioAttributes(): AudioAttributes = AudioAttributes.Builder()
        .setUsage(C.USAGE_MEDIA)
        .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
        .build()

    fun dispose() {
        if (disposed) {
            return
        }
        disposed = true
        mainHandler.removeCallbacksAndMessages(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        player.removeListener(this)
        player.setVideoSurface(null)
        player.release()
        output.release()
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        eventSink = events
        pendingEvents.forEach { events.success(it) }
        pendingEvents.clear()
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        when (playbackState) {
            Player.STATE_BUFFERING -> send(mapOf("type" to "buffering", "value" to true))
            Player.STATE_READY -> {
                val wasRetrying = retrying
                if (retrying) {
                    retrying = false
                    gaveUp = false
                    retryAttempt = 0
                    retryPositionMs = 0L
                    mainHandler.removeCallbacks(retryRunnable)
                    mainHandler.removeCallbacks(retryTimeoutRunnable)
                }
                send(mapOf("type" to "buffering", "value" to false))
                if (player.duration > 0 && (!initialized || wasRetrying)) {
                    sendInitialized()
                }
            }
            Player.STATE_ENDED -> {
                playIntent = false
                send(mapOf("type" to "completed"))
                send(mapOf("type" to "isPlaying", "value" to false))
            }
        }
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        if (isPlaying) {
            send(mapOf("type" to "buffering", "value" to false))
        }
        send(mapOf("type" to "isPlaying", "value" to isPlaying))
    }

    override fun onVideoSizeChanged(videoSize: VideoSize) {
        if (videoSize.width > 0 && videoSize.height > 0) {
            // 保持纹理缓冲与解码尺寸一致，避免 stride 补列被合成进画面。
            output.setSize(videoSize.width, videoSize.height)
        }
        if (initialized && videoSize.width > 0 && videoSize.height > 0) {
            val event = mutableMapOf<String, Any>(
                "type" to "initialized",
                "width" to videoSize.width,
                "height" to videoSize.height,
                "rotation" to videoSize.unappliedRotationDegrees,
            )
            val duration = player.duration
            if (duration != C.TIME_UNSET && duration > 0) {
                event["durationMs"] = duration
            }
            send(event)
        }
    }

    override fun onPlayerError(error: PlaybackException) {
        // 已起播后的网络错误可恢复：Resume 后原地重新 prepare，避免停在 IDLE 永久失效。
        if (initialized && isNetworkError(error)) {
            val current = player.currentPosition.coerceAtLeast(0L)
            retryPositionMs = if (current > 0) current else lastPositionMs
            scheduleRetry()
            return
        }
        send(
            mapOf(
                "type" to "error",
                "code" to if (isNetworkError(error)) "network" else "playback",
                "message" to (error.message ?: error.errorCodeName),
            ),
        )
    }

    private fun scheduleRetry() {
        if (disposed) {
            return
        }
        if (!retrying) {
            retrying = true
            gaveUp = false
            retryAttempt = 0
            mainHandler.removeCallbacks(retryTimeoutRunnable)
            mainHandler.postDelayed(retryTimeoutRunnable, RETRY_TIMEOUT_MS)
        }
        retryAttempt++
        val delayMs = minOf(retryAttempt.toLong() * RETRY_BASE_DELAY_MS, RETRY_MAX_DELAY_MS)
        mainHandler.removeCallbacks(retryRunnable)
        send(mapOf("type" to "isPlaying", "value" to false))
        send(mapOf("type" to "buffering", "value" to true))
        mainHandler.postDelayed(retryRunnable, delayMs)
    }

    private fun giveUpRetry() {
        if (disposed) {
            return
        }
        retrying = false
        gaveUp = true
        retryAttempt = 0
        mainHandler.removeCallbacks(retryRunnable)
        mainHandler.removeCallbacks(retryTimeoutRunnable)
        try {
            if (player.playbackState != Player.STATE_IDLE) {
                player.stop()
            }
        } catch (error: Exception) {
            // 已释放或状态不允许时忽略，后续仍按失败态上报。
        }
        send(mapOf("type" to "isPlaying", "value" to false))
        send(mapOf("type" to "buffering", "value" to false))
        send(mapOf("type" to "error", "code" to "network", "message" to "network retry timeout"))
    }

    private fun retryLoad() {
        if (disposed || gaveUp || !retrying) {
            return
        }
        if (player.playbackState != Player.STATE_IDLE) {
            return
        }
        try {
            player.prepare()
            if (retryPositionMs > 0) {
                player.seekTo(retryPositionMs)
            }
            player.playWhenReady = playIntent
        } catch (error: Exception) {
            scheduleRetry()
        }
    }

    private fun sendInitialized() {
        val duration = player.duration
        if (duration == C.TIME_UNSET || duration <= 0) {
            return
        }
        initialized = true
        val size = player.videoSize
        send(
            mapOf(
                "type" to "initialized",
                "width" to size.width,
                "height" to size.height,
                "rotation" to size.unappliedRotationDegrees,
                "durationMs" to duration,
            ),
        )
    }

    private fun sendPosition() {
        if (player.playbackState == Player.STATE_IDLE) {
            return
        }
        val position = player.currentPosition.coerceAtLeast(0L)
        lastPositionMs = position
        send(mapOf("type" to "position", "positionMs" to position))
    }

    private fun sendBuffered() {
        if (player.playbackState == Player.STATE_IDLE) {
            return
        }
        val start = player.currentPosition.coerceAtLeast(0L)
        val end = player.bufferedPosition.coerceAtLeast(0L)
        if (end <= start) {
            return
        }
        send(mapOf("type" to "buffered", "ranges" to listOf(listOf(start, end))))
    }

    private fun send(event: Map<String, Any>) {
        if (disposed) {
            return
        }
        val sink = eventSink
        if (sink != null) {
            sink.success(event)
            return
        }
        if (pendingEvents.size >= MAX_PENDING_EVENTS) {
            pendingEvents.removeAt(0)
        }
        pendingEvents.add(event)
    }

    private fun isNetworkError(error: PlaybackException): Boolean = when (error.errorCode) {
        PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED,
        PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT,
        PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS,
        PlaybackException.ERROR_CODE_IO_UNSPECIFIED,
        -> true

        else -> false
    }

    private interface VideoOutput {
        val textureId: Long
        val surface: Surface?
        fun setSize(width: Int, height: Int)
        fun setSurfaceChangedCallback(callback: (Surface?) -> Unit)
        fun release()
    }

    private class SurfaceProducerOutput(
        private val producer: TextureRegistry.SurfaceProducer,
    ) : VideoOutput {
        override val textureId: Long = producer.id()
        override val surface: Surface? get() = producer.surface

        override fun setSize(width: Int, height: Int) {
            runCatching { producer.setSize(width, height) }
        }

        override fun setSurfaceChangedCallback(callback: (Surface?) -> Unit) {
            producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceCreated() {
                    callback(surface)
                }

                override fun onSurfaceAvailable() {
                    callback(surface)
                }

                override fun onSurfaceDestroyed() {
                    callback(null)
                }

                override fun onSurfaceCleanup() {
                    callback(null)
                }
            })
        }

        override fun release() {
            producer.release()
        }
    }

    private class SurfaceTextureOutput(
        private val entry: TextureRegistry.SurfaceTextureEntry,
    ) : VideoOutput {
        private val surfaceTexture = entry.surfaceTexture()
        override val textureId: Long = entry.id()
        override val surface: Surface = Surface(surfaceTexture)

        override fun setSize(width: Int, height: Int) {
            runCatching { surfaceTexture.setDefaultBufferSize(width, height) }
        }

        override fun setSurfaceChangedCallback(callback: (Surface?) -> Unit) = Unit

        override fun release() {
            surface.release()
            entry.release()
        }
    }

    // maxBufferMs 不随倍速缩放；把已缓冲量折算成 1 倍速时长再判定，才能保住原来的墙钟余量
    private class SpeedScaledLoadControl(
        minBufferMs: Int,
        maxBufferMs: Int,
        bufferForPlaybackMs: Int,
        bufferForPlaybackAfterRebufferMs: Int,
    ) : DefaultLoadControl(
        DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE),
        minBufferMs,
        minBufferMs,
        maxBufferMs,
        maxBufferMs,
        bufferForPlaybackMs,
        bufferForPlaybackMs,
        bufferForPlaybackAfterRebufferMs,
        bufferForPlaybackAfterRebufferMs,
        C.LENGTH_UNSET,
        false,
        false,
        0,
        false,
    ) {
        override fun shouldContinueLoading(parameters: LoadControl.Parameters): Boolean =
            super.shouldContinueLoading(playbackTime(parameters))

        override fun shouldStartPlayback(parameters: LoadControl.Parameters): Boolean =
            super.shouldStartPlayback(playbackTime(parameters))

        private fun playbackTime(parameters: LoadControl.Parameters): LoadControl.Parameters {
            val speed = parameters.playbackSpeed
            if (speed <= 1f) {
                return parameters
            }
            return LoadControl.Parameters(
                parameters.playerId,
                parameters.timeline,
                parameters.mediaPeriodId,
                parameters.playbackPositionUs,
                (parameters.bufferedDurationUs / speed).toLong(),
                1f,
                parameters.playWhenReady,
                parameters.rebuffering,
                parameters.targetLiveOffsetUs,
                parameters.lastRebufferRealtimeMs,
            )
        }
    }

    private companion object {
        // DefaultLoadControl 要求 max >= min >= playback，越界值就地钳制而不是抛异常
        fun buildLoadControl(
            minBufferMs: Int,
            maxBufferMs: Int,
            bufferForPlaybackMs: Int,
            bufferForPlaybackAfterRebufferMs: Int,
        ): DefaultLoadControl {
            val min = maxOf(minBufferMs, 1)
            return SpeedScaledLoadControl(
                min,
                maxOf(maxBufferMs, min),
                bufferForPlaybackMs.coerceIn(0, min),
                bufferForPlaybackAfterRebufferMs.coerceIn(0, min),
            )
        }

        fun createVideoOutput(textureRegistry: TextureRegistry): VideoOutput {
            val producer = textureRegistry.createSurfaceProducer()
            // ImageReaderSurfaceProducer 不处理视频 crop/rotation，会把未覆盖区域显示成绿边。
            if (runCatching { producer.handlesCropAndRotation() }.getOrDefault(false)) {
                return SurfaceProducerOutput(producer)
            }
            producer.release()
            return SurfaceTextureOutput(textureRegistry.createSurfaceTexture())
        }

        const val EVENT_CHANNEL_PREFIX = "player_kit/events/"
        const val POSITION_INTERVAL_MS = 250L
        const val MAX_PENDING_EVENTS = 50
        const val RETRY_BASE_DELAY_MS = 1000L
        const val RETRY_MAX_DELAY_MS = 3000L
        const val RETRY_TIMEOUT_MS = 10000L
    }
}
