package com.aio.media.aio

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.Settings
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
import java.util.concurrent.Executors

class MainActivity : AudioServiceActivity() {
    companion object {
        private const val REQ_CAMERA_PERM = 9401
        private const val REQ_SCAN_QR = 9402
    }

    private var volumeChannel: MethodChannel? = null
    private var networkChannel: MethodChannel? = null
    private var lyricsChannel: MethodChannel? = null
    private var floatingLyrics: FloatingLyricsOverlay? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastNetNotifyMs: Long = 0
    private var lastNetSignature: String? = null
    private var interceptVolumeKeys: Boolean = false
    private var pendingQrResult: MethodChannel.Result? = null
    private val pdfExecutor = Executors.newSingleThreadExecutor()
    private var cachedPdfPath: String? = null
    private var cachedPdfMtime: Long = 0L
    private var cachedPdfPfd: ParcelFileDescriptor? = null
    private var cachedPdfRenderer: PdfRenderer? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applyEdgeToEdge(isDark = isSystemNightMode(), bgColor = null)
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
                        val isWifiOrUnmetered = caps != null && (
                            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
                                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                            )
                        // Android VPN over home Wi-Fi often flags activeNetwork as metered; check underlying Wi-Fi too
                        val anyUnmeteredWifi = if (cm != null && caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                            @Suppress("DEPRECATION")
                            cm.allNetworks.any { net ->
                                val c = cm.getNetworkCapabilities(net)
                                c != null && c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                                    c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                            }
                        } else {
                            false
                        }
                        result.success(!isWifiOrUnmetered && !anyUnmeteredWifi && cm?.isActiveNetworkMetered == true)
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
                    else -> result.notImplemented()
                }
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
                val sig = caps?.let {
                    "${it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)}:${it.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)}:${it.hasTransport(NetworkCapabilities.TRANSPORT_VPN)}"
                }
                notifyFlutter(force = true, signature = sig)
            }

            override fun onLost(network: Network) {
                lastNetSignature = null
                notifyFlutter(force = true)
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                val sig =
                    "${caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)}:${caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)}:${caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)}"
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

    override fun onResume() {
        super.onResume()
        val granted = floatingLyrics?.hasPermission() == true
        lyricsChannel?.invokeMethod("onPermissionChanged", granted)
    }

    override fun onDestroy() {
        if (isFinishing) {
            floatingLyrics?.destroy()
        }
        floatingLyrics = null
        lyricsChannel = null
        networkCallback?.let { cb ->
            try {
                val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                cm?.unregisterNetworkCallback(cb)
            } catch (_: Exception) {}
        }
        networkCallback = null
        pdfExecutor.execute { closePdfRendererCached() }
        pdfExecutor.shutdown()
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
