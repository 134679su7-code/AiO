package com.aio.media.aio

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Pure native Android WindowManager overlay for background floating lyrics.
 * - Zero third-party dependencies, ~10KB footprint.
 * - Crisp stroked bilingual text legible over both light & dark apps.
 * - Drag-to-move with saved Y position, tap to reveal mini controls (auto-hides in 3.5s),
 *   and true click-through lock mode (FLAG_NOT_TOUCHABLE).
 */
class FloatingLyricsOverlay(
    appContext: Context,
    private val onAction: (String) -> Unit
) {
    companion object {
        @Volatile
        private var currentOverlay: FloatingLyricsOverlay? = null
    }

    init {
        currentOverlay?.destroy()
        currentOverlay = this
    }

    private val ctx = appContext.applicationContext
    private val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val handler = Handler(Looper.getMainLooper())
    private val prefs = ctx.getSharedPreferences("aio_floating_lyrics", Context.MODE_PRIVATE)

    private var rootView: LinearLayout? = null
    private var toolbarView: LinearLayout? = null
    private var primaryView: OutlinedTextView? = null
    private var secondaryView: OutlinedTextView? = null
    private var playPauseBtn: TextView? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    private var isAdded = false
    private var controlsVisible = false
    private var isLocked = false
    private var isPlaying = false
    private var sizeLevel = 1

    private val autoHideRunnable = Runnable {
        setControlsVisible(false)
    }

    fun hasPermission(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(ctx)
    }

    fun update(
        visible: Boolean,
        primary: String,
        secondary: String,
        playing: Boolean,
        locked: Boolean,
        sizeLevel: Int
    ) {
        handler.post {
            val clampedSize = sizeLevel.coerceIn(0, 2)
            this.isPlaying = playing
            this.isLocked = locked
            this.sizeLevel = clampedSize

            if (!visible || !hasPermission()) {
                hideInternal()
                return@post
            }

            ensureView()
            primaryView?.text = primary
            primaryView?.setTextSize(
                TypedValue.COMPLEX_UNIT_SP,
                when (clampedSize) {
                    0 -> 17f
                    2 -> 24f
                    else -> 20.5f
                }
            )
            if (secondary.isNotBlank()) {
                secondaryView?.text = secondary
                secondaryView?.setTextSize(
                    TypedValue.COMPLEX_UNIT_SP,
                    when (clampedSize) {
                        0 -> 12f
                        2 -> 16f
                        else -> 14f
                    }
                )
                secondaryView?.visibility = View.VISIBLE
            } else {
                secondaryView?.visibility = View.GONE
            }
            playPauseBtn?.text = if (playing) "⏸" else "▶"

            applyLockFlags(locked)
            if (!isAdded) {
                try {
                    wm.addView(rootView, layoutParams)
                    isAdded = true
                } catch (_: Exception) {
                    isAdded = false
                }
            } else {
                try {
                    wm.updateViewLayout(rootView, layoutParams)
                } catch (_: Exception) {}
            }
        }
    }

    fun resetPosition() {
        handler.post {
            prefs.edit().remove("pos_y").apply()
            val lp = layoutParams ?: return@post
            lp.y = defaultY()
            if (isAdded && rootView != null) {
                try {
                    wm.updateViewLayout(rootView, lp)
                } catch (_: Exception) {}
            }
        }
    }

    fun destroy() {
        handler.post { hideInternal() }
    }

    private fun hideInternal() {
        handler.removeCallbacks(autoHideRunnable)
        controlsVisible = false
        if (isAdded && rootView != null) {
            try {
                wm.removeViewImmediate(rootView)
            } catch (_: Exception) {}
        }
        isAdded = false
    }

    private fun dp(v: Float): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            v,
            ctx.resources.displayMetrics
        ).roundToInt()
    }

    private fun defaultY(): Int {
        val screenH = ctx.resources.displayMetrics.heightPixels
        return (screenH * 0.14f).roundToInt()
    }

    private fun ensureView() {
        if (rootView != null && layoutParams != null) return

        val container = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(14f), dp(8f), dp(14f), dp(10f))
            setBackgroundColor(Color.TRANSPARENT)
        }

        val bar = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            visibility = View.GONE
            setPadding(dp(4f), 0, dp(4f), dp(6f))
        }

        fun makeBtn(symbol: String, action: String): TextView {
            return TextView(ctx).apply {
                text = symbol
                setTextColor(Color.WHITE)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                gravity = Gravity.CENTER
                val sz = dp(34f)
                layoutParams = LinearLayout.LayoutParams(sz, sz).apply {
                    setMargins(dp(4f), 0, dp(4f), 0)
                }
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(Color.argb(46, 255, 255, 255))
                }
                setOnClickListener {
                    scheduleAutoHide()
                    onAction(action)
                }
            }
        }

        bar.addView(makeBtn("⏮", "prev"))
        val pp = makeBtn(if (isPlaying) "⏸" else "▶", "toggle")
        playPauseBtn = pp
        bar.addView(pp)
        bar.addView(makeBtn("⏭", "next"))
        bar.addView(makeBtn("🔒", "lock"))
        bar.addView(makeBtn("✕", "close"))
        container.addView(bar)

        val prim = OutlinedTextView(ctx).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            outlineColor = Color.argb(225, 10, 12, 16)
            outlineWidthPx = dp(3.2f).toFloat()
        }
        container.addView(
            prim,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val sec = OutlinedTextView(ctx).apply {
            setTextColor(Color.rgb(136, 204, 255))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = Typeface.create("sans-serif", Typeface.NORMAL)
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            outlineColor = Color.argb(215, 10, 12, 16)
            outlineWidthPx = dp(2.6f).toFloat()
            visibility = View.GONE
            setPadding(0, dp(3f), 0, 0)
        }
        container.addView(
            sec,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        val savedY = prefs.getInt("pos_y", defaultY())
        val screenW = ctx.resources.displayMetrics.widthPixels
        val maxOverlayW = minOf(screenW - dp(24f), dp(640f))

        val lp = WindowManager.LayoutParams(
            maxOverlayW,
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            x = 0
            y = savedY
        }

        var downRawY = 0f
        var startY = 0
        var moved = false
        val slop = dp(8f).toFloat()

        container.setOnTouchListener { _, ev ->
            if (isLocked) return@setOnTouchListener false
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downRawY = ev.rawY
                    startY = lp.y
                    moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dy = ev.rawY - downRawY
                    if (!moved && abs(dy) > slop) {
                        moved = true
                    }
                    if (moved) {
                        val screenH = ctx.resources.displayMetrics.heightPixels
                        val nextY = (startY + dy.roundToInt())
                            .coerceIn(dp(24f), (screenH - dp(96f)).coerceAtLeast(dp(48f)))
                        lp.y = nextY
                        try {
                            wm.updateViewLayout(container, lp)
                        } catch (_: Exception) {}
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (moved) {
                        prefs.edit().putInt("pos_y", lp.y).apply()
                    } else {
                        setControlsVisible(!controlsVisible)
                    }
                    true
                }
                else -> false
            }
        }

        rootView = container
        toolbarView = bar
        primaryView = prim
        secondaryView = sec
        layoutParams = lp
    }

    private fun setControlsVisible(show: Boolean) {
        controlsVisible = show && !isLocked
        handler.removeCallbacks(autoHideRunnable)
        toolbarView?.visibility = if (controlsVisible) View.VISIBLE else View.GONE
        if (controlsVisible) {
            rootView?.background = GradientDrawable().apply {
                cornerRadius = dp(16f).toFloat()
                setColor(Color.argb(192, 16, 18, 24))
                setStroke(dp(1f), Color.argb(56, 255, 255, 255))
            }
            scheduleAutoHide()
        } else {
            rootView?.setBackgroundColor(Color.TRANSPARENT)
        }
    }

    private fun scheduleAutoHide() {
        handler.removeCallbacks(autoHideRunnable)
        handler.postDelayed(autoHideRunnable, 3500L)
    }

    private fun applyLockFlags(locked: Boolean) {
        val lp = layoutParams ?: return
        val baseFlags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
        lp.flags = if (locked) {
            baseFlags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        } else {
            baseFlags
        }
        if (locked && controlsVisible) {
            setControlsVisible(false)
        }
    }

    /** TextView with crisp outer stroke pass for high contrast on any app background. */
    private class OutlinedTextView(context: Context) : TextView(context) {
        var outlineColor: Int = Color.BLACK
        var outlineWidthPx: Float = 6f

        override fun onDraw(canvas: Canvas) {
            val savedColor = currentTextColor
            val p = paint
            p.style = Paint.Style.STROKE
            p.strokeJoin = Paint.Join.ROUND
            p.strokeWidth = outlineWidthPx
            setTextColor(outlineColor)
            super.onDraw(canvas)

            p.style = Paint.Style.FILL
            setTextColor(savedColor)
            super.onDraw(canvas)
        }
    }
}
