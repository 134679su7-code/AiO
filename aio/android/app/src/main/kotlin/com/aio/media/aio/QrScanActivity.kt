package com.aio.media.aio

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.*
import android.hardware.camera2.*
import android.media.ImageReader
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.Size
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.widget.FrameLayout
import android.widget.TextView
import com.google.zxing.*
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs

class QrScanActivity : Activity() {
    private lateinit var textureView: TextureView
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var imageReader: ImageReader? = null
    private var bgThread: HandlerThread? = null
    private var bgHandler: Handler? = null

    private var previewSize: Size = Size(1280, 720)
    private var sensorOrientation: Int = 90
    private val finished = AtomicBoolean(false)
    private var lastDecodeMs = 0L

    private val qrReader = MultiFormatReader().apply {
        setHints(
            mapOf(
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                DecodeHintType.TRY_HARDER to true,
                DecodeHintType.CHARACTER_SET to "UTF-8"
            )
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        textureView = TextureView(this)
        root.addView(
            textureView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        root.addView(
            ScannerOverlayView(this),
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        val dp = resources.displayMetrics.density
        val closeBtn = TextView(this).apply {
            text = "关闭"
            setTextColor(Color.WHITE)
            textSize = 15f
            setPadding((18 * dp).toInt(), (10 * dp).toInt(), (18 * dp).toInt(), (10 * dp).toInt())
            background = android.graphics.drawable.GradientDrawable().apply {
                setColor(0x8814161B.toInt())
                cornerRadius = 20 * dp
            }
            setOnClickListener {
                setResult(RESULT_CANCELED)
                finish()
            }
        }
        val closeLp = FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.WRAP_CONTENT,
            FrameLayout.LayoutParams.WRAP_CONTENT,
            Gravity.TOP or Gravity.START
        ).apply {
            topMargin = (44 * dp).toInt()
            leftMargin = (20 * dp).toInt()
        }
        root.addView(closeBtn, closeLp)

        setContentView(root)
    }

    override fun onResume() {
        super.onResume()
        startBackgroundThread()
        if (textureView.isAvailable) {
            openCamera(textureView.width, textureView.height)
        } else {
            textureView.surfaceTextureListener = surfaceListener
        }
    }

    override fun onPause() {
        closeCamera()
        stopBackgroundThread()
        super.onPause()
    }

    private val surfaceListener = object : TextureView.SurfaceTextureListener {
        override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
            openCamera(width, height)
        }
        override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) {
            configureTransform(width, height)
        }
        override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean = true
        override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
    }

    private fun startBackgroundThread() {
        bgThread = HandlerThread("AiOQrCamera").also { it.start() }
        bgHandler = Handler(bgThread!!.looper)
    }

    private fun stopBackgroundThread() {
        bgThread?.quitSafely()
        try {
            bgThread?.join(500)
        } catch (_: InterruptedException) {}
        bgThread = null
        bgHandler = null
    }

    @SuppressLint("MissingPermission")
    private fun openCamera(viewWidth: Int, viewHeight: Int) {
        val manager = getSystemService(Context.CAMERA_SERVICE) as CameraManager
        try {
            val cameraId = manager.cameraIdList.firstOrNull { id ->
                val chars = manager.getCameraCharacteristics(id)
                chars.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
            } ?: manager.cameraIdList.firstOrNull() ?: run {
                finish()
                return
            }

            val chars = manager.getCameraCharacteristics(cameraId)
            sensorOrientation = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
            val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            val previewChoices = map?.getOutputSizes(SurfaceTexture::class.java) ?: emptyArray()
            previewSize = chooseOptimalSize(previewChoices, 1280, 720)

            val analysisChoices = map?.getOutputSizes(ImageFormat.YUV_420_888) ?: emptyArray()
            val analysisSize = chooseOptimalSize(analysisChoices, 960, 540)

            configureTransform(viewWidth, viewHeight)

            imageReader?.close()
            imageReader = ImageReader.newInstance(
                analysisSize.width,
                analysisSize.height,
                ImageFormat.YUV_420_888,
                2
            ).apply {
                setOnImageAvailableListener({ reader ->
                    val image = reader.acquireLatestImage() ?: return@setOnImageAvailableListener
                    try {
                        if (finished.get()) return@setOnImageAvailableListener
                        val now = System.currentTimeMillis()
                        if (now - lastDecodeMs < 110) return@setOnImageAvailableListener
                        lastDecodeMs = now

                        val yPlane = image.planes[0]
                        val w = image.width
                        val h = image.height
                        val rowStride = yPlane.rowStride
                        val buf = yPlane.buffer
                        val data = ByteArray(w * h)
                        if (rowStride == w) {
                            buf.get(data, 0, minOf(data.size, buf.remaining()))
                        } else {
                            val rowBuf = ByteArray(rowStride)
                            for (r in 0 until h) {
                                val rem = buf.remaining()
                                if (rem < w) break
                                buf.get(rowBuf, 0, minOf(rowStride, rem))
                                System.arraycopy(rowBuf, 0, data, r * w, w)
                            }
                        }

                        val source = PlanarYUVLuminanceSource(data, w, h, 0, 0, w, h, false)
                        val bitmap = BinaryBitmap(HybridBinarizer(source))
                        try {
                            val decoded = qrReader.decodeWithState(bitmap)
                            if (decoded?.text?.isNotBlank() == true && finished.compareAndSet(false, true)) {
                                runOnUiThread {
                                    setResult(RESULT_OK, Intent().putExtra("qr", decoded.text))
                                    finish()
                                }
                            }
                        } catch (_: NotFoundException) {
                            // Normal frame without QR code
                        } catch (_: Throwable) {
                        } finally {
                            qrReader.reset()
                        }
                    } finally {
                        image.close()
                    }
                }, bgHandler)
            }

            manager.openCamera(cameraId, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    cameraDevice = camera
                    createPreviewSession()
                }
                override fun onDisconnected(camera: CameraDevice) {
                    camera.close()
                    cameraDevice = null
                }
                override fun onError(camera: CameraDevice, error: Int) {
                    camera.close()
                    cameraDevice = null
                    finish()
                }
            }, bgHandler)
        } catch (_: Exception) {
            finish()
        }
    }

    private fun createPreviewSession() {
        val camera = cameraDevice ?: return
        val texture = textureView.surfaceTexture ?: return
        val readerSurface = imageReader?.surface ?: return
        try {
            texture.setDefaultBufferSize(previewSize.width, previewSize.height)
            val previewSurface = Surface(texture)
            val reqBuilder = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                addTarget(previewSurface)
                addTarget(readerSurface)
                set(
                    CaptureRequest.CONTROL_AF_MODE,
                    CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                )
            }
            @Suppress("DEPRECATION")
            camera.createCaptureSession(
                listOf(previewSurface, readerSurface),
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        if (cameraDevice == null) return
                        captureSession = session
                        try {
                            session.setRepeatingRequest(reqBuilder.build(), null, bgHandler)
                        } catch (_: Exception) {}
                    }
                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        finish()
                    }
                },
                bgHandler
            )
        } catch (_: Exception) {
            finish()
        }
    }

    private fun closeCamera() {
        try {
            captureSession?.close()
            captureSession = null
            cameraDevice?.close()
            cameraDevice = null
            imageReader?.close()
            imageReader = null
        } catch (_: Exception) {}
    }

    private fun chooseOptimalSize(choices: Array<Size>, targetW: Int, targetH: Int): Size {
        if (choices.isEmpty()) return Size(targetW, targetH)
        return choices.minByOrNull {
            abs(it.width - targetW) + abs(it.height - targetH)
        } ?: choices.first()
    }

    private fun configureTransform(viewWidth: Int, viewHeight: Int) {
        if (viewWidth <= 0 || viewHeight <= 0) return
        val rotated = sensorOrientation == 90 || sensorOrientation == 270
        val bufW = if (rotated) previewSize.height.toFloat() else previewSize.width.toFloat()
        val bufH = if (rotated) previewSize.width.toFloat() else previewSize.height.toFloat()
        val viewRatio = viewWidth.toFloat() / viewHeight.toFloat()
        val bufRatio = bufW / bufH
        val scaleX: Float
        val scaleY: Float
        if (bufRatio > viewRatio) {
            scaleX = bufRatio / viewRatio
            scaleY = 1f
        } else {
            scaleX = 1f
            scaleY = viewRatio / bufRatio
        }
        val matrix = Matrix().apply {
            setScale(scaleX, scaleY, viewWidth / 2f, viewHeight / 2f)
        }
        runOnUiThread {
            textureView.setTransform(matrix)
        }
    }

    private class ScannerOverlayView(context: Context) : View(context) {
        private val scrimPaint = Paint().apply {
            color = 0x8C000000.toInt()
        }
        private val clearPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            xfermode = PorterDuffXfermode(PorterDuff.Mode.CLEAR)
        }
        private val cornerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF0A84FF.toInt()
            style = Paint.Style.STROKE
            strokeWidth = resources.displayMetrics.density * 3.5f
            strokeCap = Paint.Cap.ROUND
        }
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = resources.displayMetrics.density * 14f
            textAlign = Paint.Align.CENTER
        }

        init {
            setLayerType(LAYER_TYPE_SOFTWARE, null)
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            val dp = resources.displayMetrics.density
            val box = minOf(w * 0.68f, 280f * dp)
            val left = (w - box) / 2f
            val top = (h - box) / 2f - 24f * dp
            val rect = RectF(left, top, left + box, top + box)
            val r = 18f * dp

            canvas.drawRect(0f, 0f, w, h, scrimPaint)
            canvas.drawRoundRect(rect, r, r, clearPaint)

            val seg = 26f * dp
            // Top-left
            canvas.drawLine(rect.left, rect.top + seg, rect.left, rect.top + r * 0.4f, cornerPaint)
            canvas.drawLine(rect.left + r * 0.4f, rect.top, rect.left + seg, rect.top, cornerPaint)
            // Top-right
            canvas.drawLine(rect.right - seg, rect.top, rect.right - r * 0.4f, rect.top, cornerPaint)
            canvas.drawLine(rect.right, rect.top + r * 0.4f, rect.right, rect.top + seg, cornerPaint)
            // Bottom-left
            canvas.drawLine(rect.left, rect.bottom - seg, rect.left, rect.bottom - r * 0.4f, cornerPaint)
            canvas.drawLine(rect.left + r * 0.4f, rect.bottom, rect.left + seg, rect.bottom, cornerPaint)
            // Bottom-right
            canvas.drawLine(rect.right - seg, rect.bottom, rect.right - r * 0.4f, rect.bottom, cornerPaint)
            canvas.drawLine(rect.right, rect.bottom - r * 0.4f, rect.right, rect.bottom - seg, cornerPaint)

            canvas.drawText("扫描配对二维码", w / 2f, rect.bottom + 34f * dp, textPaint)
        }
    }
}
