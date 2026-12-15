package com.example.elephant_frontend

import android.app.PictureInPictureParams
import android.content.Intent
import android.content.res.Configuration
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Rational
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// A FragmentActivity, which the fingerprint prompt (App lock) needs.
class MainActivity : FlutterFragmentActivity() {
    private var callAudio: CallAudio? = null
    private var bluetoothAccess: BluetoothAccess? = null
    private var locationFinder: LocationFinder? = null
    private var callScreenOpen = false
    private val handler = Handler(Looper.getMainLooper())

    // Whether leaving the app should shrink it to a floating window: only
    // while a video call is on screen.
    private var pictureInPictureAllowed = false
    private var pictureInPictureChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Block capture from the first frame, before Flutter has started, so
        // the recent-apps preview never shows a chat when the person asked for
        // screen security. (shared_preferences keeps its keys under "flutter.")
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        setSecure(prefs.getBoolean("flutter.screen_security", false))
        showIfCalling(intent)
    }

    /** Blocks screenshots, screen recording and the recent-apps preview. */
    private fun setSecure(on: Boolean) {
        if (on) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        showIfCalling(intent)
    }

    /**
     * Opened from an incoming-call notification: show over the lock screen
     * and turn the screen on, so the call can be answered without unlocking.
     * The call screen turns this off again when it closes.
     */
    private fun showIfCalling(intent: Intent?) {
        val payload = intent?.getStringExtra("payload") ?: return
        if (intent.action == "SELECT_NOTIFICATION" && payload.contains("\"call\"")) {
            setOverLockScreen(true)
            // If the call has already ended, the call screen never opens; the
            // app mustn't stay usable over the lock screen.
            handler.postDelayed({ if (!callScreenOpen) setOverLockScreen(false) }, 20_000)
        }
    }

    private fun pictureInPictureParams(auto: Boolean): PictureInPictureParams {
        val builder = PictureInPictureParams.Builder().setAspectRatio(Rational(9, 16))
        // From Android 12 the phone does it itself when the person leaves.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) builder.setAutoEnterEnabled(auto)
        return builder.build()
    }

    private fun allowPictureInPicture(on: Boolean) {
        pictureInPictureAllowed = on
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            setPictureInPictureParams(pictureInPictureParams(on))
        }
    }

    // Before Android 12 the app has to ask for it when the person leaves.
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (pictureInPictureAllowed &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            Build.VERSION.SDK_INT < Build.VERSION_CODES.S
        ) {
            enterPictureInPictureMode(pictureInPictureParams(true))
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pictureInPictureChannel?.invokeMethod("changed", mapOf("on" to isInPictureInPictureMode))
    }

    private fun setOverLockScreen(on: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(on)
            setTurnScreenOn(on)
        } else {
            @Suppress("DEPRECATION")
            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (on) window.addFlags(flags) else window.clearFlags(flags)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val finder = LocationFinder(this)
        locationFinder = finder
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "elephant/location")
            .setMethodCallHandler { call, result ->
                if (call.method == "current") finder.current(result) else result.notImplemented()
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "elephant/window")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "secure" -> {
                        setSecure(call.argument<Boolean>("on") == true)
                        result.success(null)
                    }
                    // What the phone is called, for the list of signed-in devices.
                    "deviceName" -> {
                        val maker = Build.MANUFACTURER.orEmpty().replaceFirstChar { it.uppercase() }
                        val model = Build.MODEL.orEmpty()
                        result.success(
                            if (model.startsWith(maker, ignoreCase = true)) model else "$maker $model".trim()
                        )
                    }
                    else -> result.notImplemented()
                }
            }

        val pip = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "elephant/pip")
        pictureInPictureChannel = pip
        pip.setMethodCallHandler { call, result ->
            if (call.method == "allow") {
                allowPictureInPicture(call.argument<Boolean>("on") == true)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        val audio = CallAudio(applicationContext)
        callAudio = audio
        val bluetooth = BluetoothAccess(this)
        bluetoothAccess = bluetooth
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "elephant/call")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "ring" -> audio.ring()
                    "ringback" -> audio.ringback()
                    "stopTones" -> audio.stopTones()
                    "bluetoothHeadsetConnected" -> {
                        result.success(bluetooth.headsetConnected())
                        return@setMethodCallHandler
                    }
                    "bluetoothPermissionGranted" -> {
                        result.success(bluetooth.granted())
                        return@setMethodCallHandler
                    }
                    "requestBluetoothPermission" -> {
                        bluetooth.request(result)
                        return@setMethodCallHandler
                    }
                    "overLockScreen" -> {
                        callScreenOpen = call.argument<Boolean>("on") == true
                        setOverLockScreen(callScreenOpen)
                    }
                    "inCall" -> {
                        val on = call.argument<Boolean>("on") == true
                        audio.setInCall(on)
                        // Volume keys set the call's volume, not the media volume.
                        volumeControlStream =
                            if (on) AudioManager.STREAM_VOICE_CALL else AudioManager.USE_DEFAULT_STREAM_TYPE
                        if (on) {
                            CallService.start(this, call.argument<String>("name") ?: "")
                        } else {
                            CallService.stop(this)
                        }
                    }
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                result.success(null)
            }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<String>,
        grantResults: IntArray,
    ) {
        if (locationFinder?.onPermissionResult(requestCode, grantResults) != true &&
            bluetoothAccess?.onPermissionResult(requestCode, grantResults) != true
        ) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    override fun onDestroy() {
        callAudio?.release()
        super.onDestroy()
    }
}
