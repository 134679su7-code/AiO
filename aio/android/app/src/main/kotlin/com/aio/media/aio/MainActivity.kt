package com.aio.media.aio

import android.Manifest
import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.webkit.MimeTypeMap
import android.view.KeyEvent
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : AudioServiceActivity() {
    companion object {
        private const val REQ_CAMERA_PERM = 9401
        private const val REQ_SCAN_QR = 9402
        private const val REQ_NOTIF_PERM = 9403
        private const val VAULT_KS_ALIAS = "aio_vault_session_key_v1"
        private const val PREFS_NAME = "aio_native_prefs"
        private const val KEY_ASKED_NOTIF_PERM = "asked_notif_perm_v1"
    }

    private var volumeChannel: MethodChannel? = null
    private var networkChannel: MethodChannel? = null
    private var lyricsChannel: MethodChannel? = null
    private var shareChannel: MethodChannel? = null
    private var floatingLyrics: FloatingLyricsOverlay? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastNetNotifyMs: Long = 0
    private var lastNetSignature: String? = null
    private var interceptVolumeKeys: Boolean = false
    private var pendingQrResult: MethodChannel.Result? = null
    private val pdfExecutor = Executors.newSingleThreadExecutor()
    private val shareExecutor = Executors.newSingleThreadExecutor()
    private var shareDartReady: Boolean = false
    private var pendingSharePayload: Map<String, Any?>? = null
    private var cachedPdfPath: String? = null
    private var cachedPdfMtime: Long = 0L
    private var cachedPdfPfd: ParcelFileDescriptor? = null
    private var cachedPdfRenderer: PdfRenderer? = null
    private var wantSyncKeepAlive: Boolean = false
    private var lastKeepAliveTitle: String = "AiO"
    private var lastKeepAliveText: String = "云同步已连接"
    private var lastKeepAliveTransferring: Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applyEdgeToEdge(isDark = isSystemNightMode(), bgColor = null)
        cleanupOldIncomingShares()
        handleIncomingShareIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingShareIntent(intent)
    }

    private fun isSystemNightMode(): Boolean {
        val uiMode = resources.configuration.uiMode and
            android.content.res.Configuration.UI_MODE_NIGHT_MASK
        return uiMode == android.content.res.Configuration.UI_MODE_NIGHT_YES
    }

    private fun applyEdgeToEdge(isDark: Boolean, bgColor: Int?) {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS)
        @Suppress("DEPRECATION")
        window.statusBarColor = Color.TRANSPARENT
        @Suppress("DEPRECATION")
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isStatusBarContrastEnforced = false
            window.isNavigationBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val lp = window.attributes
            lp.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            window.attributes = lp
        }
        if (bgColor != null) {
            window.decorView.setBackgroundColor(bgColor)
        }
        val controller = WindowInsetsControllerCompat(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isDark
        controller.isAppearanceLightNavigationBars = !isDark
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        volumeChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/volume_keys"
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setIntercept" -> {
                        interceptVolumeKeys = (call.arguments as? Boolean) == true
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        networkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/device_network"
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isMetered" -> {
                        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                        val active = cm?.activeNetwork
                        val caps = if (active != null) cm.getNetworkCapabilities(active) else null
                        if (cm != null && caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                            // Android VPN tun0 interfaces often report NET_CAPABILITY_NOT_METERED even over 5G!
                            // Inspect real physical underlying networks (excluding VPN) to classify Wi-Fi vs 5G accurately.
                            @Suppress("DEPRECATION")
                            val physicalCaps = cm.allNetworks.mapNotNull { net ->
                                val c = cm.getNetworkCapabilities(net)
                                if (c != null && !c.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) c else null
                            }
                            val hasUnmeteredPhysical = physicalCaps.any { c ->
                                (c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                                    c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) &&
                                    c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                            }
                            val hasCellularPhysical = physicalCaps.any { c ->
                                c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
                                    c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                            }
                            val metered = when {
                                hasUnmeteredPhysical -> false
                                hasCellularPhysical -> true
                                else -> cm.isActiveNetworkMetered
                            }
                            result.success(metered)
                        } else {
                            val isWifiOrUnmetered = caps != null && (
                                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
                                    caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                                )
                            result.success(!isWifiOrUnmetered && cm?.isActiveNetworkMetered == true)
                        }
                    }
                    "getDeviceType" -> {
                        val sw = resources.configuration.smallestScreenWidthDp
                        result.success(if (sw >= 600) "tablet" else "phone")
                    }
                    "moveToBackground" -> {
                        moveTaskToBack(true)
                        result.success(true)
                    }
                    "setSystemBars" -> {
                        @Suppress("UNCHECKED_CAST")
                        val args = call.arguments as? Map<String, Any?>
                        val isDark = (args?.get("isDark") as? Boolean) ?: isSystemNightMode()
                        val bgLong = (args?.get("bg") as? Number)?.toLong()
                        val bgInt = bgLong?.toInt()
                        mainHandler.post {
                            applyEdgeToEdge(isDark = isDark, bgColor = bgInt)
                        }
                        result.success(true)
                    }
                    "setKeepScreenOn" -> {
                        val enable = (call.arguments as? Boolean) == true
                        mainHandler.post {
                            if (enable) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(true)
                    }
                    "setImmersive" -> {
                        val enable = (call.arguments as? Boolean) == true
                        mainHandler.post {
                            val controller = WindowInsetsControllerCompat(window, window.decorView)
                            controller.systemBarsBehavior =
                                WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                            if (enable) {
                                controller.hide(WindowInsetsCompat.Type.systemBars())
                            } else {
                                controller.show(WindowInsetsCompat.Type.systemBars())
                            }
                        }
                        result.success(true)
                    }
                    "getStableSystemBarInsets" -> {
                        try {
                            val density = resources.displayMetrics.density.coerceAtLeast(1f)
                            val rootInsets = ViewCompat.getRootWindowInsets(window.decorView)
                            var topPx = 0
                            var bottomPx = 0
                            var leftPx = 0
                            var rightPx = 0
                            if (rootInsets != null) {
                                val stableBars = rootInsets.getInsetsIgnoringVisibility(
                                    WindowInsetsCompat.Type.systemBars()
                                )
                                val cutout = rootInsets.getInsetsIgnoringVisibility(
                                    WindowInsetsCompat.Type.displayCutout()
                                )
                                topPx = maxOf(stableBars.top, cutout.top)
                                bottomPx = maxOf(stableBars.bottom, cutout.bottom)
                                leftPx = maxOf(stableBars.left, cutout.left)
                                rightPx = maxOf(stableBars.right, cutout.right)
                            }
                            if (topPx <= 0) {
                                val resId = resources.getIdentifier("status_bar_height", "dimen", "android")
                                if (resId > 0) {
                                    topPx = resources.getDimensionPixelSize(resId)
                                }
                            }
                            result.success(
                                mapOf(
                                    "top" to (topPx / density).toDouble(),
                                    "bottom" to (bottomPx / density).toDouble(),
                                    "left" to (leftPx / density).toDouble(),
                                    "right" to (rightPx / density).toDouble()
                                )
                            )
                        } catch (_: Exception) {
                            result.success(null)
                        }
                    }
                    "getBatteryInfo" -> {
                        try {
                            val bm = getSystemService(Context.BATTERY_SERVICE) as? BatteryManager
                            var level = bm?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: -1
                            var charging = false
                            val statusIntent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                            if (statusIntent != null) {
                                val rawLevel = statusIntent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                                val scale = statusIntent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
                                if ((level <= 0 || level > 100) && rawLevel >= 0 && scale > 0) {
                                    level = (rawLevel * 100) / scale
                                }
                                val st = statusIntent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
                                charging = st == BatteryManager.BATTERY_STATUS_CHARGING ||
                                    st == BatteryManager.BATTERY_STATUS_FULL
                            }
                            result.success(mapOf("level" to level, "charging" to charging))
                        } catch (_: Exception) {
                            result.success(mapOf("level" to -1, "charging" to false))
                        }
                    }
                    "setScreenBrightness" -> {
                        val v = (call.arguments as? Number)?.toFloat() ?: -1.0f
                        mainHandler.post {
                            val lp = window.attributes
                            lp.screenBrightness = if (v < 0f) {
                                WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                            } else {
                                v.coerceIn(0.02f, 1.0f)
                            }
                            window.attributes = lp
                        }
                        result.success(true)
                    }
                    "sealVaultSession" -> {
                        val raw = call.arguments as? ByteArray
                        result.success(if (raw != null && raw.isNotEmpty()) sealVaultSessionBytes(raw) else null)
                    }
                    "unsealVaultSession" -> {
                        val sealed = call.arguments as? ByteArray
                        result.success(if (sealed != null && sealed.size > 12) unsealVaultSessionBytes(sealed) else null)
                    }
                    "clearVaultSession" -> {
                        clearVaultSessionKey()
                        result.success(true)
                    }
                    "setSecureFlag" -> {
                        val enable = (call.arguments as? Boolean) == true
                        mainHandler.post {
                            if (enable) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            }
                        }
                        result.success(true)
                    }
                    "updateSyncKeepAlive" -> {
                        @Suppress("UNCHECKED_CAST")
                        val args = call.arguments as? Map<String, Any?>
                        val enabled = (args?.get("enabled") as? Boolean) == true
                        val title = (args?.get("title") as? String) ?: "AiO"
                        val text = (args?.get("text") as? String) ?: "云同步已连接"
                        val transferring = (args?.get("transferring") as? Boolean) == true
                        mainHandler.post {
                            applySyncKeepAlive(enabled, title, text, transferring)
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        SyncKeepAliveService.onSystemWake = {
            mainHandler.post {
                networkChannel?.invokeMethod("systemWake", null)
            }
        }
        registerNetworkWatcher()

        val lyricsCh = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/floating_lyrics"
        )
        lyricsChannel = lyricsCh
        val overlay = FloatingLyricsOverlay(applicationContext) { action ->
            mainHandler.post {
                lyricsChannel?.invokeMethod("onAction", action)
            }
        }
        floatingLyrics = overlay
        lyricsCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "hasPermission" -> result.success(overlay.hasPermission())
                "requestPermission" -> {
                    if (overlay.hasPermission()) {
                        result.success(true)
                    } else {
                        try {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:$packageName")
                            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                }
                "resetPosition" -> {
                    overlay.resetPosition()
                    result.success(true)
                }
                "update" -> {
                    @Suppress("UNCHECKED_CAST")
                    val args = call.arguments as? Map<String, Any?>
                    val visible = (args?.get("visible") as? Boolean) == true
                    val primary = (args?.get("primary") as? String) ?: ""
                    val secondary = (args?.get("secondary") as? String) ?: ""
                    val playing = (args?.get("playing") as? Boolean) == true
                    val locked = (args?.get("locked") as? Boolean) == true
                    val sizeLevel = (args?.get("sizeLevel") as? Number)?.toInt() ?: 1
                    val activeSlot = (args?.get("activeSlot") as? Number)?.toInt() ?: 0
                    val staggeredAlign = (args?.get("staggeredAlign") as? Boolean) == true
                    val progress = (args?.get("progress") as? Number)?.toDouble() ?: 0.0
                    val durationMs = (args?.get("durationMs") as? Number)?.toInt() ?: 0
                    overlay.update(
                        visible,
                        primary,
                        secondary,
                        playing,
                        locked,
                        sizeLevel,
                        activeSlot,
                        staggeredAlign,
                        progress,
                        durationMs
                    )
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/app_updater"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppVersion" -> {
                    try {
                        val pkgInfo = packageManager.getPackageInfo(packageName, 0)
                        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            pkgInfo.longVersionCode.toInt()
                        } else {
                            @Suppress("DEPRECATION")
                            pkgInfo.versionCode
                        }
                        result.success(
                            mapOf(
                                "versionName" to (pkgInfo.versionName ?: "1.0.0"),
                                "versionCode" to versionCode
                            )
                        )
                    } catch (e: Exception) {
                        result.error("VER_ERR", e.message, null)
                    }
                }
                "installApk" -> {
                    val apkPath = call.arguments as? String
                    if (apkPath.isNullOrBlank()) {
                        result.error("BAD_ARG", "APK 路径为空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = File(apkPath)
                        if (!file.exists()) {
                            result.error("NOT_FOUND", "安装包不存在", null)
                            return@setMethodCallHandler
                        }
                        val uri = FileProvider.getUriForFile(
                            this,
                            "$packageName.fileprovider",
                            file
                        )
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("INSTALL_ERR", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/qr_scanner"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "scanQr" -> {
                    if (pendingQrResult != null) {
                        result.error("BUSY", "扫码器正在运行", null)
                        return@setMethodCallHandler
                    }
                    pendingQrResult = result
                    if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
                        PackageManager.PERMISSION_GRANTED
                    ) {
                        launchQrScanner()
                    } else {
                        ActivityCompat.requestPermissions(
                            this,
                            arrayOf(Manifest.permission.CAMERA),
                            REQ_CAMERA_PERM
                        )
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/pdf_renderer"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getInfo" -> {
                    val path = call.argument<String>("path")?.trim() ?: ""
                    if (path.isEmpty()) {
                        result.error("BAD_ARG", "PDF path is empty", null)
                        return@setMethodCallHandler
                    }
                    pdfExecutor.execute {
                        try {
                            val renderer = openPdfRendererCached(path)
                            val count = renderer.pageCount
                            var firstW = 595.0
                            var firstH = 842.0
                            if (count > 0) {
                                renderer.openPage(0).use { p0 ->
                                    if (p0.width > 0 && p0.height > 0) {
                                        firstW = p0.width.toDouble()
                                        firstH = p0.height.toDouble()
                                    }
                                }
                            }
                            mainHandler.post {
                                result.success(
                                    mapOf(
                                        "pageCount" to count,
                                        "firstWidth" to firstW,
                                        "firstHeight" to firstH
                                    )
                                )
                            }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("PDF_ERR", e.message ?: "Failed to open PDF", null)
                            }
                        }
                    }
                }
                "renderPage" -> {
                    val path = call.argument<String>("path")?.trim() ?: ""
                    val pageIdx = call.argument<Int>("pageIndex") ?: 0
                    val targetW = (call.argument<Int>("width") ?: 1080).coerceIn(180, 2600)
                    if (path.isEmpty() || pageIdx < 0) {
                        result.error("BAD_ARG", "Invalid PDF render arguments", null)
                        return@setMethodCallHandler
                    }
                    pdfExecutor.execute {
                        try {
                            val renderer = openPdfRendererCached(path)
                            if (pageIdx >= renderer.pageCount) {
                                mainHandler.post {
                                    result.error("OUT_OF_RANGE", "PDF page out of range", null)
                                }
                                return@execute
                            }
                            var bytes: ByteArray
                            var outW: Int
                            var outH: Int
                            renderer.openPage(pageIdx).use { page ->
                                val aspect = if (page.width > 0 && page.height > 0) {
                                    page.height.toDouble() / page.width.toDouble()
                                } else {
                                    1.414
                                }
                                outW = targetW
                                outH = (outW * aspect + 0.5).toInt().coerceIn(180, 4200)
                                val bmp = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888)
                                try {
                                    Canvas(bmp).drawColor(Color.WHITE)
                                    page.render(
                                        bmp,
                                        null,
                                        null,
                                        PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY
                                    )
                                    val baos = ByteArrayOutputStream()
                                    bmp.compress(Bitmap.CompressFormat.PNG, 100, baos)
                                    bytes = baos.toByteArray()
                                } finally {
                                    bmp.recycle()
                                }
                            }
                            mainHandler.post {
                                result.success(
                                    mapOf(
                                        "bytes" to bytes,
                                        "width" to outW,
                                        "height" to outH
                                    )
                                )
                            }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("PDF_ERR", e.message ?: "Failed to render PDF page", null)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        val shareCh = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.aio.media.aio/share_drop"
        )
        shareChannel = shareCh
        shareCh.setMethodCallHandler { call, result ->
            when (call.method) {
                "consumePendingShare" -> {
                    shareDartReady = true
                    val payload = pendingSharePayload
                    pendingSharePayload = null
                    result.success(payload)
                }
                "saveImageToGallery" -> {
                    val path = (call.arguments as? String)?.trim() ?: ""
                    if (path.isEmpty()) {
                        result.error("BAD_ARG", "图片路径为空", null)
                        return@setMethodCallHandler
                    }
                    shareExecutor.execute {
                        try {
                            saveImageFileToGallery(File(path))
                            mainHandler.post { result.success(true) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("SAVE_ERR", e.message ?: "保存到相册失败", null)
                            }
                        }
                    }
                }
                "saveImageBytesToGallery" -> {
                    val args = call.arguments as? Map<*, *>
                    val bytes = args?.get("bytes") as? ByteArray
                    val fileName = (args?.get("fileName") as? String)?.trim() ?: ""
                    if (bytes == null || bytes.isEmpty() || fileName.isEmpty()) {
                        result.error("BAD_ARG", "图片数据或文件名为空", null)
                        return@setMethodCallHandler
                    }
                    shareExecutor.execute {
                        try {
                            saveImageBytesToGallery(bytes, fileName)
                            mainHandler.post { result.success(true) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("SAVE_ERR", e.message ?: "保存到相册失败", null)
                            }
                        }
                    }
                }
                "openFileWithSystem" -> {
                    val path = (call.arguments as? String)?.trim() ?: ""
                    if (path.isEmpty()) {
                        result.error("BAD_ARG", "文件路径为空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        openLocalFileWithSystem(File(path))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_ERR", e.message ?: "无法打开文件", null)
                    }
                }
                "shareFileWithSystem" -> {
                    val path = (call.arguments as? String)?.trim() ?: ""
                    if (path.isEmpty()) {
                        result.error("BAD_ARG", "文件路径为空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        shareLocalFileWithSystem(File(path))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SHARE_ERR", e.message ?: "无法分享文件", null)
                    }
                }
                "exportFileToDownloads" -> {
                    val args = call.arguments as? Map<*, *>
                    val srcPath = (args?.get("sourcePath") as? String)?.trim() ?: ""
                    val fileName = (args?.get("fileName") as? String)?.trim() ?: ""
                    val deleteSource = (args?.get("deleteSource") as? Boolean) == true
                    if (srcPath.isEmpty() || fileName.isEmpty()) {
                        result.error("BAD_ARG", "导出源路径或文件名为空", null)
                        return@setMethodCallHandler
                    }
                    shareExecutor.execute {
                        try {
                            val res = exportFileToPublicDownloads(File(srcPath), fileName, deleteSource)
                            mainHandler.post { result.success(res) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("EXPORT_ERR", e.message ?: "导出到下载目录失败", null)
                            }
                        }
                    }
                }
                "shareContentUri" -> {
                    val args = call.arguments as? Map<*, *>
                    val uriStr = (args?.get("uri") as? String)?.trim() ?: ""
                    val mimeType = (args?.get("mimeType") as? String)?.trim().orEmpty().ifEmpty { "*/*" }
                    if (uriStr.isEmpty()) {
                        result.error("BAD_ARG", "分享 URI 为空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val parsed = Uri.parse(uriStr)
                        val sendIntent = Intent(Intent.ACTION_SEND).apply {
                            type = mimeType
                            putExtra(Intent.EXTRA_STREAM, parsed)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        val chooser = Intent.createChooser(sendIntent, "分享导出文件").apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(chooser)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SHARE_ERR", e.message ?: "无法分享文件", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun cleanupOldIncomingShares() {
        shareExecutor.execute {
            val cutoff = System.currentTimeMillis() - 24L * 3600L * 1000L
            for (sub in listOf("incoming_share", "share_open", "aio_export")) {
                val dir = File(cacheDir, sub)
                if (!dir.isDirectory) continue
                dir.listFiles()?.forEach { f ->
                    if (f.lastModified() < cutoff) {
                        try { f.deleteRecursively() } catch (_: Exception) {}
                    }
                }
            }
        }
    }

    private fun handleIncomingShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

        val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
        val uris = mutableListOf<Uri>()
        if (action == Intent.ACTION_SEND) {
            val single = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            if (single != null) uris.add(single)
        } else {
            val multi = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }
            if (multi != null) uris.addAll(multi)
        }

        if (uris.isEmpty() && sharedText.isNullOrEmpty()) return

        // Clear action so Android config changes don't re-trigger the same share
        intent.action = null

        shareExecutor.execute {
            val copiedPaths = mutableListOf<String>()
            val stageDir = File(cacheDir, "incoming_share").apply { mkdirs() }
            val batchTs = System.currentTimeMillis()
            for ((idx, uri) in uris.withIndex()) {
                try {
                    val fileName = resolveSharedDisplayName(uri, idx)
                    val itemDir = File(stageDir, "${batchTs}_$idx").apply { mkdirs() }
                    val dest = File(itemDir, fileName)
                    contentResolver.openInputStream(uri)?.use { input ->
                        dest.outputStream().use { output ->
                            input.copyTo(output, 64 * 1024)
                        }
                    }
                    if (dest.isFile && dest.length() > 0) {
                        copiedPaths.add(dest.absolutePath)
                    }
                } catch (_: Exception) {}
            }

            if (copiedPaths.isEmpty() && sharedText.isNullOrEmpty()) return@execute

            val payload = mapOf<String, Any?>(
                "text" to (if (copiedPaths.isEmpty()) sharedText else null),
                "files" to copiedPaths
            )

            mainHandler.post {
                if (shareDartReady && shareChannel != null) {
                    shareChannel?.invokeMethod("onShareReceived", payload)
                } else {
                    pendingSharePayload = payload
                }
            }
        }
    }

    private fun resolveSharedDisplayName(uri: Uri, idx: Int): String {
        var name: String? = null
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val col = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (col >= 0) name = c.getString(col)
                }
            }
        } catch (_: Exception) {}

        if (name.isNullOrBlank()) {
            name = uri.lastPathSegment?.substringAfterLast('/')
        }
        var safe = (name ?: "shared_${idx + 1}")
            .replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_")
            .trim()
        if (safe.isEmpty() || safe == "." || safe == "..") {
            safe = "shared_${idx + 1}"
        }
        if (!safe.contains('.')) {
            val mime = contentResolver.getType(uri)
            val ext = if (!mime.isNullOrBlank()) {
                MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
            } else null
            if (!ext.isNullOrBlank()) {
                safe = "$safe.$ext"
            }
        }
        return safe
    }

    private fun detectMimeType(file: File): String {
        val ext = file.extension.lowercase()
        if (ext.isNotEmpty()) {
            val fromMap = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!fromMap.isNullOrBlank()) return fromMap
        }
        return when (ext) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "webp" -> "image/webp"
            "avif" -> "image/avif"
            "gif" -> "image/gif"
            "bmp" -> "image/bmp"
            "pdf" -> "application/pdf"
            "epub" -> "application/epub+zip"
            "txt" -> "text/plain"
            "zip", "cbz" -> "application/zip"
            "mp3" -> "audio/mpeg"
            "flac" -> "audio/flac"
            "wav" -> "audio/wav"
            "m4a", "aac" -> "audio/mp4"
            "ogg", "opus" -> "audio/ogg"
            "apk" -> "application/vnd.android.package-archive"
            else -> "application/octet-stream"
        }
    }

    private fun resolveShareableUri(file: File): Uri {
        return try {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        } catch (_: IllegalArgumentException) {
            val stageDir = File(cacheDir, "share_open").apply { mkdirs() }
            val copy = File(stageDir, file.name)
            file.copyTo(copy, overwrite = true)
            FileProvider.getUriForFile(this, "$packageName.fileprovider", copy)
        }
    }

    private fun openLocalFileWithSystem(file: File) {
        if (!file.isFile) throw IllegalStateException("文件不存在")
        val uri = resolveShareableUri(file)
        val mime = detectMimeType(file)
        val viewIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val chooser = Intent.createChooser(viewIntent, "打开方式").apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(chooser)
    }

    private fun shareLocalFileWithSystem(file: File) {
        if (!file.isFile) throw IllegalStateException("文件不存在")
        val uri = resolveShareableUri(file)
        val mime = detectMimeType(file)
        val sendIntent = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(sendIntent, "分享文件").apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(chooser)
    }

    private fun exportFileToPublicDownloads(
        srcFile: File,
        fileName: String,
        deleteSource: Boolean
    ): Map<String, String> {
        if (!srcFile.isFile) throw IllegalStateException("待导出的文件不存在")
        val safeName = fileName
            .replace(Regex("""[\\/:*?"<>|\r\n]+"""), "_")
            .trim()
            .ifEmpty { srcFile.name.ifEmpty { "AiO_export.bin" } }
        val mime = detectMimeType(File(safeName))

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                    put(MediaStore.Downloads.MIME_TYPE, mime)
                    put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/AiO")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: throw IllegalStateException("无法在系统下载目录创建文件")
                try {
                    contentResolver.openOutputStream(uri)?.use { out ->
                        srcFile.inputStream().use { inp -> inp.copyTo(out, 64 * 1024) }
                    } ?: throw IllegalStateException("无法打开系统下载目录输出流")
                    values.clear()
                    values.put(MediaStore.Downloads.IS_PENDING, 0)
                    contentResolver.update(uri, values, null, null)
                } catch (e: Exception) {
                    contentResolver.delete(uri, null, null)
                    throw e
                }
                var resolvedName = safeName
                try {
                    contentResolver.query(
                        uri,
                        arrayOf(MediaStore.Downloads.DISPLAY_NAME),
                        null,
                        null,
                        null
                    )?.use { cursor ->
                        if (cursor.moveToFirst()) {
                            val idx = cursor.getColumnIndex(MediaStore.Downloads.DISPLAY_NAME)
                            if (idx >= 0) {
                                val actual = cursor.getString(idx)
                                if (!actual.isNullOrBlank()) resolvedName = actual
                            }
                        }
                    }
                } catch (_: Exception) {}
                return mapOf(
                    "displayPath" to "Download/AiO/$resolvedName",
                    "contentUri" to uri.toString(),
                    "mimeType" to mime
                )
            } else {
                @Suppress("DEPRECATION")
                val dlDir = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                    "AiO"
                ).apply { mkdirs() }
                var dest = File(dlDir, safeName)
                if (dest.exists()) {
                    val dot = safeName.lastIndexOf('.')
                    val stem = if (dot > 0) safeName.substring(0, dot) else safeName
                    val ext = if (dot > 0) safeName.substring(dot) else ""
                    var idx = 2
                    while (dest.exists() && idx < 10000) {
                        dest = File(dlDir, "$stem ($idx)$ext")
                        idx++
                    }
                }
                srcFile.inputStream().use { inp ->
                    dest.outputStream().use { out -> inp.copyTo(out, 64 * 1024) }
                }
                return mapOf(
                    "displayPath" to "Download/AiO/${dest.name}",
                    "filePath" to dest.absolutePath,
                    "mimeType" to mime
                )
            }
        } finally {
            if (deleteSource) {
                try { srcFile.delete() } catch (_: Exception) {}
            }
        }
    }

    private fun saveImageBytesToGallery(bytes: ByteArray, fileName: String) {
        val safeName = fileName.replace(Regex("""[\\/:*?"<>|\r\n]+"""), "_").trim().ifEmpty { "comic_page.jpg" }
        val mime = detectMimeType(File(safeName)).let { if (it.startsWith("image/")) it else "image/jpeg" }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, safeName)
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/AiO")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("无法写入系统相册")
            try {
                contentResolver.openOutputStream(uri)?.use { out ->
                    out.write(bytes)
                } ?: throw IllegalStateException("无法打开相册输出流")
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            } catch (e: Exception) {
                contentResolver.delete(uri, null, null)
                throw e
            }
        } else {
            @Suppress("DEPRECATION")
            val picsDir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                "AiO"
            ).apply { mkdirs() }
            val dest = File(picsDir, safeName)
            dest.writeBytes(bytes)
            MediaScannerConnection.scanFile(
                applicationContext,
                arrayOf(dest.absolutePath),
                arrayOf(mime),
                null
            )
        }
    }

    private fun saveImageFileToGallery(file: File) {
        if (!file.isFile) throw IllegalStateException("图片文件不存在")
        val mime = detectMimeType(file).let { if (it.startsWith("image/")) it else "image/jpeg" }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, file.name)
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/AiO")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("无法写入系统相册")
            try {
                contentResolver.openOutputStream(uri)?.use { out ->
                    file.inputStream().use { inp -> inp.copyTo(out, 64 * 1024) }
                } ?: throw IllegalStateException("无法打开相册输出流")
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            } catch (e: Exception) {
                contentResolver.delete(uri, null, null)
                throw e
            }
        } else {
            @Suppress("DEPRECATION")
            val picsDir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                "AiO"
            ).apply { mkdirs() }
            val dest = File(picsDir, file.name)
            file.copyTo(dest, overwrite = true)
            MediaScannerConnection.scanFile(
                applicationContext,
                arrayOf(dest.absolutePath),
                arrayOf(mime),
                null
            )
        }
    }

    private fun openPdfRendererCached(path: String): PdfRenderer {
        val file = File(path)
        if (!file.isFile) {
            throw IllegalStateException("PDF file not found: $path")
        }
        val mtime = file.lastModified()
        val existing = cachedPdfRenderer
        if (existing != null && cachedPdfPath == path && cachedPdfMtime == mtime) {
            return existing
        }
        closePdfRendererCached()
        val pfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        val renderer = PdfRenderer(pfd)
        cachedPdfPath = path
        cachedPdfMtime = mtime
        cachedPdfPfd = pfd
        cachedPdfRenderer = renderer
        return renderer
    }

    private fun closePdfRendererCached() {
        try {
            cachedPdfRenderer?.close()
        } catch (_: Exception) {}
        try {
            cachedPdfPfd?.close()
        } catch (_: Exception) {}
        cachedPdfRenderer = null
        cachedPdfPfd = null
        cachedPdfPath = null
        cachedPdfMtime = 0L
    }

    private fun registerNetworkWatcher() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N || networkCallback != null) return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            private fun computeNetworkSignature(caps: NetworkCapabilities?): String {
                val activeWifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
                val activeCell = caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true
                val activeVpn = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
                @Suppress("DEPRECATION")
                val physWifi = cm.allNetworks.any { net ->
                    val c = cm.getNetworkCapabilities(net)
                    c != null && !c.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
                        c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                        c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                }
                @Suppress("DEPRECATION")
                val physCell = cm.allNetworks.any { net ->
                    val c = cm.getNetworkCapabilities(net)
                    c != null && !c.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
                        c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
                        c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                }
                return "$activeWifi:$activeCell:$activeVpn:$physWifi:$physCell"
            }

            private fun notifyFlutter(force: Boolean = false, signature: String? = null) {
                if (!force && signature != null && signature == lastNetSignature) return
                if (signature != null) lastNetSignature = signature
                val now = System.currentTimeMillis()
                if (!force && now - lastNetNotifyMs < 900) return
                lastNetNotifyMs = now
                mainHandler.post {
                    try {
                        networkChannel?.invokeMethod("networkChanged", null)
                    } catch (_: Exception) {}
                }
            }

            override fun onAvailable(network: Network) {
                val caps = cm.getNetworkCapabilities(network)
                notifyFlutter(force = true, signature = computeNetworkSignature(caps))
            }

            override fun onLost(network: Network) {
                lastNetSignature = null
                notifyFlutter(force = true)
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                val sig = computeNetworkSignature(caps)
                if (sig != lastNetSignature) {
                    notifyFlutter(force = false, signature = sig)
                }
            }
        }
        try {
            cm.registerDefaultNetworkCallback(cb)
            networkCallback = cb
        } catch (_: Exception) {}
    }

    private fun getOrCreateVaultSessionKey(): SecretKey? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        return try {
            val ks = KeyStore.getInstance("AndroidKeyStore")
            ks.load(null)
            val existing = ks.getKey(VAULT_KS_ALIAS, null) as? SecretKey
            if (existing != null) return existing
            val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            val spec = KeyGenParameterSpec.Builder(
                VAULT_KS_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build()
            keyGen.init(spec)
            keyGen.generateKey()
        } catch (_: Exception) {
            null
        }
    }

    private fun sealVaultSessionBytes(plain: ByteArray): ByteArray? {
        for (attempt in 0..1) {
            val key = getOrCreateVaultSessionKey() ?: return null
            try {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, key)
                val iv = cipher.iv ?: return null
                if (iv.size != 12) return null
                val ct = cipher.doFinal(plain)
                val out = ByteArray(iv.size + ct.size)
                System.arraycopy(iv, 0, out, 0, iv.size)
                System.arraycopy(ct, 0, out, iv.size, ct.size)
                return out
            } catch (_: Exception) {
                if (attempt == 0) {
                    clearVaultSessionKey()
                }
            }
        }
        return null
    }

    private fun unsealVaultSessionBytes(blob: ByteArray): ByteArray? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M || blob.size <= 12) return null
        return try {
            val ks = KeyStore.getInstance("AndroidKeyStore")
            ks.load(null)
            val key = ks.getKey(VAULT_KS_ALIAS, null) as? SecretKey ?: return null
            val iv = blob.copyOfRange(0, 12)
            val ct = blob.copyOfRange(12, blob.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
            cipher.doFinal(ct)
        } catch (_: Exception) {
            null
        }
    }

    private fun clearVaultSessionKey() {
        try {
            val ks = KeyStore.getInstance("AndroidKeyStore")
            ks.load(null)
            if (ks.containsAlias(VAULT_KS_ALIAS)) {
                ks.deleteEntry(VAULT_KS_ALIAS)
            }
        } catch (_: Exception) {}
    }

    private fun maybeRequestNotificationPermissionOnce() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (prefs.getBoolean(KEY_ASKED_NOTIF_PERM, false)) return
        prefs.edit().putBoolean(KEY_ASKED_NOTIF_PERM, true).apply()
        try {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQ_NOTIF_PERM
            )
        } catch (_: Exception) {}
    }

    private fun applySyncKeepAlive(
        enabled: Boolean,
        title: String,
        text: String,
        transferring: Boolean
    ) {
        wantSyncKeepAlive = enabled
        lastKeepAliveTitle = title
        lastKeepAliveText = text
        lastKeepAliveTransferring = transferring

        if (!enabled) {
            try {
                stopService(Intent(this, SyncKeepAliveService::class.java))
            } catch (_: Exception) {}
            return
        }

        maybeRequestNotificationPermissionOnce()

        val intent = Intent(this, SyncKeepAliveService::class.java).apply {
            action = SyncKeepAliveService.ACTION_UPDATE
            putExtra(SyncKeepAliveService.EXTRA_TITLE, title)
            putExtra(SyncKeepAliveService.EXTRA_TEXT, text)
            putExtra(SyncKeepAliveService.EXTRA_TRANSFERRING, transferring)
        }
        try {
            if (SyncKeepAliveService.isRunning) {
                startService(intent)
            } else {
                ContextCompat.startForegroundService(this, intent)
            }
        } catch (_: Exception) {
            // Android 12+ may defer FGS starts if invoked while already backgrounded;
            // onResume() automatically retries as soon as AiO returns to foreground.
        }
    }

    override fun onResume() {
        super.onResume()
        val granted = floatingLyrics?.hasPermission() == true
        lyricsChannel?.invokeMethod("onPermissionChanged", granted)
        if (wantSyncKeepAlive && !SyncKeepAliveService.isRunning) {
            applySyncKeepAlive(
                true,
                lastKeepAliveTitle,
                lastKeepAliveText,
                lastKeepAliveTransferring
            )
        }
    }

    override fun onDestroy() {
        SyncKeepAliveService.onSystemWake = null
        if (isFinishing) {
            floatingLyrics?.destroy()
            try {
                stopService(Intent(this, SyncKeepAliveService::class.java))
            } catch (_: Exception) {}
        }
        floatingLyrics = null
        lyricsChannel = null
        shareChannel = null
        networkCallback?.let { cb ->
            try {
                val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                cm?.unregisterNetworkCallback(cb)
            } catch (_: Exception) {}
        }
        networkCallback = null
        pdfExecutor.execute { closePdfRendererCached() }
        pdfExecutor.shutdown()
        shareExecutor.shutdown()
        super.onDestroy()
    }

    private fun launchQrScanner() {
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(Intent(this, QrScanActivity::class.java), REQ_SCAN_QR)
        } catch (e: Exception) {
            pendingQrResult?.error("SCAN_ERR", e.message, null)
            pendingQrResult = null
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_CAMERA_PERM) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                launchQrScanner()
            } else {
                pendingQrResult?.error("PERM_DENIED", "未授予相机权限", null)
                pendingQrResult = null
            }
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_SCAN_QR) {
            val cb = pendingQrResult
            pendingQrResult = null
            if (resultCode == Activity.RESULT_OK) {
                cb?.success(data?.getStringExtra("qr"))
            } else {
                cb?.success(null)
            }
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (interceptVolumeKeys) {
            when (keyCode) {
                KeyEvent.KEYCODE_VOLUME_UP -> {
                    volumeChannel?.invokeMethod("volumeKey", "up")
                    return true
                }
                KeyEvent.KEYCODE_VOLUME_DOWN -> {
                    volumeChannel?.invokeMethod("volumeKey", "down")
                    return true
                }
            }
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent?): Boolean {
        if (interceptVolumeKeys &&
            (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN)
        ) {
            return true
        }
        return super.onKeyUp(keyCode, event)
    }
}
