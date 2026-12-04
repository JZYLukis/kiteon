package dev.kiteon.kiteon_mobile

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Rect
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val SECURITY_CHANNEL = "dev.kiteon/security"
        private const val SECURITY_PREFS_NAME = "kiteon_security_prefs"
        private const val KEY_SCREEN_SECURE_ENABLED = "screen_secure_enabled"
        private const val NETWORK_CHANNEL = "dev.kiteon/network"
        private const val NETWORK_STATE_CHANNEL = "dev.kiteon/network_state"
        private const val QR_SCANNER_CHANNEL = "dev.kiteon/qr_scanner"
        private const val GESTURE_EXCLUSION_CHANNEL = "dev.kiteon/gesture_exclusion"
        private const val REQ_SCAN_QR = 4102
        private const val MAX_EXCLUSION_RECTS = 8
        private const val MAX_EXCLUSION_EDGE_DP = 200f
    }

    private val networkLock = Any()
    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var networkEventSink: EventChannel.EventSink? = null
    private var screenSecureEnabled: Boolean = false
    private var pendingQrResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        screenSecureEnabled = readPersistedScreenSecure()
        applyScreenSecureFlag(screenSecureEnabled)
        super.onCreate(savedInstanceState)
        applyScreenSecureFlag(screenSecureEnabled)
    }

    override fun onResume() {
        super.onResume()
        screenSecureEnabled = readPersistedScreenSecure()
        applyScreenSecureFlag(screenSecureEnabled)
    }

    private fun readPersistedScreenSecure(): Boolean {
        return getSharedPreferences(SECURITY_PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_SCREEN_SECURE_ENABLED, false)
    }

    private fun persistScreenSecure(secure: Boolean) {
        getSharedPreferences(SECURITY_PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_SCREEN_SECURE_ENABLED, secure)
            .apply()
    }

    private fun applyScreenSecureFlag(secure: Boolean) {
        if (secure) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SECURITY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setScreenSecure" -> {
                        val secure = call.argument<Boolean>("secure") ?: false
                        screenSecureEnabled = secure
                        persistScreenSecure(secure)
                        runOnUiThread {
                            applyScreenSecureFlag(secure)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, QR_SCANNER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scanQr", "scanQrFromGallery" -> {
                        if (pendingQrResult != null) {
                            result.error("SCAN_IN_PROGRESS", "QR scanner is already open", null)
                            return@setMethodCallHandler
                        }
                        pendingQrResult = result
                        val startInGallery = call.method == "scanQrFromGallery"
                        val intent = Intent(this, QrScanActivity::class.java).apply {
                            putExtra(QrScanActivity.EXTRA_TITLE, call.argument<String>("title"))
                            putExtra(QrScanActivity.EXTRA_HINT, call.argument<String>("hint"))
                            putExtra(QrScanActivity.EXTRA_INVALID_HINT, call.argument<String>("invalidHint"))
                            putExtra(QrScanActivity.EXTRA_CANCEL_LABEL, call.argument<String>("cancelLabel"))
                            putExtra(QrScanActivity.EXTRA_GALLERY_LABEL, call.argument<String>("galleryLabel"))
                            putExtra(QrScanActivity.EXTRA_GALLERY_NOT_FOUND, call.argument<String>("galleryNotFound"))
                            putExtra(QrScanActivity.EXTRA_START_IN_GALLERY, startInGallery)
                            putExtra(QrScanActivity.EXTRA_SCREEN_SECURE, screenSecureEnabled)
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(intent, REQ_SCAN_QR)
                        } catch (err: Throwable) {
                            pendingQrResult = null
                            result.error("CAMERA_UNAVAILABLE", err.message ?: "Unable to launch scanner", null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NETWORK_STATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getTransport" -> result.success(queryActiveTransport())
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, GESTURE_EXCLUSION_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setExclusionRects" -> {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        val rawObj = call.argument<Any>("rects")
                        val rawRects = rawObj as? List<*>
                        val metrics = resources.displayMetrics
                        val density = metrics.density.coerceAtLeast(1f)
                        val maxEdgePx = (MAX_EXCLUSION_EDGE_DP * density).toInt()
                        val screenMidX = (metrics.widthPixels / 2).coerceAtLeast(1)
                        var leftEdgeUsedPx = 0
                        var rightEdgeUsedPx = 0
                        val parsed = ArrayList<Rect>()
                        if (rawRects != null) {
                            for (entry in rawRects.take(MAX_EXCLUSION_RECTS)) {
                                val item = entry as? Map<*, *> ?: continue
                                val left = (item["left"] as? Number)?.toInt() ?: continue
                                val top = (item["top"] as? Number)?.toInt() ?: continue
                                val right = (item["right"] as? Number)?.toInt() ?: continue
                                val bottom = (item["bottom"] as? Number)?.toInt() ?: continue
                                val safeLeft = left.coerceAtLeast(0)
                                val safeTop = top.coerceAtLeast(0)
                                val safeRight = right.coerceAtLeast(safeLeft)
                                val isLeftEdge = safeLeft < screenMidX
                                val remainingEdgePx = if (isLeftEdge) {
                                    (maxEdgePx - leftEdgeUsedPx).coerceAtLeast(0)
                                } else {
                                    (maxEdgePx - rightEdgeUsedPx).coerceAtLeast(0)
                                }
                                if (remainingEdgePx <= 0) continue
                                val maxBottomLong = safeTop.toLong() + remainingEdgePx.toLong()
                                val clampedBottom = minOf(bottom.toLong(), maxBottomLong)
                                    .coerceAtLeast(safeTop.toLong())
                                    .coerceAtMost(Int.MAX_VALUE.toLong())
                                    .toInt()
                                if (safeRight > safeLeft && clampedBottom > safeTop) {
                                    val heightPx = clampedBottom - safeTop
                                    if (isLeftEdge) {
                                        leftEdgeUsedPx += heightPx
                                    } else {
                                        rightEdgeUsedPx += heightPx
                                    }
                                    parsed.add(Rect(safeLeft, safeTop, safeRight, clampedBottom))
                                }
                            }
                        }
                        runOnUiThread {
                            try {
                                window?.decorView?.systemGestureExclusionRects = parsed
                            } catch (_: Throwable) {
                                // Ignore if window/decorView is detached.
                            }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, NETWORK_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    unregisterNetworkCallback()
                    networkEventSink = events
                    registerNetworkCallback(events)
                }

                override fun onCancel(arguments: Any?) {
                    unregisterNetworkCallback()
                    networkEventSink = null
                }
            })
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_SCAN_QR) {
            val pending = pendingQrResult
            pendingQrResult = null
            if (pending != null) {
                if (resultCode == Activity.RESULT_OK) {
                    pending.success(data?.getStringExtra(QrScanActivity.EXTRA_QR_VALUE))
                } else {
                    val errCode = data?.getStringExtra(QrScanActivity.EXTRA_ERROR_CODE)
                    if (!errCode.isNullOrEmpty()) {
                        pending.error(errCode, "Camera unavailable or permission denied", null)
                    } else {
                        pending.success(null)
                    }
                }
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        try {
            pendingQrResult?.success(null)
        } catch (_: Throwable) {
            // Engine messenger may already be detached during activity teardown.
        }
        pendingQrResult = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                window?.decorView?.systemGestureExclusionRects = emptyList()
            } catch (_: Throwable) {
                // Best-effort cleanup on activity teardown.
            }
        }
        unregisterNetworkCallback()
        networkEventSink = null
        super.onDestroy()
    }

    private fun transportFromCapabilities(caps: NetworkCapabilities?): String? {
        if (caps == null) return null
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            else -> "other"
        }
    }

    private fun queryActiveTransport(): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return "unknown"
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return "unknown"
            val net = cm.activeNetwork ?: return "none"
            val caps = cm.getNetworkCapabilities(net)
            transportFromCapabilities(caps) ?: "unknown"
        } catch (_: Exception) {
            "unknown"
        }
    }

    private fun registerNetworkCallback(events: EventChannel.EventSink?) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            runOnUiThread {
                if (networkEventSink === events) {
                    events?.endOfStream()
                }
            }
            return
        }
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        if (cm == null) {
            runOnUiThread {
                if (networkEventSink === events) {
                    events?.endOfStream()
                }
            }
            return
        }
        connectivityManager = cm

        // Seed synchronously from current active network so:
        // - Cold boot online suppresses redundant initial onAvailable/onCapabilitiesChanged callbacks.
        // - Cold boot offline leaves lastNetworkId == null so coming back online ALWAYS emits "changed".
        val initialNetwork = try {
            cm.activeNetwork
        } catch (_: Exception) {
            null
        }
        val initialCaps = if (initialNetwork != null) {
            try {
                cm.getNetworkCapabilities(initialNetwork)
            } catch (_: Exception) {
                null
            }
        } else {
            null
        }

        var lastNetworkId: String? = initialNetwork?.toString()
        var lastTransport: String? = transportFromCapabilities(initialCaps)

        lateinit var callback: ConnectivityManager.NetworkCallback
        callback = object : ConnectivityManager.NetworkCallback() {
            private fun emitIfActive(payload: String) {
                runOnUiThread {
                    if (networkCallback === callback && networkEventSink === events) {
                        events?.success(payload)
                    }
                }
            }

            override fun onAvailable(network: Network) {
                val netId = network.toString()
                val caps = try {
                    cm.getNetworkCapabilities(network)
                } catch (_: Exception) {
                    null
                }
                val kind = transportFromCapabilities(caps)
                var shouldEmit: String? = null
                synchronized(networkLock) {
                    val networkChanged = netId != lastNetworkId
                    val transportChanged =
                        lastTransport != null && kind != null && kind != lastTransport
                    val hadUnknownTransport =
                        lastTransport == null && kind != null && netId == lastNetworkId
                    if (networkChanged || transportChanged) {
                        lastNetworkId = netId
                        // Reset lastTransport to kind (including null) when switching to a
                        // new network so stale transport metadata cannot suppress or trigger
                        // spurious events on the subsequent onCapabilitiesChanged callback.
                        lastTransport = kind
                        // Emit "unknown" (never "other") when capabilities are not populated yet
                        // so onCapabilitiesChanged can immediately fill in the true transport.
                        shouldEmit = "changed:${kind ?: "unknown"}"
                    } else if (hadUnknownTransport) {
                        lastTransport = kind
                        shouldEmit = "transport:$kind"
                    }
                }
                if (shouldEmit != null) {
                    emitIfActive(shouldEmit!!)
                }
            }

            override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
                val netId = network.toString()
                val kind = transportFromCapabilities(networkCapabilities) ?: "other"
                var shouldEmit: String? = null
                synchronized(networkLock) {
                    val networkChanged = netId != lastNetworkId
                    val transportChanged = lastTransport != null && kind != lastTransport
                    val hadUnknownTransport = lastTransport == null && netId == lastNetworkId
                    lastNetworkId = netId
                    lastTransport = kind
                    if (networkChanged || transportChanged) {
                        shouldEmit = "changed:$kind"
                    } else if (hadUnknownTransport) {
                        // First capabilities fill-in for the already-reported active network:
                        // update Dart's active transport kind silently without double-emitting "changed".
                        shouldEmit = "transport:$kind"
                    }
                }
                if (shouldEmit != null) {
                    emitIfActive(shouldEmit!!)
                }
            }

            override fun onLost(network: Network) {
                val netId = network.toString()
                var matched = false
                synchronized(networkLock) {
                    if (netId == lastNetworkId) {
                        lastNetworkId = null
                        lastTransport = null
                        matched = true
                    }
                }
                if (matched) {
                    emitIfActive("lost")
                }
            }
        }

        try {
            cm.registerDefaultNetworkCallback(callback)
            networkCallback = callback
            // Emit initial transport seed ONLY after callback registration succeeds so
            // Dart never caches a stale transport without a live NetworkCallback.
            val initialPayload = "init:${lastTransport ?: "none"}"
            runOnUiThread {
                if (networkCallback === callback && networkEventSink === events) {
                    events?.success(initialPayload)
                }
            }
        } catch (_: Throwable) {
            // Best-effort network monitoring; close stream so Dart falls back to MethodChannel queries.
            runOnUiThread {
                if (networkEventSink === events) {
                    events?.endOfStream()
                }
            }
        }
    }

    private fun unregisterNetworkCallback() {
        val cb = networkCallback ?: return
        networkCallback = null
        try {
            connectivityManager?.unregisterNetworkCallback(cb)
        } catch (_: Exception) {
            // Ignore already-unregistered callbacks.
        }
    }
}
