package com.example.walkie.walkie_talkie_client

import android.Manifest
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// Requests RECORD_AUDIO / CAMERA for dart_usermedia (which opens the devices
// through the NDK and can't ask by itself). Plugin-free, so the desktop
// builds don't pull in permission_handler's native dependencies.
class MainActivity : FlutterActivity() {
    private var pending: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                val permission = when (call.method to call.arguments) {
                    "request" to "microphone" -> Manifest.permission.RECORD_AUDIO
                    "request" to "camera" -> Manifest.permission.CAMERA
                    else -> null
                }
                if (permission == null) {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                if (checkSelfPermission(permission) ==
                    PackageManager.PERMISSION_GRANTED
                ) {
                    result.success(true)
                    return@setMethodCallHandler
                }
                pending?.success(false)
                pending = result
                requestPermissions(arrayOf(permission), REQUEST_CODE)
            }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_CODE) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pending?.success(granted)
        pending = null
    }

    companion object {
        private const val CHANNEL = "walkie_talkie_client/permissions"
        private const val REQUEST_CODE = 4203
    }
}
