package com.fenyvo.app

import android.app.NotificationManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.SoundPool
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

internal class FenyvoSoundBridge(
    context: Context,
    engine: FlutterEngine
) {
    private val app = context.applicationContext
    private val audio = app.getSystemService(AudioManager::class.java)
    private val notifications =
        app.getSystemService(NotificationManager::class.java)

    private val channel = MethodChannel(
        engine.dartExecutor.binaryMessenger,
        "fenyvo/sound_effects"
    )

    private val pool = SoundPool.Builder()
        .setMaxStreams(1)
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
        )
        .build()

    private val sounds = mutableMapOf<String, Int>()
    private val ready = mutableSetOf<Int>()
    private var streamId = 0
    private var closed = false

    private val allowed = setOf(
        "fenyvo_native_halo.wav",
        "fenyvo_wing.wav",
        "fenyvo_heart.wav",
        "fenyvo_echo.wav",
        "fenyvo_dissolve.wav",
        "fenyvo_alliance.wav",
        "fenyvo_native_phantom.wav",
        "enigma_whisper.wav",
        "enigma_reveal.wav",
        "enigma_fade.wav"
    )

    init {
        pool.setOnLoadCompleteListener { _, id, status ->
            if (!closed && status == 0) {
                ready.add(id)
            }
        }

        for (name in allowed) {
            try {
                app.assets.openFd(
                    "flutter_assets/assets/sounds/$name"
                ).use { descriptor ->
                    val id = pool.load(descriptor, 1)
                    if (id != 0) sounds[name] = id
                }
            } catch (_: Exception) {
                // An unavailable effect must not affect messaging.
            }
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "play" -> {
                    try {
                        val name = call.argument<String>("asset")
                        val volume = call.argument<Double>("volume") ?: 0.0
                        result.success(play(name, volume))
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "stop" -> {
                    stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun canPlay(): Boolean {
        return !closed &&
            audio.ringerMode == AudioManager.RINGER_MODE_NORMAL &&
            audio.mode == AudioManager.MODE_NORMAL &&
            audio.getStreamVolume(AudioManager.STREAM_NOTIFICATION) > 0 &&
            notifications.currentInterruptionFilter ==
                NotificationManager.INTERRUPTION_FILTER_ALL
    }

    private fun play(name: String?, volume: Double): Boolean {
        if (name == null || name !in allowed ||
            !volume.isFinite() || volume <= 0 ||
            !canPlay()) return false

        val id = sounds[name] ?: return false
        if (id !in ready) return false

        stop()

        val level = volume.coerceIn(0.0, 1.0).toFloat()
        streamId = pool.play(id, level, level, 1, 0, 1.0f)
        return streamId != 0
    }

    private fun stop() {
        if (!closed && streamId != 0) {
            pool.stop(streamId)
            streamId = 0
        }
    }

    fun close() {
        if (closed) return

        channel.setMethodCallHandler(null)
        stop()
        closed = true
        pool.release()
        sounds.clear()
        ready.clear()
    }
}