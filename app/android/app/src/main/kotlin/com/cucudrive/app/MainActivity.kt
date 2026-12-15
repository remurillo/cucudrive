package com.cucudrive.app

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.database.ContentObserver
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.FileObserver
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.MediaStore
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.ref.WeakReference

object CucuDriveEngine {
    private const val ID = "cucudrive_main"
    private const val PREFS_PERMS = "cucudrive_perms"
    private const val KEY_MEDIA_ASKED = "media_perms_asked"
    const val REQ_MEDIA_PERMS = 101

    @Volatile
    private var methodChannel: MethodChannel? = null

    @Volatile
    private var activityRef: WeakReference<MainActivity>? = null

    @Volatile
    private var dartReady = false

    @Volatile
    private var pendingSyncReason: String? = null

    fun attachActivity(activity: MainActivity) {
        activityRef = WeakReference(activity)
    }

    fun detachActivity(activity: MainActivity) {
        if (activityRef?.get() === activity) {
            activityRef = null
        }
    }

    fun get(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(ID)?.let { return it }
        val app = context.applicationContext
        val engine = FlutterEngine(app)
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "cucu/android")
        methodChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "hasStoragePermission" -> {
                    result.success(hasStorageAccess(app))
                }
                "getStoragePermissionDetail" -> {
                    result.success(getStoragePermissionDetail(app))
                }
                "dartReady" -> {
                    dartReady = true
                    val queuedReason = pendingSyncReason
                    pendingSyncReason = null
                    result.success(null)
                    if (queuedReason != null) {
                        Handler(Looper.getMainLooper()).post {
                            try {
                                channel.invokeMethod("triggerSync", mapOf("reason" to queuedReason))
                            } catch (_: Exception) {}
                        }
                    }
                }
                "notifySyncFinished" -> {
                    val args = call.arguments as? Map<*, *>
                    val pendingWifi = args?.get("pendingWifi") as? Boolean ?: false
                    val pendingRetry = args?.get("pendingRetry") as? Boolean ?: false
                    val wifiOnly = args?.get("wifiOnly") as? Boolean ?: true
                    MediaJobService.onSyncFinished(app, pendingWifi, pendingRetry, wifiOnly)
                    result.success(null)
                }
                "isWifiConnected" -> {
                    result.success(isWifiOrUnmetered(app))
                }
                "getDeviceName" -> {
                    result.success(getFriendlyDeviceName(app))
                }
                "requestStoragePermission" -> {
                    requestStorageAccess(app)
                    result.success(null)
                }
                "requestNotificationPermission" -> {
                    requestNotificationAccess(app)
                    result.success(null)
                }
                "setBackgroundEnabled" -> {
                    val on = call.arguments as? Boolean ?: true
                    DriveBackground.setPersistentNotification(app, on)
                    result.success(null)
                }
                "isBackgroundEnabled" -> {
                    result.success(DriveBackground.persistentNotification(app))
                }
                "setAutoUploadEnabled" -> {
                    val on = call.arguments as? Boolean ?: false
                    DriveBackground.setAutoUploadEnabled(app, on)
                    result.success(null)
                }
                "isAutoUploadEnabled" -> {
                    result.success(DriveBackground.autoUploadEnabled(app))
                }
                "setWatchedFolder" -> {
                    val path = call.arguments as? String
                    if (!path.isNullOrBlank()) {
                        DriveBackground.setWatchedFolder(app, path)
                    }
                    result.success(null)
                }
                "setTransferNotification" -> {
                    val args = call.arguments as? Map<*, *>
                    val active = args?.get("active") as? Boolean ?: false
                    val text = args?.get("text") as? String
                    CucuDriveService.setTransferState(app, active, text)
                    if (active) {
                        MediaJobService.extendActiveJobTimeout()
                    }
                    result.success(null)
                }
                "setStatusText" -> {
                    val text = call.arguments as? String ?: "Subidas automáticas activas"
                    CucuDriveService.updateText(app, text)
                    result.success(null)
                }
                "batteryExempt" -> {
                    result.success(DriveBackground.batteryExempt(app))
                }
                "requestBatteryExempt" -> {
                    DriveBackground.requestBatteryExempt(app)
                    result.success(null)
                }
                "openBatterySettings" -> {
                    DriveBackground.openBatterySettings(app)
                    result.success(null)
                }
                "openAutoStartSettings" -> {
                    result.success(DriveBackground.openAutoStartSettings(app))
                }
                "getDeviceManufacturer" -> {
                    result.success((Build.MANUFACTURER ?: "").trim())
                }
                "getRecentMediaFiles" -> {
                    val folderPath = when (val arg = call.arguments) {
                        is String -> arg
                        is Map<*, *> -> arg["folderPath"] as? String
                        else -> null
                    }
                    result.success(getMediaFilesInFolder(app, folderPath))
                }
                "getRecentMediaMetadata" -> {
                    val folderPath = when (val arg = call.arguments) {
                        is String -> arg
                        is Map<*, *> -> arg["folderPath"] as? String
                        else -> null
                    }
                    result.success(getMediaFilesMetadataInFolder(app, folderPath))
                }
                "openUrl" -> {
                    val raw = call.arguments as? String ?: ""
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(raw)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        app.startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                // Actualización en la edición directa (APK fuera de tienda). En Google Play no se invoca
                // ni se declara REQUEST_INSTALL_PACKAGES.
                "installApk" -> {
                    val filePath = call.arguments as? String ?: ""
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !app.packageManager.canRequestPackageInstalls()) {
                            val ajuste = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${app.packageName}")).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            app.startActivity(ajuste)
                            result.success("permission")
                        } else {
                            val uri = FileProvider.getUriForFile(app, "${app.packageName}.fileprovider", File(filePath))
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            app.startActivity(intent)
                            result.success("ok")
                        }
                    } catch (_: Exception) {
                        result.success("error")
                    }
                }
                "openFile" -> {
                    val filePath = call.arguments as? String ?: ""
                    try {
                        val file = File(filePath)
                        val uri = FileProvider.getUriForFile(app, "${app.packageName}.fileprovider", file)
                        val ext = file.extension.lowercase()
                        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*"
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, mime)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        app.startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "shareFile" -> {
                    val args = call.arguments as? Map<*, *>
                    val filePath = (args?.get("path") as? String) ?: (call.arguments as? String) ?: ""
                    val subject = (args?.get("subject") as? String) ?: "CucuDrive · Registro de diagnóstico"
                    val mime = (args?.get("mimeType") as? String) ?: "text/plain"
                    try {
                        val file = File(filePath)
                        val uri = FileProvider.getUriForFile(app, "${app.packageName}.fileprovider", file)
                        val share = Intent(Intent.ACTION_SEND).apply {
                            type = mime
                            putExtra(Intent.EXTRA_STREAM, uri)
                            putExtra(Intent.EXTRA_SUBJECT, subject)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        val chooser = Intent.createChooser(share, subject).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        app.startActivity(chooser)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ID, engine)
        return engine
    }

    fun triggerSync(context: Context, reason: String) {
        val engine = get(context)
        val channel = methodChannel ?: MethodChannel(engine.dartExecutor.binaryMessenger, "cucu/android")
        methodChannel = channel
        if (!dartReady) {
            pendingSyncReason = reason
            return
        }
        Handler(Looper.getMainLooper()).post {
            try {
                channel.invokeMethod("triggerSync", mapOf("reason" to reason))
            } catch (_: Exception) {
                pendingSyncReason = reason
            }
        }
    }

    fun notifyPermissionsChanged(context: Context, granted: Boolean) {
        val engine = get(context)
        val channel = methodChannel ?: MethodChannel(engine.dartExecutor.binaryMessenger, "cucu/android")
        methodChannel = channel
        Handler(Looper.getMainLooper()).post {
            try {
                channel.invokeMethod("permissionsChanged", granted)
            } catch (_: Exception) {}
        }
    }

    /**
     * Consulta MediaStore (imágenes y vídeos) con los permisos estándar READ_MEDIA_IMAGES / READ_MEDIA_VIDEO
     * (o READ_EXTERNAL_STORAGE en Android ≤12), sin requerir MANAGE_EXTERNAL_STORAGE.
     * Filtra por la carpeta multimedia configurada (por defecto /storage/emulated/0/DCIM/Camera).
     */
    fun getMediaFilesInFolder(context: Context, folderPath: String?, limitPerType: Int = 50000): List<String> {
        val result = LinkedHashSet<String>()
        var targetFolder = (folderPath?.takeIf { it.isNotBlank() } ?: "/storage/emulated/0/DCIM/Camera")
            .trimEnd('/')
        if (targetFolder.startsWith("/sdcard/")) {
            targetFolder = "/storage/emulated/0/" + targetFolder.removePrefix("/sdcard/")
        }
        val targetPrefix = "$targetFolder/"

        val projection = if (Build.VERSION.SDK_INT >= 29) {
            arrayOf(
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.RELATIVE_PATH,
                MediaStore.MediaColumns.DISPLAY_NAME
            )
        } else {
            arrayOf(
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.SIZE
            )
        }

        val selection = if (Build.VERSION.SDK_INT >= 29) {
            "${MediaStore.MediaColumns.IS_PENDING} = 0"
        } else {
            null
        }
        val sortOrder = "${MediaStore.MediaColumns.DATE_ADDED} DESC"

        fun queryUri(uri: Uri) {
            var count = 0
            try {
                context.contentResolver.query(uri, projection, selection, null, sortOrder)?.use { cursor ->
                    val dataIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                    val sizeIdx = cursor.getColumnIndex(MediaStore.MediaColumns.SIZE)
                    val relIdx = if (Build.VERSION.SDK_INT >= 29) cursor.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH) else -1
                    val nameIdx = if (Build.VERSION.SDK_INT >= 29) cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME) else -1

                    while (cursor.moveToNext() && count < limitPerType) {
                        val size = if (sizeIdx >= 0) cursor.getLong(sizeIdx) else 0L
                        if (size <= 0L) continue

                        var path = if (dataIdx >= 0) cursor.getString(dataIdx) else null
                        if (path.isNullOrBlank() && relIdx >= 0 && nameIdx >= 0) {
                            val rel = cursor.getString(relIdx)
                            val name = cursor.getString(nameIdx)
                            if (!rel.isNullOrBlank() && !name.isNullOrBlank()) {
                                path = "/storage/emulated/0/${rel.trimStart('/')}$name"
                            }
                        }

                        if (!path.isNullOrBlank() && path.startsWith(targetPrefix, ignoreCase = true)) {
                            if (result.add(path)) {
                                count++
                            }
                        }
                    }
                }
            } catch (_: Exception) {}
        }

        queryUri(MediaStore.Images.Media.EXTERNAL_CONTENT_URI)
        queryUri(MediaStore.Video.Media.EXTERNAL_CONTENT_URI)
        return ArrayList(result)
    }

    /**
     * Igual que [getMediaFilesInFolder], pero devuelve además la fecha real de captura
     * (`DATE_TAKEN`, en milisegundos) y `DATE_ADDED` / `DATE_MODIFIED` de MediaStore para
     * distinguir con precisión fotos antiguas cuyo `mtime` en disco haya sido alterado.
     */
    fun getMediaFilesMetadataInFolder(
        context: Context,
        folderPath: String?,
        limitPerType: Int = 50000
    ): List<Map<String, Any>> {
        val seen = HashSet<String>()
        val result = ArrayList<Map<String, Any>>()
        var targetFolder = (folderPath?.takeIf { it.isNotBlank() } ?: "/storage/emulated/0/DCIM/Camera")
            .trimEnd('/')
        if (targetFolder.startsWith("/sdcard/")) {
            targetFolder = "/storage/emulated/0/" + targetFolder.removePrefix("/sdcard/")
        }
        val targetPrefix = "$targetFolder/"

        val projection = if (Build.VERSION.SDK_INT >= 29) {
            arrayOf(
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.RELATIVE_PATH,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.DATE_TAKEN,
                MediaStore.MediaColumns.DATE_ADDED,
                MediaStore.MediaColumns.DATE_MODIFIED,
            )
        } else {
            arrayOf(
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_ADDED,
                MediaStore.MediaColumns.DATE_MODIFIED,
            )
        }

        val selection = if (Build.VERSION.SDK_INT >= 29) {
            "${MediaStore.MediaColumns.IS_PENDING} = 0"
        } else {
            null
        }
        val sortOrder = "${MediaStore.MediaColumns.DATE_ADDED} DESC"

        fun queryUri(uri: Uri) {
            var count = 0
            try {
                context.contentResolver.query(uri, projection, selection, null, sortOrder)?.use { cursor ->
                    val dataIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                    val sizeIdx = cursor.getColumnIndex(MediaStore.MediaColumns.SIZE)
                    val relIdx = if (Build.VERSION.SDK_INT >= 29) cursor.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH) else -1
                    val nameIdx = if (Build.VERSION.SDK_INT >= 29) cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME) else -1
                    val takenIdx = if (Build.VERSION.SDK_INT >= 29) cursor.getColumnIndex(MediaStore.MediaColumns.DATE_TAKEN) else -1
                    val addedIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_ADDED)
                    val modIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)

                    while (cursor.moveToNext() && count < limitPerType) {
                        val size = if (sizeIdx >= 0) cursor.getLong(sizeIdx) else 0L
                        if (size <= 0L) continue

                        var path = if (dataIdx >= 0) cursor.getString(dataIdx) else null
                        if (path.isNullOrBlank() && relIdx >= 0 && nameIdx >= 0) {
                            val rel = cursor.getString(relIdx)
                            val name = cursor.getString(nameIdx)
                            if (!rel.isNullOrBlank() && !name.isNullOrBlank()) {
                                path = "/storage/emulated/0/${rel.trimStart('/')}$name"
                            }
                        }

                        if (!path.isNullOrBlank() && path.startsWith(targetPrefix, ignoreCase = true)) {
                            val key = path.lowercase()
                            if (seen.add(key)) {
                                val dateTakenMs = if (takenIdx >= 0 && !cursor.isNull(takenIdx)) cursor.getLong(takenIdx) else 0L
                                val dateAddedSec = if (addedIdx >= 0 && !cursor.isNull(addedIdx)) cursor.getLong(addedIdx) else 0L
                                val dateModSec = if (modIdx >= 0 && !cursor.isNull(modIdx)) cursor.getLong(modIdx) else 0L
                                result.add(
                                    mapOf(
                                        "path" to path,
                                        "dateTakenMs" to dateTakenMs,
                                        "dateAddedMs" to (dateAddedSec * 1000L),
                                        "dateModifiedMs" to (dateModSec * 1000L),
                                    )
                                )
                                count++
                            }
                        }
                    }
                }
            } catch (_: Exception) {}
        }

        queryUri(MediaStore.Images.Media.EXTERNAL_CONTENT_URI)
        queryUri(MediaStore.Video.Media.EXTERNAL_CONTENT_URI)
        return result
    }

    fun hasAllFilesAccess(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && Environment.isExternalStorageManager()
    }

    fun hasNotificationsAccess(c: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= 33) {
            c.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
    }

    fun getStoragePermissionDetail(c: Context): Map<String, Any> {
        val allFiles = hasAllFilesAccess()
        val batteryExempt = DriveBackground.batteryExempt(c)
        val manufacturer = (Build.MANUFACTURER ?: "").trim()
        val serviceRunning = CucuDriveService.isRunning()
        val notifications = hasNotificationsAccess(c)
        if (allFiles) {
            return mapOf(
                "granted" to true,
                "allFiles" to true,
                "images" to true,
                "videos" to true,
                "partial" to false,
                "batteryExempt" to batteryExempt,
                "manufacturer" to manufacturer,
                "serviceRunning" to serviceRunning,
                "notifications" to notifications,
            )
        }
        if (Build.VERSION.SDK_INT >= 33) {
            val img = c.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
            val vid = c.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
            val full = img && vid
            val partial = !full && Build.VERSION.SDK_INT >= 34 &&
                c.checkSelfPermission(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
            return mapOf(
                "granted" to full,
                "allFiles" to false,
                "images" to img,
                "videos" to vid,
                "partial" to partial,
                "batteryExempt" to batteryExempt,
                "manufacturer" to manufacturer,
                "serviceRunning" to serviceRunning,
                "notifications" to notifications,
            )
        }
        val legacy = c.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        return mapOf(
            "granted" to legacy,
            "allFiles" to (Build.VERSION.SDK_INT < Build.VERSION_CODES.R && legacy),
            "images" to legacy,
            "videos" to legacy,
            "partial" to false,
            "batteryExempt" to batteryExempt,
            "manufacturer" to manufacturer,
            "serviceRunning" to serviceRunning,
            "notifications" to notifications,
        )
    }

    fun hasStorageAccess(c: Context): Boolean {
        if (hasAllFilesAccess()) return true
        if (Build.VERSION.SDK_INT >= 33) {
            val img = c.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
            val vid = c.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
            return img && vid
        }
        return c.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
    }

    fun getFriendlyDeviceName(c: Context): String {
        val candidates = mutableListOf<String>()
        try {
            if (Build.VERSION.SDK_INT >= 25) {
                Settings.Global.getString(c.contentResolver, Settings.Global.DEVICE_NAME)
                    ?.trim()
                    ?.takeIf { it.isNotEmpty() }
                    ?.let { candidates.add(it) }
            }
        } catch (_: Exception) {}
        try {
            Settings.Secure.getString(c.contentResolver, "bluetooth_name")
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?.let { candidates.add(it) }
        } catch (_: Exception) {}

        val manufacturer = (Build.MANUFACTURER ?: "").trim()
        val model = (Build.MODEL ?: "").trim()
        val combined = when {
            model.isEmpty() && manufacturer.isEmpty() -> ""
            model.isEmpty() -> manufacturer
            manufacturer.isEmpty() -> model
            model.startsWith(manufacturer, ignoreCase = true) -> model
            else -> "${manufacturer.replaceFirstChar { it.uppercaseChar() }} $model"
        }
        if (combined.isNotEmpty()) {
            candidates.add(combined)
        }

        for (raw in candidates) {
            val clean = raw
                .replace(Regex("[/\\\\:*?\"<>|\\p{Cntrl}]"), " ")
                .replace(Regex("\\s+"), " ")
                .trim()
                .trim('.')
                .take(60)
                .trim()
            if (clean.isNotEmpty()) return clean
        }
        return "Móvil"
    }

    fun isWifiOrUnmetered(c: Context): Boolean {
        return try {
            val cm = c.getSystemService(ConnectivityManager::class.java) ?: return true
            val net = cm.activeNetwork ?: return true
            val caps = cm.getNetworkCapabilities(net) ?: return true
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        } catch (_: Exception) {
            true
        }
    }

    fun requestStorageAccess(c: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (!Environment.isExternalStorageManager()) {
                try {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        Uri.parse("package:${c.packageName}")
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    c.startActivity(intent)
                    return
                } catch (_: Exception) {
                    try {
                        val fallback = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        c.startActivity(fallback)
                        return
                    } catch (_: Exception) {
                    }
                }
            } else {
                DriveBackground.openAppSettings(c)
                return
            }
        }

        val activity = activityRef?.get()
        if (hasStorageAccess(c) || activity == null || activity.isFinishing) {
            DriveBackground.openAppSettings(c)
            return
        }

        val perms = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33) {
            if (activity.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.READ_MEDIA_IMAGES)
            }
            if (activity.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.READ_MEDIA_VIDEO)
            }
            if (activity.checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.ACCESS_MEDIA_LOCATION)
            }
            if (activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.POST_NOTIFICATIONS)
            }
        } else {
            if (activity.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.READ_EXTERNAL_STORAGE)
            }
            if (Build.VERSION.SDK_INT <= 29 &&
                activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            }
            if (Build.VERSION.SDK_INT >= 29 &&
                activity.checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.ACCESS_MEDIA_LOCATION)
            }
        }

        if (perms.isEmpty()) {
            DriveBackground.openAppSettings(c)
            return
        }

        val prefs = c.getSharedPreferences(PREFS_PERMS, Context.MODE_PRIVATE)
        val alreadyAsked = prefs.getBoolean(KEY_MEDIA_ASKED, false)
        val anyRationale = perms.any { activity.shouldShowRequestPermissionRationale(it) }
        val isPartial = Build.VERSION.SDK_INT >= 34 &&
            c.checkSelfPermission(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED

        if (alreadyAsked && !anyRationale && !isPartial) {
            DriveBackground.openAppSettings(c)
            return
        }

        prefs.edit().putBoolean(KEY_MEDIA_ASKED, true).apply()
        Handler(Looper.getMainLooper()).post {
            try {
                activity.requestPermissions(perms.toTypedArray(), REQ_MEDIA_PERMS)
            } catch (_: Exception) {
                DriveBackground.openAppSettings(c)
            }
        }
    }

    fun requestNotificationAccess(c: Context) {
        if (Build.VERSION.SDK_INT >= 33 && !hasNotificationsAccess(c)) {
            val activity = activityRef?.get()
            if (activity != null && !activity.isFinishing) {
                try {
                    activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_MEDIA_PERMS)
                    return
                } catch (_: Exception) {}
            }
        }
        try {
            val intent = if (Build.VERSION.SDK_INT >= 26) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, c.packageName)
            } else {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${c.packageName}"))
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            c.startActivity(intent)
        } catch (_: Exception) {
            DriveBackground.openAppSettings(c)
        }
    }
}

object DriveBackground {
    private const val PREFS = "cucudrive_bg"
    private const val DEFAULT_WATCHED_FOLDER = "/storage/emulated/0/DCIM/Camera"

    // Por defecto true: mantiene el servicio persistente (specialUse) en segundo plano para
    // sobrevivir al ahorro agresivo de batería en Honor (MagicOS), Huawei, Xiaomi y Samsung.
    fun persistentNotification(c: Context): Boolean =
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("persistent_notification", true)

    fun setPersistentNotification(c: Context, on: Boolean) {
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("persistent_notification", on).apply()
        CucuDriveService.syncVisibility(c)
    }

    // Por defecto false hasta que el usuario vincula cuenta y activa las subidas automáticas.
    fun autoUploadEnabled(c: Context): Boolean =
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("auto_upload_enabled", false)

    fun setAutoUploadEnabled(c: Context, on: Boolean) {
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("auto_upload_enabled", on).apply()
        if (on) {
            MediaJobScheduler.schedule(c)
            MediaJobScheduler.schedulePeriodic(c)
        } else {
            cancelServiceRestart(c)
            MediaJobScheduler.cancel(c)
            CucuDriveService.setTransferState(c, false, null)
        }
        CucuDriveService.syncVisibility(c)
    }

    fun scheduleServiceRestart(c: Context, delayMs: Long = 2500L) {
        if (!autoUploadEnabled(c)) return
        try {
            val am = c.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
            val intent = Intent(c, RestartServiceReceiver::class.java)
            val pi = PendingIntent.getBroadcast(
                c,
                7209,
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val triggerAt = SystemClock.elapsedRealtime() + delayMs
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
            } else {
                am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
            }
        } catch (_: Exception) {}
    }

    fun cancelServiceRestart(c: Context) {
        try {
            val am = c.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
            val intent = Intent(c, RestartServiceReceiver::class.java)
            val pi = PendingIntent.getBroadcast(
                c,
                7209,
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_NO_CREATE,
            )
            if (pi != null) am.cancel(pi)
        } catch (_: Exception) {}
    }

    fun watchedFolder(c: Context): String =
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString("watched_folder", DEFAULT_WATCHED_FOLDER)
            ?.takeIf { it.isNotBlank() }
            ?: DEFAULT_WATCHED_FOLDER

    fun setWatchedFolder(c: Context, path: String) {
        val clean = path.trim().trimEnd('/')
        if (clean.isEmpty()) return
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("watched_folder", clean).apply()
        CucuDriveService.updateWatchedFolder(clean)
    }

    fun start(c: Context) {
        if (autoUploadEnabled(c)) {
            MediaJobScheduler.schedule(c)
            MediaJobScheduler.schedulePeriodic(c)
        }
        CucuDriveService.syncVisibility(c)
    }

    fun batteryExempt(c: Context): Boolean {
        val pm = c.getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(c.packageName)
    }

    /**
     * Lanza el diálogo directo del sistema Android para excluir CucuDrive de las optimizaciones
     * de batería (Sin restricciones). Si ya está concedido o el fabricante lo bloquea, abre los
     * ajustes de batería o de la app.
     */
    fun requestBatteryExempt(c: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !batteryExempt(c)) {
            try {
                val intent = Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:${c.packageName}")
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                c.startActivity(intent)
                return
            } catch (_: Exception) {
            }
        }
        openBatterySettings(c)
    }

    fun openBatterySettings(c: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                c.startActivity(
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                return
            } catch (_: Exception) {
            }
        }
        openAppSettings(c)
    }

    /**
     * Abre el gestor de «Inicio de aplicaciones / Segundo plano» propio del fabricante
     * (especialmente útil en Honor MagicOS, Huawei EMUI, Xiaomi HyperOS/MIUI, Oppo, Vivo y Samsung).
     */
    fun openAutoStartSettings(c: Context): Boolean {
        val candidates = listOf(
            // Honor MagicOS
            ComponentName("com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
            ComponentName("com.hihonor.systemmanager", "com.hihonor.systemmanager.appcontrol.activity.StartupAppControlActivity"),
            ComponentName("com.hihonor.systemmanager", "com.hihonor.systemmanager.optimize.process.ProtectActivity"),
            // Huawei / Honor (EMUI / MagicOS compat)
            ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
            ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity"),
            ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.optimize.process.ProtectActivity"),
            // Xiaomi / Redmi / POCO
            ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"),
            // Oppo / OnePlus / Realme
            ComponentName("com.oplus.battery", "com.oplus.powermanager.fuelgaue.PowerUsageModelActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"),
            // Vivo
            ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
            ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
            // Samsung
            ComponentName("com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"),
            ComponentName("com.samsung.android.sm", "com.samsung.android.sm.battery.ui.BatteryActivity"),
        )
        for (cn in candidates) {
            try {
                val intent = Intent().apply {
                    component = cn
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (c.packageManager.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY) != null) {
                    c.startActivity(intent)
                    return true
                }
            } catch (_: Exception) {
            }
        }
        openAppSettings(c)
        return false
    }

    fun openAppSettings(c: Context) {
        try {
            c.startActivity(
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${c.packageName}"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        } catch (_: Exception) {
        }
    }
}

class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine {
        return CucuDriveEngine.get(context)
    }

    override fun shouldDestroyEngineWithHost() = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        CucuDriveEngine.attachActivity(this)
        DriveBackground.start(this)
        if (Build.VERSION.SDK_INT >= 33) {
            val perms = mutableListOf<String>()
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.POST_NOTIFICATIONS)
            }
            if (checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.READ_MEDIA_IMAGES)
            }
            if (checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.READ_MEDIA_VIDEO)
            }
            if (checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.ACCESS_MEDIA_LOCATION)
            }
            if (perms.isNotEmpty()) {
                requestPermissions(perms.toTypedArray(), CucuDriveEngine.REQ_MEDIA_PERMS)
            }
        } else {
            val perms = mutableListOf<String>()
            if (checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.READ_EXTERNAL_STORAGE)
            }
            if (Build.VERSION.SDK_INT >= 29 &&
                checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                perms.add(Manifest.permission.ACCESS_MEDIA_LOCATION)
            }
            if (perms.isNotEmpty()) {
                requestPermissions(perms.toTypedArray(), CucuDriveEngine.REQ_MEDIA_PERMS)
            }
        }
    }

    override fun onResume() {
        super.onResume()
        CucuDriveEngine.attachActivity(this)
        CucuDriveEngine.notifyPermissionsChanged(this, CucuDriveEngine.hasStorageAccess(this))
    }

    override fun onDestroy() {
        CucuDriveEngine.detachActivity(this)
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == CucuDriveEngine.REQ_MEDIA_PERMS) {
            CucuDriveEngine.notifyPermissionsChanged(this, CucuDriveEngine.hasStorageAccess(this))
        }
    }
}

class CucuDriveService : Service() {
    private var mediaObserver: ContentObserver? = null
    private var folderObserver: FileObserver? = null
    private var observedFolderPath: String? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        registerMediaObserver()
        registerFolderObserver(DriveBackground.watchedFolder(applicationContext))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        instance = this
        val isSyncTrigger = intent?.getBooleanExtra("triggerSync", false) == true
        if (isSyncTrigger && DriveBackground.autoUploadEnabled(this)) {
            uploading = true
        }
        try {
            ensureChannel(this)
            val n = buildNotification(this, currentDisplayText())
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(
                    ID,
                    n,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                )
            } else {
                startForeground(ID, n)
            }
            running = true
        } catch (_: Exception) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!shouldShowNotification(this)) {
            stopForegroundAndRemove()
            stopSelf()
            return START_NOT_STICKY
        }

        registerMediaObserver()
        registerFolderObserver(DriveBackground.watchedFolder(applicationContext))

        // Aseguramos el motor Flutter en segundo plano
        CucuDriveEngine.get(this)

        if (isSyncTrigger && DriveBackground.autoUploadEnabled(this)) {
            val reason = intent.getStringExtra("reason") ?: "Nueva foto o vídeo detectado en la cámara"
            onMediaDetected(this, reason)
        }

        val sticky = DriveBackground.autoUploadEnabled(this) && DriveBackground.persistentNotification(this)
        return if (sticky) START_STICKY else START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        if (DriveBackground.autoUploadEnabled(applicationContext)) {
            MediaJobScheduler.schedule(applicationContext)
            MediaJobScheduler.schedulePeriodic(applicationContext)
            if (DriveBackground.persistentNotification(applicationContext)) {
                // Al pulsar «Cerrar todas» en Honor/MagicOS, el proceso muere justo tras onTaskRemoved:
                // programamos un reinicio diferido vía AlarmManager para recuperar el servicio a los 2,5 s.
                DriveBackground.scheduleServiceRestart(applicationContext, 2500L)
            }
        }
    }

    /**
     * Salvaguarda para Android 15 (API 35+): detiene limpiamente si el sistema solicita timeout.
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        setTransferState(this, false, null)
        stopForegroundAndRemove()
        stopSelf(startId)
    }

    private fun registerMediaObserver() {
        if (mediaObserver == null) {
            val handler = Handler(Looper.getMainLooper())
            mediaObserver = object : ContentObserver(handler) {
                override fun onChange(selfChange: Boolean, uri: Uri?) {
                    super.onChange(selfChange, uri)
                    if (!DriveBackground.autoUploadEnabled(applicationContext)) return
                    onMediaDetected(applicationContext, "Nueva foto o vídeo detectado en la cámara")
                }
            }
            try {
                contentResolver.registerContentObserver(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                    true,
                    mediaObserver!!
                )
                contentResolver.registerContentObserver(
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                    true,
                    mediaObserver!!
                )
            } catch (_: Exception) {}
        }
    }

    private fun unregisterMediaObserver() {
        mediaObserver?.let {
            try {
                contentResolver.unregisterContentObserver(it)
            } catch (_: Exception) {}
        }
        mediaObserver = null
    }

    fun registerFolderObserver(folderPath: String) {
        val clean = folderPath.trim().trimEnd('/')
        if (clean.isEmpty()) return
        if (observedFolderPath == clean && folderObserver != null) return
        unregisterFolderObserver()
        val dir = File(clean)
        if (!dir.exists() || !dir.isDirectory) return
        val mask = FileObserver.CLOSE_WRITE or FileObserver.MOVED_TO
        try {
            val obs = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                object : FileObserver(dir, mask) {
                    override fun onEvent(event: Int, path: String?) {
                        if (path.isNullOrBlank() || path.startsWith(".") || path.endsWith(".cucutmp")) return
                        if (!DriveBackground.autoUploadEnabled(applicationContext)) return
                        onMediaDetected(applicationContext, "Archivo nuevo detectado en $clean")
                    }
                }
            } else {
                @Suppress("DEPRECATION")
                object : FileObserver(clean, mask) {
                    override fun onEvent(event: Int, path: String?) {
                        if (path.isNullOrBlank() || path.startsWith(".") || path.endsWith(".cucutmp")) return
                        if (!DriveBackground.autoUploadEnabled(applicationContext)) return
                        onMediaDetected(applicationContext, "Archivo nuevo detectado en $clean")
                    }
                }
            }
            obs.startWatching()
            folderObserver = obs
            observedFolderPath = clean
        } catch (_: Exception) {
        }
    }

    private fun unregisterFolderObserver() {
        try {
            folderObserver?.stopWatching()
        } catch (_: Exception) {}
        folderObserver = null
        observedFolderPath = null
    }

    private fun stopForegroundAndRemove() {
        try {
            if (Build.VERSION.SDK_INT >= 24) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {
        }
        try {
            getSystemService(NotificationManager::class.java)?.cancel(ID)
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        unregisterMediaObserver()
        unregisterFolderObserver()
        if (instance == this) instance = null
        running = false
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {}
        stopForegroundAndRemove()
        if (DriveBackground.autoUploadEnabled(applicationContext) &&
            DriveBackground.persistentNotification(applicationContext)) {
            MediaJobScheduler.schedule(applicationContext)
            MediaJobScheduler.schedulePeriodic(applicationContext)
            DriveBackground.scheduleServiceRestart(applicationContext, 3000L)
        }
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "cucudrive_sync"
        private const val ID = 7201
        @Volatile
        private var instance: CucuDriveService? = null
        @Volatile
        private var wakeLock: PowerManager.WakeLock? = null
        @Volatile
        private var wifiLock: WifiManager.WifiLock? = null
        @Volatile
        private var statusText = "Subidas automáticas activas en segundo plano"
        @Volatile
        private var transferText = "Comprobando fotos para CucuDrive…"
        @Volatile
        private var uploading = false
        @Volatile
        private var running = false

        fun isRunning(): Boolean = running

        private val mainHandler = Handler(Looper.getMainLooper())
        private var pendingSyncRunnable: Runnable? = null
        private var idleShutdownRunnable: Runnable? = null
        private var lastMediaDetectedMs = 0L

        fun updateWatchedFolder(path: String) {
            mainHandler.post {
                instance?.registerFolderObserver(path)
            }
        }

        fun onMediaDetected(c: Context, reason: String) {
            if (!DriveBackground.autoUploadEnabled(c)) return
            setTransferState(c, true, "Comprobando nuevas fotos…")
            pendingSyncRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingSyncRunnable = Runnable {
                if (DriveBackground.autoUploadEnabled(c)) {
                    CucuDriveEngine.triggerSync(c, reason)
                }
            }
            // Margen inicial para que la app de cámara termine de escribir la foto y su postprocesado HDR/EXIF
            mainHandler.postDelayed(pendingSyncRunnable!!, 3000)

            val currentMs = SystemClock.elapsedRealtime()
            lastMediaDetectedMs = currentMs
            scheduleIdleSafetyShutdown(c, currentMs, 60000L)
        }

        private fun scheduleIdleSafetyShutdown(c: Context, tokenMs: Long, delayMs: Long) {
            idleShutdownRunnable?.let { mainHandler.removeCallbacks(it) }
            idleShutdownRunnable = Runnable {
                if (uploading && lastMediaDetectedMs == tokenMs) {
                    setTransferState(c, false, null)
                }
            }
            mainHandler.postDelayed(idleShutdownRunnable!!, delayMs)
        }

        private fun shouldShowNotification(c: Context): Boolean {
            return uploading || (DriveBackground.autoUploadEnabled(c) && DriveBackground.persistentNotification(c))
        }

        private fun currentDisplayText(): String {
            return if (uploading) transferText else statusText
        }

        private fun ensureChannel(c: Context) {
            if (Build.VERSION.SDK_INT >= 26) {
                val nm = c.getSystemService(NotificationManager::class.java) ?: return
                val ch = NotificationChannel(
                    CHANNEL,
                    "Subidas automáticas en segundo plano",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "Muestra el estado de subida automática de fotos y vídeos a Google Drive."
                    setShowBadge(false)
                }
                nm.createNotificationChannel(ch)
            }
        }

        fun setTransferState(c: Context, active: Boolean, text: String?) {
            uploading = active
            if (active) {
                // Cada actualización de progreso desde Flutter renueva el temporizador de seguridad
                // para no soltar WakeLock/WifiLock a los 60 s en subidas largas de vídeo.
                val nowMs = SystemClock.elapsedRealtime()
                lastMediaDetectedMs = nowMs
                scheduleIdleSafetyShutdown(c, nowMs, 5 * 60 * 1000L)
            } else {
                idleShutdownRunnable?.let { mainHandler.removeCallbacks(it) }
                idleShutdownRunnable = null
            }
            if (text != null && text.isNotBlank()) {
                transferText = text
            } else if (!active) {
                transferText = "Comprobando fotos para CucuDrive…"
            }

            try {
                if (active) {
                    if (wakeLock == null) {
                        val pm = c.getSystemService(Context.POWER_SERVICE) as? PowerManager
                        wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "cucudrive:upload_wakelock")
                        wakeLock?.setReferenceCounted(false)
                    }
                    // Renovar el WakeLock con margen de 15 min en cada transferencia activa
                    wakeLock?.acquire(15 * 60 * 1000L)

                    if (wifiLock == null) {
                        val wm = c.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                        wifiLock = wm?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "cucudrive:upload_wifilock")
                        wifiLock?.setReferenceCounted(false)
                    }
                    if (wifiLock?.isHeld != true) {
                        wifiLock?.acquire()
                    }
                } else {
                    if (wakeLock?.isHeld == true) {
                        wakeLock?.release()
                    }
                    if (wifiLock?.isHeld == true) {
                        wifiLock?.release()
                    }
                }
            } catch (_: Exception) {
            }

            syncVisibility(c)
        }

        fun updateText(c: Context, text: String) {
            if (text == statusText) return
            statusText = text
            if (!running) return
            try {
                c.getSystemService(NotificationManager::class.java)
                    ?.notify(ID, buildNotification(c, currentDisplayText()))
            } catch (_: Exception) {
            }
        }

        fun syncVisibility(c: Context) {
            if (shouldShowNotification(c)) {
                if (running) {
                    try {
                        ensureChannel(c)
                        c.getSystemService(NotificationManager::class.java)
                            ?.notify(ID, buildNotification(c, currentDisplayText()))
                    } catch (_: Exception) {
                    }
                } else {
                    try {
                        val i = Intent(c, CucuDriveService::class.java)
                        if (Build.VERSION.SDK_INT >= 26) c.startForegroundService(i) else c.startService(i)
                    } catch (_: Exception) {
                        try {
                            ensureChannel(c)
                            c.getSystemService(NotificationManager::class.java)
                                ?.notify(ID, buildNotification(c, currentDisplayText()))
                        } catch (_: Exception) {
                        }
                    }
                }
            } else {
                instance?.stopForegroundAndRemove()
                try {
                    c.stopService(Intent(c, CucuDriveService::class.java))
                } catch (_: Exception) {
                }
                try {
                    c.getSystemService(NotificationManager::class.java)?.cancel(ID)
                } catch (_: Exception) {}
            }
        }

        private fun buildNotification(c: Context, text: String): Notification {
            val open = PendingIntent.getActivity(
                c,
                0,
                Intent(c, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(c, CHANNEL) else Notification.Builder(c)
            return b.setContentTitle("CucuDrive")
                .setContentText(text)
                .setSmallIcon(R.drawable.ic_stat_cucu)
                .setColor(0xFF0D2C6E.toInt())
                .setContentIntent(open)
                .setOngoing(true)
                .setShowWhen(false)
                .setOnlyAlertOnce(true)
                .build()
        }
    }
}

class MediaJobService : JobService() {
    private var activeObserver: ContentObserver? = null

    override fun onStartJob(params: JobParameters?): Boolean {
        if (!DriveBackground.autoUploadEnabled(applicationContext)) {
            jobFinished(params, false)
            return false
        }

        val jobId = params?.jobId ?: MediaJobScheduler.JOB_ID_MEDIA
        activeService = this
        activeParams = params
        mediaChangedDuringJob = false

        registerActiveMediaObserver()

        // Aseguramos el motor Flutter en segundo plano. No llamamos a jobFinished() todavía:
        // mantener vivo el JobService evita que Android 12–15 congele el proceso o bloquee la subida
        // cuando startForegroundService(dataSync) no está permitido desde segundo plano.
        CucuDriveEngine.get(applicationContext)

        val reason = when (jobId) {
            MediaJobScheduler.JOB_ID_RETRY -> "Reintento automático de subidas pendientes"
            MediaJobScheduler.JOB_ID_PERIODIC -> "Comprobación periódica en segundo plano"
            else -> "Nueva foto o vídeo detectado en la cámara"
        }
        val initialDelayMs = if (jobId == MediaJobScheduler.JOB_ID_MEDIA) 2500L else 500L

        mainHandler.removeCallbacksAndMessages(JOB_TOKEN)
        mainHandler.postAtTime(
            {
                CucuDriveService.setTransferState(applicationContext, true, "Comprobando fotos y vídeos nuevos…")
                CucuDriveEngine.triggerSync(applicationContext, reason)
            },
            JOB_TOKEN,
            SystemClock.uptimeMillis() + initialDelayMs,
        )

        // Margen de seguridad inicial de 90 s (se renueva a 5 min en cada actualización de progreso)
        scheduleJobSafetyTimeout(90_000L)
        return true
    }

    override fun onStopJob(params: JobParameters?): Boolean {
        unregisterActiveMediaObserver()
        mainHandler.removeCallbacksAndMessages(JOB_TOKEN)
        mainHandler.removeCallbacksAndMessages(TIMEOUT_TOKEN)
        if (activeService === this) {
            activeService = null
            activeParams = null
        }
        CucuDriveService.setTransferState(applicationContext, false, null)
        val jobId = params?.jobId ?: MediaJobScheduler.JOB_ID_MEDIA
        if (jobId == MediaJobScheduler.JOB_ID_MEDIA) {
            MediaJobScheduler.schedule(applicationContext)
            return false
        }
        // Si se interrumpió el job de reintento (p. ej. se perdió Wi-Fi), pedimos a JobScheduler reintentarlo
        return true
    }

    private fun registerActiveMediaObserver() {
        if (activeObserver != null) return
        val observer = object : ContentObserver(mainHandler) {
            override fun onChange(selfChange: Boolean, uri: Uri?) {
                super.onChange(selfChange, uri)
                mediaChangedDuringJob = true
            }
        }
        activeObserver = observer
        try {
            contentResolver.registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, observer)
            contentResolver.registerContentObserver(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true, observer)
        } catch (_: Exception) {}
    }

    private fun unregisterActiveMediaObserver() {
        activeObserver?.let {
            try {
                contentResolver.unregisterContentObserver(it)
            } catch (_: Exception) {}
        }
        activeObserver = null
    }

    private fun finishAndReschedule() {
        unregisterActiveMediaObserver()
        mainHandler.removeCallbacksAndMessages(JOB_TOKEN)
        mainHandler.removeCallbacksAndMessages(TIMEOUT_TOKEN)
        val paramsToFinish = activeParams
        if (activeService === this) {
            activeService = null
            activeParams = null
        }
        val wasMediaJob = (paramsToFinish?.jobId ?: MediaJobScheduler.JOB_ID_MEDIA) == MediaJobScheduler.JOB_ID_MEDIA
        try {
            if (paramsToFinish != null) {
                jobFinished(paramsToFinish, false)
            }
        } catch (_: Exception) {}
        if (wasMediaJob && DriveBackground.autoUploadEnabled(applicationContext)) {
            MediaJobScheduler.schedule(applicationContext)
        }
    }

    companion object {
        private val mainHandler = Handler(Looper.getMainLooper())
        private val JOB_TOKEN = Any()
        private val TIMEOUT_TOKEN = Any()

        @Volatile
        private var activeService: MediaJobService? = null

        @Volatile
        private var activeParams: JobParameters? = null

        @Volatile
        private var mediaChangedDuringJob = false

        fun isMediaJobRunning(): Boolean =
            activeService != null && (activeParams?.jobId ?: MediaJobScheduler.JOB_ID_MEDIA) == MediaJobScheduler.JOB_ID_MEDIA

        fun extendActiveJobTimeout(delayMs: Long = 5 * 60 * 1000L) {
            if (activeService == null) return
            scheduleJobSafetyTimeout(delayMs)
        }

        private fun scheduleJobSafetyTimeout(delayMs: Long) {
            mainHandler.removeCallbacksAndMessages(TIMEOUT_TOKEN)
            mainHandler.postAtTime(
                {
                    activeService?.let { svc ->
                        CucuDriveService.setTransferState(svc.applicationContext, false, null)
                        svc.finishAndReschedule()
                    }
                },
                TIMEOUT_TOKEN,
                SystemClock.uptimeMillis() + delayMs,
            )
        }

        fun onSyncFinished(context: Context, pendingWifi: Boolean, pendingRetry: Boolean, wifiOnly: Boolean) {
            mainHandler.post {
                val svc = activeService
                if (svc != null && mediaChangedDuringJob && !pendingWifi) {
                    mediaChangedDuringJob = false
                    scheduleJobSafetyTimeout(90_000L)
                    mainHandler.removeCallbacksAndMessages(JOB_TOKEN)
                    mainHandler.postAtTime(
                        {
                            CucuDriveEngine.triggerSync(
                                svc.applicationContext,
                                "Nuevo archivo multimedia guardado durante la subida",
                            )
                        },
                        JOB_TOKEN,
                        SystemClock.uptimeMillis() + 2000L,
                    )
                    return@post
                }

                svc?.finishAndReschedule()

                if (pendingWifi) {
                    MediaJobScheduler.schedulePendingRetry(context, wifiOnly = true)
                } else if (pendingRetry) {
                    MediaJobScheduler.schedulePendingRetry(context, wifiOnly = wifiOnly)
                } else {
                    MediaJobScheduler.cancelPendingRetry(context)
                }
            }
        }
    }
}

object MediaJobScheduler {
    const val JOB_ID_MEDIA = 8402
    const val JOB_ID_RETRY = 8403
    const val JOB_ID_PERIODIC = 8404

    fun schedule(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        if (MediaJobService.isMediaJobRunning()) return
        val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        try {
            val component = ComponentName(context, MediaJobService::class.java)
            val builder = JobInfo.Builder(JOB_ID_MEDIA, component)
                .addTriggerContentUri(
                    JobInfo.TriggerContentUri(
                        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                        JobInfo.TriggerContentUri.FLAG_NOTIFY_FOR_DESCENDANTS
                    )
                )
                .addTriggerContentUri(
                    JobInfo.TriggerContentUri(
                        MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                        JobInfo.TriggerContentUri.FLAG_NOTIFY_FOR_DESCENDANTS
                    )
                )
                .setTriggerContentMaxDelay(3000)
                .setTriggerContentUpdateDelay(1000)
            js.schedule(builder.build())
        } catch (_: Exception) {}
    }

    /**
     * Respaldo periódico cada 15 min persistente entre reinicios: garantiza que si un fabricante
     * agresivo (Honor MagicOS, Huawei, Xiaomi) detiene el servicio tras «Cerrar todas», las fotos
     * nuevas se suban igualmente sin tener que abrir la app manualmente.
     */
    fun schedulePeriodic(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        try {
            if (js.getPendingJob(JOB_ID_PERIODIC) != null) return
            val component = ComponentName(context, MediaJobService::class.java)
            val builder = JobInfo.Builder(JOB_ID_PERIODIC, component)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setPeriodic(15 * 60 * 1000L)
                .setPersisted(true)
            js.schedule(builder.build())
        } catch (_: Exception) {}
    }

    fun schedulePendingRetry(context: Context, wifiOnly: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        try {
            val component = ComponentName(context, MediaJobService::class.java)
            val netType = if (wifiOnly) JobInfo.NETWORK_TYPE_UNMETERED else JobInfo.NETWORK_TYPE_ANY
            val builder = JobInfo.Builder(JOB_ID_RETRY, component)
                .setRequiredNetworkType(netType)
                .setMinimumLatency(if (wifiOnly) 5_000L else 60_000L)
                .setBackoffCriteria(60_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                .setPersisted(true)
            js.schedule(builder.build())
        } catch (_: Exception) {}
    }

    fun cancelPendingRetry(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        try {
            js.cancel(JOB_ID_RETRY)
        } catch (_: Exception) {}
    }

    fun cancel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        try {
            js.cancel(JOB_ID_MEDIA)
            js.cancel(JOB_ID_RETRY)
            js.cancel(JOB_ID_PERIODIC)
        } catch (_: Exception) {}
    }
}

class RestartServiceReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!DriveBackground.autoUploadEnabled(context)) return
        try {
            CucuDriveEngine.get(context)
        } catch (_: Exception) {}
        DriveBackground.start(context)
    }
}

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
                if (!DriveBackground.autoUploadEnabled(context)) return
                try {
                    CucuDriveEngine.get(context)
                } catch (_: Exception) {}
                DriveBackground.start(context)
            }
        }
    }
}
