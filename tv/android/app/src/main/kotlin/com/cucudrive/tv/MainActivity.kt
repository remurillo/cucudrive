package com.cucudrive.tv

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    companion object {
        private const val REMOTE_CHANNEL = "com.cucudrive.tv/remote"
        private const val UPDATER_CHANNEL = "com.cucudrive.tv/updater"
    }

    private var remoteChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        remoteChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            REMOTE_CHANNEL
        )

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            UPDATER_CHANNEL
        ).setMethodCallHandler { call, result ->
            if (call.method == "installApk") {
                val filePath = call.arguments as? String ?: ""
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !packageManager.canRequestPackageInstalls()
                    ) {
                        val settingsIntent = Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:$packageName")
                        ).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(settingsIntent)
                        result.success("permission")
                    } else {
                        val apkFile = File(filePath)
                        val uri = FileProvider.getUriForFile(
                            this,
                            "$packageName.fileprovider",
                            apkFile
                        )
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(
                                Intent.FLAG_ACTIVITY_NEW_TASK or
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION
                            )
                        }
                        startActivity(intent)
                        result.success("ok")
                    }
                } catch (_: Exception) {
                    result.success("error")
                }
            } else {
                result.notImplemented()
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            window?.decorView?.let { ensureFlutterViewFocus(it) }
        }
    }

    private fun ensureFlutterViewFocus(view: View): Boolean {
        if (view is FlutterView) {
            view.isFocusable = true
            view.isFocusableInTouchMode = true
            if (!view.hasFocus()) {
                view.requestFocus()
            }
            return true
        }
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                if (ensureFlutterViewFocus(view.getChildAt(i))) {
                    return true
                }
            }
        }
        return false
    }

    private fun mapTvRemoteAction(keyCode: Int): String? {
        return when (keyCode) {
            KeyEvent.KEYCODE_DPAD_UP -> "up"
            KeyEvent.KEYCODE_DPAD_DOWN -> "down"
            KeyEvent.KEYCODE_DPAD_LEFT -> "left"
            KeyEvent.KEYCODE_DPAD_RIGHT -> "right"
            KeyEvent.KEYCODE_DPAD_CENTER,
            KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_NUMPAD_ENTER,
            KeyEvent.KEYCODE_BUTTON_A,
            KeyEvent.KEYCODE_SPACE -> "select"
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            KeyEvent.KEYCODE_MEDIA_PLAY,
            KeyEvent.KEYCODE_MEDIA_PAUSE -> "play_pause"
            KeyEvent.KEYCODE_MEDIA_NEXT -> "right"
            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> "left"
            KeyEvent.KEYCODE_DEL,
            KeyEvent.KEYCODE_FORWARD_DEL -> "backspace"
            in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 ->
                "digit_${keyCode - KeyEvent.KEYCODE_0}"
            in KeyEvent.KEYCODE_NUMPAD_0..KeyEvent.KEYCODE_NUMPAD_9 ->
                "digit_${keyCode - KeyEvent.KEYCODE_NUMPAD_0}"
            else -> null
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val actionName = mapTvRemoteAction(event.keyCode)
        if (actionName != null && remoteChannel != null) {
            if (event.action == KeyEvent.ACTION_DOWN) {
                remoteChannel?.invokeMethod("key", actionName)
            }
            // Consumimos tanto ACTION_DOWN como ACTION_UP de las teclas del mando
            // para evitar dobles pulsaciones o bloqueos en FlutterView.
            return true
        }
        return super.dispatchKeyEvent(event)
    }
}
