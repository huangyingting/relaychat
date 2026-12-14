package io.relaychat.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.graphics.drawable.GradientDrawable
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.ImageReader
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.TypedValue
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Self-contained native Camera2 + ZXing QR viewfinder Activity requiring zero
 * Google Play Services or external scanner apps.
 */
class RelayChatQrScannerActivity : Activity() {
    companion object {
        const val EXTRA_SCAN_RESULT = "SCAN_RESULT"
        private const val REQ_CAMERA_PERM = 9451
    }

    private lateinit var textureView: TextureView
    private lateinit var torchBtn: TextView
    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var imageReader: ImageReader? = null
    private var previewSurface: Surface? = null
    private var previewBuilder: CaptureRequest.Builder? = null
    private var torchEnabled = false
    private val finishedWithResult = AtomicBoolean(false)
    private var lastDecodeMs = 0L

    private val qrReader = MultiFormatReader().apply {
        setHints(
            mapOf(
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                DecodeHintType.TRY_HARDER to true
            )
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        super.onCreate(savedInstanceState)
        setContentView(buildScannerUi())

        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startCameraWhenReady()
        } else {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA_PERM)
        }
    }

    private fun dp(value: Int): Int = TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP,
        value.toFloat(),
        resources.displayMetrics
    ).toInt()

    private fun buildScannerUi(): View {
        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor("#0B0E13"))
        }
        textureView = TextureView(this)
        root.addView(
            textureView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        // Emerald scanning reticle centered in viewport
        val reticleSize = dp(248)
        val reticle = View(this).apply {
            background = GradientDrawable().apply {
                setColor(Color.TRANSPARENT)
                cornerRadius = dp(20).toFloat()
                setStroke(dp(3), Color.parseColor("#07C160"))
            }
        }
        root.addView(
            reticle,
            FrameLayout.LayoutParams(reticleSize, reticleSize, Gravity.CENTER)
        )

        // Top overlay bar with Close + Title + Torch
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(16), dp(48), dp(16), dp(16))
            setBackgroundColor(Color.parseColor("#880B0E13"))
        }
        val closeBtn = TextView(this).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setOnClickListener {
                setResult(RESULT_CANCELED)
                finish()
            }
        }
        val titleView = TextView(this).apply {
            text = "扫一扫 · Scan QR"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        torchBtn = TextView(this).apply {
            text = "手电"
            setTextColor(Color.parseColor("#B9F6D2"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setOnClickListener { toggleTorch() }
        }
        topBar.addView(closeBtn)
        topBar.addView(titleView)
        topBar.addView(torchBtn)
        root.addView(
            topBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP
            )
        )

        val hint = TextView(this).apply {
            text = "将好友名片、设备同步或服务器配置二维码放入框内"
            setTextColor(Color.parseColor("#D5DCE5"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            gravity = Gravity.CENTER
            setPadding(dp(24), dp(12), dp(24), dp(44))
            setBackgroundColor(Color.parseColor("#880B0E13"))
        }
        root.addView(
            hint,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM
            )
        )
        return root
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_CAMERA_PERM &&
            grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        ) {
            startCameraWhenReady()
        } else {
            setResult(RESULT_CANCELED)
            finish()
        }
    }

    private fun startCameraWhenReady() {
        if (textureView.isAvailable) {
            openCamera()
        } else {
            textureView.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                override fun onSurfaceTextureAvailable(st: SurfaceTexture, w: Int, h: Int) {
                    openCamera()
                }
                override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) {}
                override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                    closeCamera()
                    return true
                }
                override fun onSurfaceTextureUpdated(st: SurfaceTexture) {}
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun openCamera() {
        try {
            val thread = HandlerThread("relaychat-qr-cam").apply { start() }
            cameraThread = thread
            val handler = Handler(thread.looper)
            cameraHandler = handler

            val manager = getSystemService(Context.CAMERA_SERVICE) as? CameraManager
            val cameraId = manager?.cameraIdList?.firstOrNull { id ->
                val chars = manager.getCameraCharacteristics(id)
                chars.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
            } ?: manager?.cameraIdList?.firstOrNull()

            if (manager == null || cameraId == null) {
                setResult(RESULT_CANCELED)
                finish()
                return
            }

            imageReader = ImageReader.newInstance(640, 480, ImageFormat.YUV_420_888, 2).apply {
                setOnImageAvailableListener({ reader ->
                    val img = reader.acquireLatestImage() ?: return@setOnImageAvailableListener
                    try {
                        val now = System.currentTimeMillis()
                        if (now - lastDecodeMs < 140 || finishedWithResult.get()) return@setOnImageAvailableListener
                        lastDecodeMs = now
                        val yPlane = img.planes[0]
                        val buf = yPlane.buffer
                        val width = img.width
                        val height = img.height
                        val rowStride = yPlane.rowStride
                        val pixelStride = yPlane.pixelStride
                        val yData = ByteArray(width * height)
                        if (pixelStride == 1 && rowStride == width && buf.remaining() >= yData.size) {
                            buf.get(yData, 0, yData.size)
                        } else {
                            val rowBuf = ByteArray(rowStride)
                            for (row in 0 until height) {
                                val rem = buf.remaining()
                                if (rem <= 0) break
                                val toRead = if (row == height - 1) {
                                    minOf(rem, (width - 1) * pixelStride + 1)
                                } else {
                                    minOf(rem, rowStride)
                                }
                                buf.get(rowBuf, 0, toRead)
                                val dstOffset = row * width
                                if (pixelStride == 1) {
                                    System.arraycopy(rowBuf, 0, yData, dstOffset, minOf(width, toRead))
                                } else {
                                    for (col in 0 until width) {
                                        val srcIdx = col * pixelStride
                                        if (srcIdx < toRead) {
                                            yData[dstOffset + col] = rowBuf[srcIdx]
                                        }
                                    }
                                }
                            }
                        }
                        val source = PlanarYUVLuminanceSource(
                            yData,
                            width,
                            height,
                            0,
                            0,
                            width,
                            height,
                            false
                        )
                        val bitmap = BinaryBitmap(HybridBinarizer(source))
                        val decoded = runCatching { qrReader.decodeWithState(bitmap) }.getOrNull()
                        qrReader.reset()
                        val text = decoded?.text?.trim()
                        if (!text.isNullOrEmpty() && finishedWithResult.compareAndSet(false, true)) {
                            runOnUiThread {
                                val data = Intent().putExtra(EXTRA_SCAN_RESULT, text)
                                setResult(RESULT_OK, data)
                                finish()
                            }
                        }
                    } finally {
                        img.close()
                    }
                }, handler)
            }

            manager.openCamera(cameraId, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) {
                    if (isFinishing || isDestroyed) {
                        device.close()
                        return
                    }
                    cameraDevice = device
                    startPreviewSession(device)
                }

                override fun onDisconnected(device: CameraDevice) {
                    device.close()
                }

                override fun onError(device: CameraDevice, error: Int) {
                    device.close()
                    runOnUiThread {
                        setResult(RESULT_CANCELED)
                        finish()
                    }
                }
            }, handler)
        } catch (_: Exception) {
            setResult(RESULT_CANCELED)
            finish()
        }
    }

    private fun startPreviewSession(device: CameraDevice) {
        val st = textureView.surfaceTexture ?: return
        st.setDefaultBufferSize(1280, 720)
        previewSurface?.release()
        val surface = Surface(st)
        previewSurface = surface
        val readerSurface = imageReader?.surface ?: return
        try {
            val builder = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                addTarget(surface)
                addTarget(readerSurface)
                set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
            }
            previewBuilder = builder
            @Suppress("DEPRECATION")
            device.createCaptureSession(
                listOf(surface, readerSurface),
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        captureSession = session
                        runCatching {
                            session.setRepeatingRequest(builder.build(), null, cameraHandler)
                        }
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        runOnUiThread {
                            setResult(RESULT_CANCELED)
                            finish()
                        }
                    }
                },
                cameraHandler
            )
        } catch (_: Exception) {
            runOnUiThread {
                setResult(RESULT_CANCELED)
                finish()
            }
        }
    }

    private fun toggleTorch() {
        val session = captureSession ?: return
        val builder = previewBuilder ?: return
        torchEnabled = !torchEnabled
        builder.set(
            CaptureRequest.FLASH_MODE,
            if (torchEnabled) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF
        )
        runCatching {
            session.setRepeatingRequest(builder.build(), null, cameraHandler)
            torchBtn.text = if (torchEnabled) "关灯" else "手电"
        }
    }

    private fun closeCamera() {
        runCatching { captureSession?.close() }
        captureSession = null
        runCatching { cameraDevice?.close() }
        cameraDevice = null
        runCatching { imageReader?.close() }
        imageReader = null
        runCatching { previewSurface?.release() }
        previewSurface = null
        previewBuilder = null
        cameraThread?.quitSafely()
        cameraThread = null
        cameraHandler = null
    }

    override fun onDestroy() {
        closeCamera()
        super.onDestroy()
    }
}
