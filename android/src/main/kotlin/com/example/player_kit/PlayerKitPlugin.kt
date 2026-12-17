package com.example.player_kit

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

class PlayerKitPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var messenger: BinaryMessenger? = null
    private var textureRegistry: TextureRegistry? = null
    private val players = mutableMapOf<Long, PlayerKitPlayer>()
    private var nextPlayerId = 1L

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        messenger = binding.binaryMessenger
        textureRegistry = binding.textureRegistry
        channel = MethodChannel(binding.binaryMessenger, "player_kit/methods").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        players.values.forEach { it.dispose() }
        players.clear()
        PlayerKitCache.release()
        context = null
        messenger = null
        textureRegistry = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "cacheConfigure") {
            val requested = call.argument<Boolean>("enabled") ?: false
            val maxBytes = call.argument<Number>("maxBytes")?.toLong()
                ?: PlayerKitCache.DEFAULT_MAX_BYTES
            PlayerKitCache.configure(requested, maxBytes)
            val ready = requested && context?.let { PlayerKitCache.obtain(it) } != null
            if (requested && !ready) {
                PlayerKitCache.configure(false, maxBytes)
            }
            result.success(ready)
            return
        }
        if (call.method == "create") {
            create(call, result)
            return
        }
        val playerId = call.argument<Number>("playerId")?.toLong()
        val player = playerId?.let { players[it] }
        if (player == null) {
            result.error("player_not_found", "No player for $playerId", null)
            return
        }
        when (call.method) {
            "dispose" -> {
                players.remove(player.playerId)
                player.dispose()
            }
            "play" -> player.play()
            "pause" -> player.pause()
            "seekTo" -> player.seekTo(call.argument<Number>("positionMs")?.toLong() ?: 0L)
            "setLooping" -> player.setLooping(call.argument<Boolean>("looping") ?: false)
            "setSpeed" -> player.setSpeed(call.argument<Number>("speed")?.toFloat() ?: 1f)
            "setVolume" -> player.setVolume(call.argument<Number>("volume")?.toFloat() ?: 1f)
            "setMixWithOthers" -> player.setMixWithOthers(call.argument<Boolean>("mixWithOthers") ?: false)
            else -> {
                result.notImplemented()
                return
            }
        }
        result.success(null)
    }

    private fun create(call: MethodCall, result: MethodChannel.Result) {
        val url = call.argument<String>("url")
        val context = context
        val messenger = messenger
        val textureRegistry = textureRegistry
        if (url.isNullOrEmpty() || context == null || messenger == null || textureRegistry == null) {
            result.error("invalid_arguments", "url is required", null)
            return
        }
        val playerId = nextPlayerId++
        try {
            val player = PlayerKitPlayer(
                context = context,
                messenger = messenger,
                textureRegistry = textureRegistry,
                playerId = playerId,
                url = url,
                headers = call.argument<Map<String, String>>("headers") ?: emptyMap(),
                bufferMinMs = call.argument<Number>("bufferMinMs")?.toInt() ?: 1000,
                bufferMaxMs = call.argument<Number>("bufferMaxMs")?.toInt() ?: 4000,
                bufferForPlaybackMs = call.argument<Number>("bufferForPlaybackMs")?.toInt() ?: 1000,
                bufferForPlaybackAfterRebufferMs =
                    call.argument<Number>("bufferForPlaybackAfterRebufferMs")?.toInt() ?: 2000,
                looping = call.argument<Boolean>("looping") ?: false,
                speed = call.argument<Number>("speed")?.toFloat() ?: 1f,
                volume = call.argument<Number>("volume")?.toFloat() ?: 1f,
                mixWithOthers = call.argument<Boolean>("mixWithOthers") ?: false,
            )
            players[playerId] = player
            result.success(mapOf("playerId" to playerId, "textureId" to player.textureId))
        } catch (error: Exception) {
            result.error("create_failed", error.message, null)
        }
    }
}
