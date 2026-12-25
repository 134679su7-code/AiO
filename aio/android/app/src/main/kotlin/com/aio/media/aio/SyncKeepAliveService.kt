package com.aio.media.aio

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat

/**
 * Lightweight Android Foreground Service (`dataSync`) that prevents modern Android
 * App Freezer / background restrictions from freezing AiO's WebSocket & P2P sync engine
 * while the app is in the background.
 *
 * - Uses an `IMPORTANCE_MIN` silent ongoing notification (zero sound/vibration, collapsed).
 * - Acquires `PARTIAL_WAKE_LOCK` + `WifiLock` ONLY while an active file transfer is running,
 *   releasing them immediately once idle for minimal battery footprint.
 * - Listens for screen-on / Doze-exit events to heal dropped connections immediately in the
 *   background without disrupting already-healthy sockets.
 */
class SyncKeepAliveService : Service() {
    companion object {
        const val CHANNEL_ID = "aio_sync_keepalive"
        const val NOTIF_ID = 49102
        const val ACTION_UPDATE = "com.aio.media.aio.action.SYNC_KEEPALIVE_UPDATE"
        const val ACTION_STOP = "com.aio.media.aio.action.SYNC_KEEPALIVE_STOP"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_TRANSFERRING = "transferring"

        private const val WAKELOCK_TIMEOUT_MS = 15L * 60L * 1000L // 15 min safety ceiling

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        var onSystemWake: (() -> Unit)? = null
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var wakeReceiver: BroadcastReceiver? = null
    private var lastWakeSignalMs: Long = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
        registerWakeReceiver()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopCleanly()
            return START_NOT_STICKY
        }

        val title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() } ?: "AiO"
        val text = intent?.getStringExtra(EXTRA_TEXT)?.takeIf { it.isNotBlank() } ?: "云同步已连接"
        val transferring = intent?.getBooleanExtra(EXTRA_TRANSFERRING, false) == true

        val notification = buildNotification(title, text)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIF_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(NOTIF_ID, notification)
            }
            isRunning = true
        } catch (_: Exception) {
            stopCleanly()
            return START_NOT_STICKY
        }

        updatePowerLocks(transferring)
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        stopCleanly()
        super.onTaskRemoved(rootIntent)
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ dataSync FGS runtime limit safety guard: stop gracefully instead of crashing.
        stopCleanly()
    }

    override fun onDestroy() {
        isRunning = false
        releasePowerLocks()
        unregisterWakeReceiver()
        super.onDestroy()
    }

    private fun stopCleanly() {
        isRunning = false
        releasePowerLocks()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {}
        stopSelf()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "云端同步保活",
            NotificationManager.IMPORTANCE_MIN
        ).apply {
            description = "后台保持云端同步与跨端互传在线（静默无打扰）"
            setShowBadge(false)
            enableVibration(false)
            enableLights(false)
            setSound(null, null)
            lockscreenVisibility = Notification.VISIBILITY_SECRET
        }
        nm.createNotificationChannel(channel)
    }

    private fun buildNotification(title: String, text: String): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val contentPi = PendingIntent.getActivity(this, 0, launchIntent, piFlags)

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_aio_sync_notif)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_SECRET)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(contentPi)
            .build()
    }

    private fun updatePowerLocks(transferring: Boolean) {
        if (!transferring) {
            releasePowerLocks()
            return
        }
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm != null) {
                val wl = wakeLock ?: pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "AiO:SyncTransferWakeLock"
                ).apply {
                    setReferenceCounted(false)
                    wakeLock = this
                }
                wl.acquire(WAKELOCK_TIMEOUT_MS)
            }
        } catch (_: Exception) {}

        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            if (wm != null) {
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                val lock = wifiLock ?: wm.createWifiLock(mode, "AiO:SyncTransferWifiLock").apply {
                    setReferenceCounted(false)
                    wifiLock = this
                }
                if (!lock.isHeld) {
                    lock.acquire()
                }
            }
        } catch (_: Exception) {}
    }

    private fun releasePowerLocks() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {}
        try {
            wifiLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {}
    }

    private fun registerWakeReceiver() {
        if (wakeReceiver != null) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
            }
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val action = intent?.action ?: return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
                    action == PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED
                ) {
                    val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                    if (pm?.isDeviceIdleMode == true) return
                }
                val now = SystemClock.elapsedRealtime()
                if (now - lastWakeSignalMs < 3000L) return
                lastWakeSignalMs = now
                onSystemWake?.invoke()
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(receiver, filter)
            }
            wakeReceiver = receiver
        } catch (_: Exception) {}
    }

    private fun unregisterWakeReceiver() {
        val receiver = wakeReceiver ?: return
        wakeReceiver = null
        try {
            unregisterReceiver(receiver)
        } catch (_: Exception) {}
    }
}
