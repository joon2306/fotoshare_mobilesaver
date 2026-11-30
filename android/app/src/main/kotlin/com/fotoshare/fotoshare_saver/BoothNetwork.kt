package com.fotoshare.fotoshare_saver

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper

/**
 * Keeps this process bound to the booth Wi-Fi while uploads run. Binding is
 * process-wide, so Dart sockets in the capture service use the booth network
 * too, and mobile data is not used. A persistent callback rebinds when Wi-Fi
 * reconnects.
 */
object BoothNetwork {
    private const val BIND_TIMEOUT_MS = 15_000L
    private val main = Handler(Looper.getMainLooper())

    private var callback: ConnectivityManager.NetworkCallback? = null
    private var network: Network? = null
    private var nextLease = 0
    private val leases = mutableSetOf<Int>()
    private val waiters = mutableMapOf<Int, (Int?) -> Unit>()

    /** Each upload or heartbeat holds its own lease on the process binding. */
    @Synchronized
    fun bind(context: Context, forHeartbeat: Boolean, onResult: (Int?) -> Unit) {
        val lease = ++nextLease
        if (network != null) {
            leases.add(lease)
            onResult(lease)
            return
        }
        waiters[lease] = onResult
        val timeout = if (forHeartbeat) 2_000L else BIND_TIMEOUT_MS
        main.postDelayed({
            synchronized(this@BoothNetwork) {
                val pending = waiters.remove(lease)
                if (pending != null) {
                    releaseIfIdle(context)
                    pending(null)
                }
            }
        }, timeout)
        if (callback != null) return

        val cm = context.getSystemService(ConnectivityManager::class.java)
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                synchronized(this@BoothNetwork) {
                    if (callback !== this || !cm.bindProcessToNetwork(network)) return
                    this@BoothNetwork.network = network
                    val pending = waiters.toMap()
                    waiters.clear()
                    leases.addAll(pending.keys)
                    pending.forEach { (id, waiter) -> waiter(id) }
                }
            }

            override fun onLost(network: Network) {
                synchronized(this@BoothNetwork) {
                    if (callback !== this || this@BoothNetwork.network != network) return
                    // Keep existing leases on the lost network until Wi-Fi
                    // returns or all holders release. Never fall back to cellular.
                    this@BoothNetwork.network = null
                }
            }
        }
        callback = cb
        try {
            cm.registerNetworkCallback(request, cb)
        } catch (_: Exception) {
            callback = null
            waiters.remove(lease)?.invoke(null)
        }
    }

    @Synchronized
    fun unbind(context: Context, lease: Int) {
        leases.remove(lease)
        releaseIfIdle(context)
    }

    private fun releaseIfIdle(context: Context) {
        if (leases.isNotEmpty() || waiters.isNotEmpty()) return
        val cm = context.getSystemService(ConnectivityManager::class.java)
        callback?.let { active ->
            callback = null
            cm.bindProcessToNetwork(null)
            try {
                cm.unregisterNetworkCallback(active)
            } catch (_: Exception) {
            }
        }
        network = null
    }
}
