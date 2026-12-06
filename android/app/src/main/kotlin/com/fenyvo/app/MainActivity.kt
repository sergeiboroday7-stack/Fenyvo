package com.fenyvo.app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Build
import android.content.Intent
import android.view.WindowManager
import com.hiennv.flutter_callkit_incoming.getDataActiveCalls
import com.hiennv.flutter_callkit_incoming.CallkitIncomingBroadcastReceiver

class MainActivity: FlutterActivity() {
    private var alert: IncomingCallAlertController? = null
    private var alertChannel: MethodChannel? = null
    private var callWindowChannel: MethodChannel? = null
    private var ringbackChannel: MethodChannel? = null
    private var screenSecurityChannel: MethodChannel? = null
    private var ringback: OutgoingRingbackController? = null
    private var visibleCallId: String? = null
    private var proximityChannel: MethodChannel? = null
    private var proximityController: ProximityCallController? = null
    private var incomingShareBridge: IncomingShareBridge? = null
    private var fenyvoSoundBridge: FenyvoSoundBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        fenyvoSoundBridge?.close()
        fenyvoSoundBridge = try {
            FenyvoSoundBridge(this, flutterEngine)
        } catch (_: Exception) {
            null
        }
        incomingShareBridge = IncomingShareBridge(this, flutterEngine)
        HexVideoAudioLevels.register(flutterEngine.dartExecutor.binaryMessenger, applicationContext)
        callWindowChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "spartan_chat/call_window").also { channel ->
            channel.setMethodCallHandler { call, result ->
                val id = call.argument<String>("callId")
                if (id.isNullOrBlank() || id.length > 100) {
                    result.error("INVALID_CALL", "Call ID required", null)
                } else if (call.method == "accept") {
                    val pending = getDataActiveCalls(this).firstOrNull { it.id == id }
                    if (pending != null && !pending.isAccepted) {
                        sendBroadcast(CallkitIncomingBroadcastReceiver.getIntentAccept(this, pending.toBundle()))
                    }
                    result.success(null)
                } else if (call.method == "show" || call.method == "hide") {
                    val show = call.method == "show"
                    if (show || visibleCallId == id) {
                        visibleCallId = if (show) id else null
                        if (Build.VERSION.SDK_INT >= 27) {
                            setShowWhenLocked(show)
                            setTurnScreenOn(show)
                        } else {
                            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                            if (show) window.addFlags(flags) else window.clearFlags(flags)
                        }
                    }
                    result.success(null)
                } else result.notImplemented()
            }
        }
        proximityController = ProximityCallController(this)
        proximityChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fenyvo/proximity"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "endCall" -> {
                        val id = call.argument<String>("callId")
                        if (id.isNullOrBlank() || id.length > 100) {
                            result.error("INVALID_CALL", "Invalid call ID", null)
                        } else {
                            proximityController?.endCall(id)
                            result.success(null)
                        }
                    }
                    "setEnabled" -> {
                        val id = call.argument<String>("callId")
                        val enabled = call.argument<Boolean>("enabled")
                        if (id.isNullOrBlank() || id.length > 100 || enabled == null) {
                            result.error("INVALID_ARGUMENT", "Invalid call state", null)
                        } else {
                            result.success(
                                proximityController?.setEnabled(id, enabled) ?: false
                            )
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        alert = IncomingCallAlertController(this)
        alertChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "spartan_chat/incoming_call_alert").also { channel ->
            channel.setMethodCallHandler { call, result ->
                val id = call.argument<String>("callId")
                if (id.isNullOrBlank() || id.length > 100) {
                    result.error("INVALID_CALL", "A valid call ID is required", null)
                } else {
                    when (call.method) {
                        "start" -> { alert?.start(id); result.success(null) }
                        "stop" -> { alert?.stop(id); result.success(null) }
                        else -> result.notImplemented()
                    }
                }
            }
        }
        screenSecurityChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fenyvo/screen_security",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setSecure" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        if (enabled) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        ringback = OutgoingRingbackController()
        ringbackChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "spartan_chat/outgoing_call_tone").also { channel ->
            channel.setMethodCallHandler { call, result ->
                val id = call.argument<String>("callId")
                if (id.isNullOrBlank() || id.length > 100) {
                    result.error("INVALID_CALL", "A valid call ID is required", null)
                } else {
                    when (call.method) {
                        "start" -> { ringback?.start(id); result.success(null) }
                        "stop" -> { ringback?.stopRingback(id); result.success(null) }
                        "busy" -> { ringback?.busy(id); result.success(null) }
                        "ended" -> { ringback?.ended(id); result.success(null) }
                        else -> result.notImplemented()
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        incomingShareBridge?.notifyNewIntent(intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        fenyvoSoundBridge?.close()
        fenyvoSoundBridge = null
        incomingShareBridge?.close()
        incomingShareBridge = null
        callWindowChannel?.setMethodCallHandler(null)
        callWindowChannel = null
        alertChannel?.setMethodCallHandler(null)
        alertChannel = null
        alert?.stop()
        alert = null
        screenSecurityChannel?.setMethodCallHandler(null)
        screenSecurityChannel = null
        ringbackChannel?.setMethodCallHandler(null)
        ringbackChannel = null
        ringback?.stop()
        ringback = null
        proximityController?.stop()
        proximityChannel?.setMethodCallHandler(null)
        proximityChannel = null
        proximityController = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        fenyvoSoundBridge?.close()
        fenyvoSoundBridge = null
        alert?.stop()
        ringback?.stop()
        proximityController?.stop()
        super.onDestroy()
    }
}
