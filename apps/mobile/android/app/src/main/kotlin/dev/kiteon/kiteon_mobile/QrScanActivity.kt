package dev.kiteon.kiteon_mobile

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.EnumMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Pure Apache-2.0, zero-telemetry on-device QR scanner built on AndroidX CameraX
 * and ZXing Core. Validates `kiteon://pair` URIs locally and never invokes
 * proprietary ML Kit or Google Play Services telemetry SDKs.
 */
class QrScanActivity : Activity(), LifecycleOwner {
    companion object {
        const val EXTRA_TITLE = "title"
        const val EXTRA_HINT = "hint"
        const val EXTRA_INVALID_HINT = "invalidHint"
        const val EXTRA_CANCEL_LABEL = "cancelLabel"
        const val EXTRA_GALLERY_LABEL = "galleryLabel"
        const val EXTRA_GALLERY_NOT_FOUND = "galleryNotFound"
        const val EXTRA_START_IN_GALLERY = "startInGallery"
        const val EXTRA_SCREEN_SECURE = "screenSecure"
        const val EXTRA_QR_VALUE = "qrValue"
        const val EXTRA_ERROR_CODE = "errorCode"

        private const val REQ_CAMERA_PERMISSION = 4101
        private const val REQ_PICK_IMAGE = 4103
        private const val KEY_PICKER_LAUNCHED = "pickerLaunched"
        private const val MAX_URI_LENGTH = 4096
        private const val MAX_GALLERY_DECODE_DIM = 1200
    }

    private val lifecycleRegistry = LifecycleRegistry(this)
    override val lifecycle: Lifecycle
        get() = lifecycleRegistry

    private lateinit var previewView: PreviewView
    private lateinit var statusView: TextView
    private lateinit var cameraExecutor: ExecutorService
    private var cameraProvider: ProcessCameraProvider? = null
    private val finished = AtomicBoolean(false)
    private var invalidHintText: String = "QR code is not a valid kiteon://pair URI"
    private var galleryNotFoundText: String = "No valid Kiteon QR code found in that image"
    private var startInGalleryOnly: Boolean = false
    private var pickerLaunched: Boolean = false
    private var lastInvalidShown = false

    private val decodeHints: Map<DecodeHintType, Any> = EnumMap<DecodeHintType, Any>(DecodeHintType::class.java).apply {
        put(DecodeHintType.POSSIBLE_FORMATS, listOf(BarcodeFormat.QR_CODE))
        put(DecodeHintType.TRY_HARDER, true)
        put(DecodeHintType.CHARACTER_SET, "UTF-8")
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (intent.getBooleanExtra(EXTRA_SCREEN_SECURE, false)) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        lifecycleRegistry.currentState = Lifecycle.State.CREATED

        val titleText = intent.getStringExtra(EXTRA_TITLE) ?: "Scan Pairing QR"
        val hintText = intent.getStringExtra(EXTRA_HINT) ?: "Align the Kiteon pairing QR code inside the frame"
        invalidHintText = intent.getStringExtra(EXTRA_INVALID_HINT) ?: invalidHintText
        val cancelLabel = intent.getStringExtra(EXTRA_CANCEL_LABEL) ?: "Paste URI Instead"
        val galleryLabel = intent.getStringExtra(EXTRA_GALLERY_LABEL) ?: "From Photos"
        galleryNotFoundText = intent.getStringExtra(EXTRA_GALLERY_NOT_FOUND) ?: galleryNotFoundText
        startInGalleryOnly = intent.getBooleanExtra(EXTRA_START_IN_GALLERY, false)
        pickerLaunched = savedInstanceState?.getBoolean(KEY_PICKER_LAUNCHED, false) ?: false

        cameraExecutor = Executors.newSingleThreadExecutor()
        if (startInGalleryOnly) {
            setContentView(buildGalleryHostLayout())
            if (!pickerLaunched) {
                pickerLaunched = true
                launchGalleryPicker()
            }
            return
        }

        setContentView(buildScannerLayout(titleText, hintText, cancelLabel, galleryLabel))

        if (hasCameraPermission()) {
            startCamera()
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA_PERMISSION)
        } else {
            finishWithError("PERMISSION_DENIED")
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(KEY_PICKER_LAUNCHED, pickerLaunched)
    }

    private fun buildGalleryHostLayout(): View {
        return FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor("#161616"))
            statusView = TextView(this@QrScanActivity).apply {
                text = ""
                visibility = View.GONE
            }
            addView(statusView)
        }
    }

    override fun onStart() {
        super.onStart()
        lifecycleRegistry.currentState = Lifecycle.State.STARTED
    }

    override fun onResume() {
        super.onResume()
        lifecycleRegistry.currentState = Lifecycle.State.RESUMED
    }

    override fun onPause() {
        lifecycleRegistry.currentState = Lifecycle.State.STARTED
        super.onPause()
    }

    override fun onStop() {
        lifecycleRegistry.currentState = Lifecycle.State.CREATED
        super.onStop()
    }

    override fun onDestroy() {
        lifecycleRegistry.currentState = Lifecycle.State.DESTROYED
        try {
            cameraProvider?.unbindAll()
        } catch (_: Exception) {
            // ignore
        }
        cameraProvider = null
        cameraExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun hasCameraPermission(): Boolean {
        return ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_CAMERA_PERMISSION) return
        if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            startCamera()
        } else {
            finishWithError("PERMISSION_DENIED")
        }
    }

    private fun dp(value: Int): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            resources.displayMetrics,
        ).toInt()
    }

    private fun launchGalleryPicker() {
        val pickIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(pickIntent, REQ_PICK_IMAGE)
        } catch (_: Throwable) {
            if (startInGalleryOnly) {
                finishWithError("GALLERY_UNAVAILABLE")
            } else {
                showStatusMessage(galleryNotFoundText)
            }
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK_IMAGE) return
        val imageUri = if (resultCode == RESULT_OK) data?.data else null
        if (imageUri == null) {
            if (startInGalleryOnly && finished.compareAndSet(false, true)) {
                setResult(RESULT_CANCELED)
                finish()
            }
            return
        }
        decodeGalleryImageUri(imageUri)
    }

    private fun showStatusMessage(message: String) {
        runOnUiThread {
            if (!isFinishing && !isDestroyed) {
                statusView.text = message
                statusView.visibility = View.VISIBLE
            }
        }
    }

    private fun decodeGalleryImageUri(imageUri: Uri) {
        if (isFinishing || isDestroyed || finished.get() || cameraExecutor.isShutdown) return
        try {
            cameraExecutor.execute {
                if (isFinishing || isDestroyed || finished.get()) return@execute
                val decoded = decodeQrFromUri(imageUri)
                if (decoded != null && isLikelyValidPairingUri(decoded)) {
                    if (finished.compareAndSet(false, true)) {
                        runOnUiThread {
                            if (!isFinishing && !isDestroyed) {
                                val out = Intent().putExtra(EXTRA_QR_VALUE, decoded)
                                setResult(RESULT_OK, out)
                                finish()
                            }
                        }
                    }
                    return@execute
                }
                val msg = if (decoded != null) invalidHintText else galleryNotFoundText
                if (startInGalleryOnly) {
                    if (finished.compareAndSet(false, true)) {
                        runOnUiThread {
                            if (!isFinishing && !isDestroyed) {
                                val out = Intent().putExtra(
                                    EXTRA_ERROR_CODE,
                                    if (decoded != null) "INVALID_QR_IN_IMAGE" else "NO_QR_IN_IMAGE",
                                )
                                setResult(RESULT_CANCELED, out)
                                finish()
                            }
                        }
                    }
                } else {
                    showStatusMessage(msg)
                }
            }
        } catch (_: RejectedExecutionException) {
            // Activity shutting down concurrently; ignore safely.
        }
    }

    private fun extractPixelsComposited(
        src: Bitmap,
        bgColor: Int?,
        reuseBuffer: IntArray? = null,
    ): IntArray {
        val w = src.width
        val h = src.height
        val needed = w * h
        val pixels = if (reuseBuffer != null && reuseBuffer.size == needed) {
            reuseBuffer
        } else {
            IntArray(needed)
        }
        if (bgColor == null || !src.hasAlpha()) {
            src.getPixels(pixels, 0, w, 0, 0, w, h)
            return pixels
        }
        var flattened: Bitmap? = null
        try {
            flattened = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(flattened)
            canvas.drawColor(bgColor)
            canvas.drawBitmap(src, 0f, 0f, null)
            flattened.getPixels(pixels, 0, w, 0, 0, w, h)
        } finally {
            try {
                flattened?.recycle()
            } catch (_: Throwable) {
                // ignore
            }
        }
        return pixels
    }

    private fun decodePixelsWithReader(reader: QRCodeReader, w: Int, h: Int, pixels: IntArray): String? {
        val source = RGBLuminanceSource(w, h, pixels)
        return decodeQrLuminance(reader, source)
            ?: decodeQrLuminanceGlobal(reader, source)
            ?: decodeQrLuminance(reader, source.invert())
            ?: decodeQrLuminanceGlobal(reader, source.invert())
    }

    private fun decodeQrFromUri(imageUri: Uri): String? {
        var bitmap: Bitmap? = null
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            contentResolver.openInputStream(imageUri)?.use { input ->
                BitmapFactory.decodeStream(input, null, bounds)
            }
            val rawW = bounds.outWidth
            val rawH = bounds.outHeight
            if (rawW <= 0 || rawH <= 0) return null

            var sample = 1
            while (rawW / sample > MAX_GALLERY_DECODE_DIM || rawH / sample > MAX_GALLERY_DECODE_DIM) {
                sample *= 2
            }
            val decodeOpts = BitmapFactory.Options().apply {
                inSampleSize = sample
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val srcBitmap = contentResolver.openInputStream(imageUri)?.use { input ->
                BitmapFactory.decodeStream(input, null, decodeOpts)
            } ?: return null
            bitmap = srcBitmap

            val w = srcBitmap.width
            val h = srcBitmap.height
            if (w <= 0 || h <= 0) return null
            val hasAlpha = srcBitmap.hasAlpha()
            val reader = QRCodeReader()

            // Decode primary bitmap pixels first before allocating any compositing bitmap.
            val pixelBuffer = extractPixelsComposited(srcBitmap, null)
            if (!hasAlpha) {
                srcBitmap.recycle()
                bitmap = null
            }
            var decoded = decodePixelsWithReader(reader, w, h, pixelBuffer)
            if (decoded == null && hasAlpha) {
                extractPixelsComposited(srcBitmap, Color.WHITE, pixelBuffer)
                decoded = decodePixelsWithReader(reader, w, h, pixelBuffer)
                if (decoded == null) {
                    extractPixelsComposited(srcBitmap, Color.BLACK, pixelBuffer)
                    decoded = decodePixelsWithReader(reader, w, h, pixelBuffer)
                }
            }
            decoded
        } catch (_: Throwable) {
            null
        } finally {
            try {
                bitmap?.recycle()
            } catch (_: Throwable) {
                // ignore
            }
        }
    }

    private fun buildScannerLayout(
        titleText: String,
        hintText: String,
        cancelLabel: String,
        galleryLabel: String,
    ): View {
        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        previewView = PreviewView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
        root.addView(previewView)

        // Centered monochrome viewfinder frame
        val viewfinder = View(this).apply {
            val size = dp(240)
            layoutParams = FrameLayout.LayoutParams(size, size, Gravity.CENTER)
            background = GradientDrawable().apply {
                setColor(Color.TRANSPARENT)
                cornerRadius = dp(16).toFloat()
                setStroke(dp(3), Color.parseColor("#14B8A6"))
            }
        }
        root.addView(viewfinder)

        // Top bar with title and close button
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#CC161616"))
            setPadding(dp(16), dp(36), dp(12), dp(12))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            )
        }
        val titleView = TextView(this).apply {
            text = titleText
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            typeface = Typeface.DEFAULT_BOLD
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val closeBtn = Button(this).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            setBackgroundColor(Color.TRANSPARENT)
            minWidth = dp(44)
            minHeight = dp(44)
            setOnClickListener {
                if (finished.compareAndSet(false, true)) {
                    setResult(RESULT_CANCELED)
                    finish()
                }
            }
        }
        topBar.addView(titleView)
        topBar.addView(closeBtn)
        root.addView(topBar)

        // Bottom caption & paste fallback action
        val bottomPanel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setBackgroundColor(Color.parseColor("#DD161616"))
            setPadding(dp(20), dp(14), dp(20), dp(28))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            )
        }
        val hintView = TextView(this).apply {
            text = hintText
            setTextColor(Color.parseColor("#D4D4D4"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            gravity = Gravity.CENTER
        }
        statusView = TextView(this).apply {
            text = ""
            visibility = View.GONE
            setTextColor(Color.parseColor("#FF8080"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            gravity = Gravity.CENTER
            setPadding(0, dp(8), 0, 0)
        }
        val stackVertical = resources.configuration.fontScale > 1.25f ||
            resources.displayMetrics.widthPixels < dp(360)
        val btnRow = LinearLayout(this).apply {
            orientation = if (stackVertical) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            val rowLp = LinearLayout.LayoutParams(
                if (stackVertical) LinearLayout.LayoutParams.MATCH_PARENT else LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            rowLp.topMargin = dp(12)
            layoutParams = rowLp
        }
        val galleryBtn = Button(this).apply {
            text = galleryLabel
            isAllCaps = false
            maxLines = 2
            setTextColor(Color.WHITE)
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#0F766E"))
                cornerRadius = dp(8).toFloat()
                setStroke(dp(1), Color.parseColor("#2DD4BF"))
            }
            val lp = LinearLayout.LayoutParams(
                if (stackVertical) LinearLayout.LayoutParams.MATCH_PARENT else LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            if (stackVertical) lp.bottomMargin = dp(8) else lp.marginEnd = dp(10)
            layoutParams = lp
            setPadding(dp(16), dp(8), dp(16), dp(8))
            setOnClickListener {
                launchGalleryPicker()
            }
        }
        val cancelBtn = Button(this).apply {
            text = cancelLabel
            isAllCaps = false
            maxLines = 2
            setTextColor(Color.WHITE)
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#2B2B2B"))
                cornerRadius = dp(8).toFloat()
                setStroke(dp(1), Color.parseColor("#44FFFFFF"))
            }
            layoutParams = LinearLayout.LayoutParams(
                if (stackVertical) LinearLayout.LayoutParams.MATCH_PARENT else LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            setPadding(dp(16), dp(8), dp(16), dp(8))
            setOnClickListener {
                if (finished.compareAndSet(false, true)) {
                    setResult(RESULT_CANCELED)
                    finish()
                }
            }
        }
        btnRow.addView(galleryBtn)
        btnRow.addView(cancelBtn)
        bottomPanel.addView(hintView)
        bottomPanel.addView(statusView)
        bottomPanel.addView(btnRow)
        root.addView(bottomPanel)

        // Apply dynamic system bar & display cutout insets so edge-to-edge Android 15/16
        // never overlaps the top header or bottom fallback button.
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, windowInsets ->
            val insets = windowInsets.getInsets(
                WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout(),
            )
            topBar.setPadding(
                dp(16) + insets.left,
                dp(12) + insets.top,
                dp(12) + insets.right,
                dp(12),
            )
            bottomPanel.setPadding(
                dp(20) + insets.left,
                dp(14),
                dp(20) + insets.right,
                dp(20) + insets.bottom,
            )
            windowInsets
        }
        ViewCompat.requestApplyInsets(root)

        return root
    }

    private fun startCamera() {
        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            if (isFinishing || isDestroyed || finished.get()) return@addListener
            try {
                val provider = future.get()
                cameraProvider = provider
                val preview = Preview.Builder().build().also {
                    it.surfaceProvider = previewView.surfaceProvider
                }
                val analysis = ImageAnalysis.Builder()
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                    .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
                    .build()

                val reader = QRCodeReader()
                analysis.setAnalyzer(cameraExecutor) { imageProxy ->
                    analyzeFrame(imageProxy, reader)
                }

                provider.unbindAll()
                val selector = if (provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) {
                    CameraSelector.DEFAULT_BACK_CAMERA
                } else if (provider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA)) {
                    CameraSelector.DEFAULT_FRONT_CAMERA
                } else {
                    finishWithError("CAMERA_UNAVAILABLE")
                    return@addListener
                }
                provider.bindToLifecycle(this, selector, preview, analysis)
            } catch (_: Throwable) {
                finishWithError("CAMERA_UNAVAILABLE")
            }
        }, ContextCompat.getMainExecutor(this))
    }

    private fun analyzeFrame(imageProxy: ImageProxy, reader: QRCodeReader) {
        try {
            if (finished.get()) return
            val plane = imageProxy.planes.firstOrNull() ?: return
            val width = imageProxy.width
            val height = imageProxy.height
            if (width <= 0 || height <= 0) return

            val yBytes = extractLuminanceBytes(plane.buffer, width, height, plane.rowStride, plane.pixelStride)
            val source = PlanarYUVLuminanceSource(yBytes, width, height, 0, 0, width, height, false)
            // Support both normal (dark-on-light) and inverted (light-on-dark terminal) QR codes.
            var text = decodeQrLuminance(reader, source)
            if (text.isNullOrEmpty()) {
                text = decodeQrLuminance(reader, source.invert())
            }

            if (text.isNullOrEmpty()) return
            if (isLikelyValidPairingUri(text)) {
                if (finished.compareAndSet(false, true)) {
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) {
                            val out = Intent().putExtra(EXTRA_QR_VALUE, text)
                            setResult(RESULT_OK, out)
                            finish()
                        }
                    }
                }
            } else if (!lastInvalidShown) {
                lastInvalidShown = true
                runOnUiThread {
                    statusView.text = invalidHintText
                    statusView.visibility = View.VISIBLE
                }
            }
        } finally {
            imageProxy.close()
        }
    }

    private fun decodeQrLuminance(reader: QRCodeReader, source: com.google.zxing.LuminanceSource): String? {
        return try {
            reader.decode(BinaryBitmap(HybridBinarizer(source)), decodeHints)?.text?.trim()
        } catch (_: Throwable) {
            null
        } finally {
            reader.reset()
        }
    }

    private fun decodeQrLuminanceGlobal(reader: QRCodeReader, source: com.google.zxing.LuminanceSource): String? {
        return try {
            reader.decode(BinaryBitmap(GlobalHistogramBinarizer(source)), decodeHints)?.text?.trim()
        } catch (_: Throwable) {
            null
        } finally {
            reader.reset()
        }
    }

    private fun isLikelyValidPairingUri(raw: String): Boolean {
        if (raw.length > MAX_URI_LENGTH) return false
        val uri = try {
            Uri.parse(raw)
        } catch (_: Throwable) {
            return false
        }
        if (uri.scheme != "kiteon" || uri.host != "pair") return false
        val version = uri.getQueryParameter("v")
        val url = uri.getQueryParameter("url")?.trim() ?: ""
        val dpk = uri.getQueryParameter("dpk") ?: ""
        val tok = uri.getQueryParameter("tok") ?: ""
        if (version != "1") return false
        if (!(url.startsWith("ws://") || url.startsWith("wss://"))) return false
        // 32-byte raw keys encode to 43 canonical base64url chars
        if (dpk.length != 43 || tok.length != 43) return false
        return true
    }

    private fun extractLuminanceBytes(
        buffer: java.nio.ByteBuffer,
        width: Int,
        height: Int,
        rowStride: Int,
        pixelStride: Int,
    ): ByteArray {
        val dup = buffer.duplicate()
        dup.rewind()
        val out = ByteArray(width * height)
        if (pixelStride == 1 && rowStride == width && dup.remaining() >= out.size) {
            dup.get(out)
            return out
        }
        val rowBuf = ByteArray(rowStride)
        var dstOffset = 0
        for (row in 0 until height) {
            val remaining = dup.remaining()
            if (remaining <= 0) break
            val toRead = minOf(rowStride, remaining)
            dup.get(rowBuf, 0, toRead)
            if (pixelStride == 1) {
                val copyLen = minOf(width, toRead)
                System.arraycopy(rowBuf, 0, out, dstOffset, copyLen)
            } else {
                var col = 0
                var srcIdx = 0
                while (col < width && srcIdx < toRead) {
                    out[dstOffset + col] = rowBuf[srcIdx]
                    col++
                    srcIdx += pixelStride
                }
            }
            dstOffset += width
        }
        return out
    }

    private fun finishWithError(code: String) {
        if (finished.compareAndSet(false, true)) {
            runOnUiThread {
                if (!isFinishing && !isDestroyed) {
                    val out = Intent().putExtra(EXTRA_ERROR_CODE, code)
                    setResult(RESULT_CANCELED, out)
                    finish()
                }
            }
        }
    }
}
