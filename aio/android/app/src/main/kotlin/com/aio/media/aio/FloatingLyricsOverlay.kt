package com.aio.media.aio

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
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
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Pure native Android WindowManager overlay for background floating lyrics.
 * - Identical custom-drawn monochrome vector toolbar icons as Windows Desktop Lyrics.
 * - Pixel-exact left-to-right karaoke character sweep (including wrapped multi-line support!).
 * - Dual-line bilingual & classic staggered alternating monolingual layout.
 * - Drag-to-move with saved Y position, tap to reveal controls (3.5s auto-hide),
 *   and true click-through lock mode (FLAG_NOT_TOUCHABLE).
 */
class FloatingLyricsOverlay(
    appContext: Context,
    private val onAction: (String) -> Unit
) {
    companion object {
        @Volatile
        private var currentOverlay: FloatingLyricsOverlay? = null
        private const val KARAOKE_FRAME_MS = 33L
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
    private var topLineView: KaraokeOutlinedTextView? = null
    private var bottomLineView: KaraokeOutlinedTextView? = null
    private var playPauseIcon: VectorToolbarIconView? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    private var isAdded = false
    private var controlsVisible = false
    private var isLocked = false
    private var isPlaying = false
    private var sizeLevel = 1
    private var activeSlot = 0
    private var staggeredAlign = false

    // Native smooth karaoke sweep state
    private var baseProgress = 0.0
    private var durationMs = 0
    private var anchorUptimeMs = 0L
    private var sweepRunning = false

    private val autoHideRunnable = Runnable {
        setControlsVisible(false)
    }

    private val karaokeTickRunnable = object : Runnable {
        override fun run() {
            if (!isAdded || !isPlaying || durationMs <= 0) {
                sweepRunning = false
                return
            }
            val p = currentKaraokeProgress()
            applySweepProgress(p)
            if (p < 0.999f) {
                handler.postDelayed(this, KARAOKE_FRAME_MS)
            } else {
                sweepRunning = false
            }
        }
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
        sizeLevel: Int,
        activeSlot: Int,
        staggeredAlign: Boolean,
        progress: Double,
        durationMs: Int
    ) {
        handler.post {
            val clampedSize = sizeLevel.coerceIn(0, 2)
            this.isPlaying = playing
            this.isLocked = locked
            this.sizeLevel = clampedSize
            this.activeSlot = activeSlot.coerceIn(0, 2)
            this.staggeredAlign = staggeredAlign
            this.baseProgress = progress.coerceIn(0.0, 1.0)
            this.durationMs = max(0, durationMs)
            this.anchorUptimeMs = SystemClock.uptimeMillis()

            if (!visible || !hasPermission()) {
                hideInternal()
                return@post
            }

            ensureView()

            val activeSp = when (clampedSize) {
                0 -> 17.5f
                2 -> 24f
                else -> 20.5f
            }
            val previewSp = activeSp * 0.82f
            val transSp = when (clampedSize) {
                0 -> 12.5f
                2 -> 16.5f
                else -> 14.5f
            }

            val activeBaseColor = Color.rgb(250, 252, 255)
            val activeHiColor = Color.rgb(74, 188, 255)
            val previewColor = Color.argb(218, 218, 224, 236)
            val transBaseColor = Color.argb(236, 216, 234, 250)
            val transHiColor = Color.rgb(112, 208, 255)

            val hasBottom = secondary.isNotBlank()
            val topView = topLineView
            val botView = bottomLineView

            if (staggeredAlign && hasBottom) {
                val topActive = (this.activeSlot == 0)
                topView?.apply {
                    text = primary
                    gravity = Gravity.START or Gravity.CENTER_VERTICAL
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, if (topActive) activeSp else previewSp)
                    typeface = Typeface.create(
                        if (topActive) "sans-serif-medium" else "sans-serif",
                        if (topActive) Typeface.BOLD else Typeface.NORMAL
                    )
                    baseFillColor = if (topActive) activeBaseColor else previewColor
                    highlightFillColor = activeHiColor
                    outlineWidthPx = dp(if (topActive) 3.2f else 2.5f).toFloat()
                }
                botView?.apply {
                    text = secondary
                    visibility = View.VISIBLE
                    gravity = Gravity.END or Gravity.CENTER_VERTICAL
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, if (!topActive) activeSp else previewSp)
                    typeface = Typeface.create(
                        if (!topActive) "sans-serif-medium" else "sans-serif",
                        if (!topActive) Typeface.BOLD else Typeface.NORMAL
                    )
                    baseFillColor = if (!topActive) activeBaseColor else previewColor
                    highlightFillColor = activeHiColor
                    outlineWidthPx = dp(if (!topActive) 3.2f else 2.5f).toFloat()
                }
            } else {
                topView?.apply {
                    text = primary
                    gravity = Gravity.CENTER
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, activeSp)
                    typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                    baseFillColor = activeBaseColor
                    highlightFillColor = activeHiColor
                    outlineWidthPx = dp(3.2f).toFloat()
                }
                if (hasBottom) {
                    botView?.apply {
                        text = secondary
                        visibility = View.VISIBLE
                        gravity = Gravity.CENTER
                        setTextSize(TypedValue.COMPLEX_UNIT_SP, transSp)
                        typeface = Typeface.create("sans-serif", Typeface.NORMAL)
                        baseFillColor = transBaseColor
                        highlightFillColor = transHiColor
                        outlineWidthPx = dp(2.6f).toFloat()
                    }
                } else {
                    botView?.visibility = View.GONE
                }
            }

            playPauseIcon?.setPlaying(playing)
            applySweepProgress(currentKaraokeProgress())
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

            syncKaraokeLoop()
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

    private fun currentKaraokeProgress(): Float {
        if (durationMs <= 0) return 0f
        if (!isPlaying) return baseProgress.toFloat().coerceIn(0f, 1f)
        val elapsed = (SystemClock.uptimeMillis() - anchorUptimeMs).coerceAtLeast(0L)
        return (baseProgress + elapsed.toDouble() / durationMs.toDouble())
            .toFloat()
            .coerceIn(0f, 1f)
    }

    private fun applySweepProgress(p: Float) {
        val hasBottom = bottomLineView?.visibility == View.VISIBLE
        if (staggeredAlign && hasBottom) {
            val topActive = (activeSlot == 0)
            topLineView?.setSweepProgress(if (topActive) p else 0f)
            bottomLineView?.setSweepProgress(if (!topActive) p else 0f)
        } else if (hasBottom && activeSlot == 2) {
            topLineView?.setSweepProgress(p)
            bottomLineView?.setSweepProgress(p)
        } else {
            topLineView?.setSweepProgress(p)
            bottomLineView?.setSweepProgress(0f)
        }
    }

    private fun syncKaraokeLoop() {
        val shouldRun =
            isAdded && isPlaying && durationMs > 0 && currentKaraokeProgress() < 0.999f
        if (shouldRun && !sweepRunning) {
            sweepRunning = true
            handler.removeCallbacks(karaokeTickRunnable)
            handler.postDelayed(karaokeTickRunnable, KARAOKE_FRAME_MS)
        } else if (!shouldRun && sweepRunning) {
            sweepRunning = false
            handler.removeCallbacks(karaokeTickRunnable)
        }
    }

    private fun hideInternal() {
        handler.removeCallbacks(autoHideRunnable)
        handler.removeCallbacks(karaokeTickRunnable)
        sweepRunning = false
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
            setPadding(dp(16f), dp(8f), dp(16f), dp(10f))
            setBackgroundColor(Color.TRANSPARENT)
        }

        val bar = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            visibility = View.GONE
            setPadding(dp(4f), 0, dp(4f), dp(6f))
        }

        fun makeBtn(kind: Int, action: String): VectorToolbarIconView {
            return VectorToolbarIconView(ctx, kind).apply {
                val sz = dp(34f)
                layoutParams = LinearLayout.LayoutParams(sz, sz).apply {
                    setMargins(dp(5f), 0, dp(5f), 0)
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

        bar.addView(makeBtn(VectorToolbarIconView.KIND_PREV, "prev"))
        val pp = makeBtn(VectorToolbarIconView.KIND_TOGGLE, "toggle").apply {
            setPlaying(isPlaying)
        }
        playPauseIcon = pp
        bar.addView(pp)
        bar.addView(makeBtn(VectorToolbarIconView.KIND_NEXT, "next"))
        bar.addView(makeBtn(VectorToolbarIconView.KIND_LOCK, "lock"))
        bar.addView(makeBtn(VectorToolbarIconView.KIND_CLOSE, "close"))
        container.addView(bar)

        val top = KaraokeOutlinedTextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            outlineColor = Color.argb(225, 10, 12, 16)
            outlineWidthPx = dp(3.2f).toFloat()
        }
        container.addView(
            top,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val bot = KaraokeOutlinedTextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14.5f)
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
            bot,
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
        topLineView = top
        bottomLineView = bot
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

    /**
     * Custom-drawn monochrome vector icons identical to Windows desktop_lyrics_window.cpp
     * so Windows, Android Phone, and Android Tablet share 100% consistent UI geometry.
     */
    private class VectorToolbarIconView(
        context: Context,
        private val kind: Int
    ) : View(context) {
        companion object {
            const val KIND_PREV = 0
            const val KIND_TOGGLE = 1
            const val KIND_NEXT = 2
            const val KIND_LOCK = 3
            const val KIND_CLOSE = 4
        }

        private var playing = false
        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = Color.argb(236, 244, 246, 252)
        }
        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = Color.argb(236, 244, 246, 252)
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        private val triPath = Path()
        private val rectF = RectF()

        fun setPlaying(isPlaying: Boolean) {
            if (playing != isPlaying) {
                playing = isPlaying
                invalidate()
            }
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val cx = width * 0.5f
            val cy = height * 0.5f
            val s = minOf(width, height) * 0.25f
            strokePaint.strokeWidth = max(2.2f, s * 0.24f)

            when (kind) {
                KIND_PREV -> {
                    canvas.drawRect(
                        cx - s * 0.85f,
                        cy - s * 0.72f,
                        cx - s * 0.59f,
                        cy + s * 0.72f,
                        fillPaint
                    )
                    triPath.reset()
                    triPath.moveTo(cx - s * 0.48f, cy)
                    triPath.lineTo(cx + s * 0.78f, cy - s * 0.75f)
                    triPath.lineTo(cx + s * 0.78f, cy + s * 0.75f)
                    triPath.close()
                    canvas.drawPath(triPath, fillPaint)
                }
                KIND_TOGGLE -> {
                    if (playing) {
                        canvas.drawRect(
                            cx - s * 0.62f,
                            cy - s * 0.75f,
                            cx - s * 0.22f,
                            cy + s * 0.75f,
                            fillPaint
                        )
                        canvas.drawRect(
                            cx + s * 0.22f,
                            cy - s * 0.75f,
                            cx + s * 0.62f,
                            cy + s * 0.75f,
                            fillPaint
                        )
                    } else {
                        triPath.reset()
                        triPath.moveTo(cx - s * 0.55f, cy - s * 0.82f)
                        triPath.lineTo(cx + s * 0.85f, cy)
                        triPath.lineTo(cx - s * 0.55f, cy + s * 0.82f)
                        triPath.close()
                        canvas.drawPath(triPath, fillPaint)
                    }
                }
                KIND_NEXT -> {
                    triPath.reset()
                    triPath.moveTo(cx + s * 0.48f, cy)
                    triPath.lineTo(cx - s * 0.78f, cy - s * 0.75f)
                    triPath.lineTo(cx - s * 0.78f, cy + s * 0.75f)
                    triPath.close()
                    canvas.drawPath(triPath, fillPaint)
                    canvas.drawRect(
                        cx + s * 0.58f,
                        cy - s * 0.72f,
                        cx + s * 0.84f,
                        cy + s * 0.72f,
                        fillPaint
                    )
                }
                KIND_LOCK -> {
                    rectF.set(cx - s * 0.68f, cy - s * 0.12f, cx + s * 0.68f, cy + s * 0.84f)
                    canvas.drawRoundRect(rectF, s * 0.22f, s * 0.22f, strokePaint)
                    rectF.set(cx - s * 0.44f, cy - s * 0.86f, cx + s * 0.44f, cy + s * 0.10f)
                    canvas.drawArc(rectF, 180f, 180f, false, strokePaint)
                }
                KIND_CLOSE -> {
                    val d = s * 0.62f
                    canvas.drawLine(cx - d, cy - d, cx + d, cy + d, strokePaint)
                    canvas.drawLine(cx + d, cy - d, cx - d, cy + d, strokePaint)
                }
            }
        }
    }

    /**
     * Outlined TextView with pixel-exact left-to-right karaoke fill sweep across
     * single or wrapped multi-line lyrics (progress bar formed by the glyphs themselves).
     */
    private class KaraokeOutlinedTextView(context: Context) : TextView(context) {
        var outlineColor: Int = Color.BLACK
        var outlineWidthPx: Float = 6f
        var baseFillColor: Int = Color.WHITE
        var highlightFillColor: Int = Color.rgb(74, 188, 255)
        private var sweepProgress: Float = 0f

        fun setSweepProgress(p: Float) {
            val clamped = p.coerceIn(0f, 1f)
            if (abs(clamped - sweepProgress) > 0.002f) {
                sweepProgress = clamped
                invalidate()
            }
        }

        override fun onDraw(canvas: Canvas) {
            val p = paint

            // 1. Crisp outer dark stroke for high contrast on any app
            p.style = Paint.Style.STROKE
            p.strokeJoin = Paint.Join.ROUND
            p.strokeWidth = outlineWidthPx
            setTextColor(outlineColor)
            super.onDraw(canvas)

            // 2. Full base fill
            p.style = Paint.Style.FILL
            setTextColor(baseFillColor)
            super.onDraw(canvas)

            // 3. Left-to-right clipped karaoke highlight across exact glyph line bounds
            if (sweepProgress > 0.002f) {
                val lay = layout
                if (lay != null && lay.lineCount > 0) {
                    var totalW = 0f
                    for (i in 0 until lay.lineCount) {
                        totalW += (lay.getLineRight(i) - lay.getLineLeft(i)).coerceAtLeast(0f)
                    }
                    if (totalW > 1f) {
                        var remainingW = totalW * sweepProgress
                        val padL = totalPaddingLeft.toFloat()
                        val padT = totalPaddingTop.toFloat()

                        setTextColor(highlightFillColor)
                        for (i in 0 until lay.lineCount) {
                            if (remainingW <= 0.5f) break
                            val lLeft = lay.getLineLeft(i)
                            val lRight = lay.getLineRight(i)
                            val lW = (lRight - lLeft).coerceAtLeast(0f)
                            val clipW = minOf(lW, remainingW)
                            remainingW -= lW

                            val lTop = lay.getLineTop(i).toFloat()
                            val lBot = lay.getLineBottom(i).toFloat()

                            canvas.save()
                            canvas.clipRect(
                                padL + lLeft - 2f,
                                padT + lTop - 4f,
                                padL + lLeft + clipW + 2f,
                                padT + lBot + 4f
                            )
                            super.onDraw(canvas)
                            canvas.restore()
                        }
                        setTextColor(baseFillColor)
                    }
                }
            }
        }
    }
}
