package com.example.player_kit

import android.content.Context
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import java.io.File

/**
 * 进程级磁盘缓存。SimpleCache 对同一目录只允许一个实例，必须在创建播放器之前配置。
 */
internal object PlayerKitCache {
    const val DEFAULT_MAX_BYTES: Long = 200L * 1024 * 1024

    private const val DIRECTORY = "player_kit_video"
    private const val MIN_MAX_BYTES = 16L * 1024 * 1024
    private const val MAX_MAX_BYTES = 2L * 1024 * 1024 * 1024

    @Volatile
    var enabled: Boolean = false
        private set

    @Volatile
    var maxBytes: Long = DEFAULT_MAX_BYTES
        private set

    @Volatile
    private var cache: SimpleCache? = null

    @Synchronized
    fun configure(enabled: Boolean, maxBytes: Long) {
        this.enabled = enabled
        this.maxBytes = maxBytes.coerceIn(MIN_MAX_BYTES, MAX_MAX_BYTES)
        if (!enabled) {
            release()
        }
    }

    @Synchronized
    fun obtain(context: Context): SimpleCache? {
        if (!enabled) {
            return null
        }
        cache?.let { return it }
        val directory = File(context.cacheDir, DIRECTORY)
        return runCatching {
            SimpleCache(
                directory,
                LeastRecentlyUsedCacheEvictor(maxBytes),
                StandaloneDatabaseProvider(context.applicationContext),
            )
        }.onSuccess { cache = it }.getOrNull()
    }

    @Synchronized
    fun release() {
        runCatching { cache?.release() }
        cache = null
    }
}
