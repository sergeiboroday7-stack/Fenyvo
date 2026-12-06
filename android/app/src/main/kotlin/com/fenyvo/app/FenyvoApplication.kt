package com.fenyvo.app

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.os.Bundle
import com.hiennv.flutter_callkit_incoming.CallkitEventCallback
import com.hiennv.flutter_callkit_incoming.FlutterCallkitIncomingPlugin
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

/** Decline must reach the caller even if no Flutter UI engine is running. */
class FenyvoApplication : Application(), CallkitEventCallback {
    private val network = Executors.newSingleThreadExecutor()
    override fun onCreate() {
        super.onCreate()
        createFenyvoMessageChannels()
        FlutterCallkitIncomingPlugin.registerEventCallback(this)
    }
    private fun createFenyvoMessageChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val audio = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
        fun create(id: String, label: String, sound: Int, privateContent: Boolean) {
            if (manager.getNotificationChannel(id) != null) return
            val channel = NotificationChannel(id, label, NotificationManager.IMPORTANCE_HIGH)
            channel.enableVibration(true)
            channel.setSound(Uri.parse("android.resource://" + packageName + "/" + sound), audio)
            if (privateContent) channel.lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            manager.createNotificationChannel(channel)
        }
        create("spartan_messages_v2", "FENYVO", R.raw.fenyvo_halo, false)
        create("fenyvo_enigma_messages_v2", "FENYVO ENIGMA", R.raw.fenyvo_enigma_phantom, true)
        create("fenyvo_enigma_invites_v2", "FENYVO ENIGMA", R.raw.fenyvo_enigma_arrival, true)
    }

    @Suppress("DEPRECATION")
    override fun onCallEvent(event: CallkitEventCallback.CallEvent, callData: Bundle) {
        if (event != CallkitEventCallback.CallEvent.DECLINE) return
        val extra = callData.getSerializable("EXTRA_CALLKIT_EXTRA") as? Map<*, *> ?: return
        val endpoint = extra["endpoint"]?.toString() ?: return
        val token = extra["callToken"]?.toString() ?: return
        val expires = extra["expiresAt"]?.toString()?.toLongOrNull() ?: return
        if (expires < System.currentTimeMillis() || !token.matches(Regex("[0-9a-f]{64}"))) return
        network.execute {
            var connection: HttpURLConnection? = null
            try {
                val url = URL(endpoint)
                if (url.protocol !in listOf("http", "https") || !url.path.startsWith("/calls/")) return@execute
                connection = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    connectTimeout = 4000
                    readTimeout = 4000
                    instanceFollowRedirects = false
                    setRequestProperty("Authorization", "Bearer $token")
                    setFixedLengthStreamingMode(0)
                    doOutput = true
                }
                connection.outputStream.close()
                connection.responseCode
            } catch (_: Exception) {
                // The server's short ringing deadline remains the fallback.
            } finally { connection?.disconnect() }
        }
    }
}
