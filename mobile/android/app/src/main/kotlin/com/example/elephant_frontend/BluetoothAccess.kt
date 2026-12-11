package com.example.elephant_frontend

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import io.flutter.plugin.common.MethodChannel

/**
 * What a call needs to use a Bluetooth headset. From Android 12 the app has to
 * be allowed to connect to Bluetooth devices, or the call stays on the phone's
 * speaker even with earbuds in. Whether a headset is connected can be seen
 * without that permission, so the app only asks when it would help.
 */
class BluetoothAccess(private val activity: Activity) {
    private var pending: MethodChannel.Result? = null

    /** Whether a Bluetooth headset or earbuds are connected right now. */
    fun headsetConnected(): Boolean {
        val audio = activity.getSystemService(Activity.AUDIO_SERVICE) as AudioManager
        return audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { isBluetoothHeadset(it) }
    }

    private fun isBluetoothHeadset(device: AudioDeviceInfo): Boolean {
        val type = device.type
        return type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && type == AudioDeviceInfo.TYPE_BLE_HEADSET)
    }

    /** True where no permission is needed (before Android 12) or it is given. */
    fun granted(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            activity.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    /** Asks for the permission, and answers [result] with whether it was given. */
    fun request(result: MethodChannel.Result) {
        if (granted()) {
            result.success(true)
            return
        }
        if (pending != null) {
            // A question is already on screen.
            result.success(false)
            return
        }
        pending = result
        activity.requestPermissions(arrayOf(Manifest.permission.BLUETOOTH_CONNECT), REQUEST_CODE)
    }

    /** Returns true if [requestCode] was ours. */
    fun onPermissionResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQUEST_CODE) return false
        pending?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        pending = null
        return true
    }

    companion object {
        private const val REQUEST_CODE = 4312
    }
}
