package dev.kiteon.kiteon_mobile

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val SECURITY_CHANNEL = "dev.kiteon/security"
        private const val NETWORK_CHANNEL = "dev.kiteon/network"
    }

    private val networkLock = Any()
    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var networkEventSink: EventChannel.EventSink? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SECURITY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setScreenSecure" -> {
                        val secure = call.argument<Boolean>("secure") ?: false
                        runOnUiThread {
                            if (secure) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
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

    override fun onDestroy() {
        unregisterNetworkCallback()
        networkEventSink = null
        super.onDestroy()
    }

    private fun transportFromCapabilities(caps: NetworkCapabilities?): String? {
        if (caps == null) return null
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
            else -> "other"
        }
    }

    private fun registerNetworkCallback(events: EventChannel.EventSink?) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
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
                    val transportChanged = kind != null && kind != lastTransport
                    if (networkChanged || transportChanged) {
                        lastNetworkId = netId
                        if (kind != null) {
                            lastTransport = kind
                        }
                        shouldEmit = "changed:${kind ?: "other"}"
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
                        // First capabilities fill-in for the already-reported active network; do not double-emit.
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
        } catch (_: Throwable) {
            // Best-effort network monitoring; never crash on restricted ROMs or older APIs.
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
