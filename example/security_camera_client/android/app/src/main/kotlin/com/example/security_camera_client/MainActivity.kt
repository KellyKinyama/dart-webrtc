package com.example.security_camera_client

import android.Manifest
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// Requests CAMERA + RECORD_AUDIO for dart_usermedia (which opens the devices
// through the NDK and can't ask by itself). Plugin-free, so the desktop
// builds don't pull in permission_handler's native dependencies.
class MainActivity : FlutterActivity() {
    private var pending: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "requestCameraAndMic") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val missing = PERMISSIONS.filter {
                    checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
                }
                if (missing.isEmpty()) {
                    result.success(true)
                    return@setMethodCallHandler
                }
                pending?.success(false)
                pending = result
                requestPermissions(missing.toTypedArray(), REQUEST_CODE)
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
            grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        pending?.success(granted)
        pending = null
    }

    companion object {
        private const val CHANNEL = "security_camera_client/permissions"
        private const val REQUEST_CODE = 4202
        private val PERMISSIONS =
            arrayOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO)
    }
}
