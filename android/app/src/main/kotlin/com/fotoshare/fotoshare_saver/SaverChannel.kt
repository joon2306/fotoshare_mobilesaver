package com.fotoshare.fotoshare_saver

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The platform channel used by Dart. It is registered on two engines: the
 * app's activity engine and the capture service's engine. Both call the same
 * native code, so Wi-Fi binding and alarms work from either.
 */
object SaverChannel {
    const val NAME = "com.fotoshare.saver/platform"
    private val main = Handler(Looper.getMainLooper())

    fun attach(messenger: BinaryMessenger, context: Context) {
        val app = context.applicationContext
        MethodChannel(messenger, NAME).setMethodCallHandler { call, result ->
            when (call.method) {
                "bindBoothWifi" -> BoothNetwork.bind(app, call.argument<Boolean>("heartbeat") == true) { lease ->
                    main.post { result.success(lease) }
                }
                "unbindBoothWifi" -> {
                    call.argument<Int>("lease")?.let { BoothNetwork.unbind(app, it) }
                    result.success(true)
                }
                "discoverServer" -> {
                    val expected = call.argument<String>("serverId")
                    if (expected.isNullOrEmpty()) result.success(null)
                    else discoverServer(app, expected) { address -> result.success(address) }
                }
                "appVersion" -> result.success(appVersion(app))
                "syncSchedule" -> {
                    @Suppress("UNCHECKED_CAST")
                    val events = call.argument<List<Map<String, Any?>>>("events") ?: emptyList()
                    val pending = call.argument<Boolean>("pendingWork") ?: false
                    EventAlarms.sync(app, events, pending)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun appVersion(context: Context): String {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        val code = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
        return "${info.versionName}+$code"
    }

    /** Resolves one service at a time for Android versions that require it. */
    @Suppress("DEPRECATION")
    private fun discoverServer(context: Context, expected: String, done: (String?) -> Unit) {
        val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
        var finished = false
        var resolving = false
        val candidates = ArrayDeque<NsdServiceInfo>()
        lateinit var listener: NsdManager.DiscoveryListener

        fun finish(address: String?) {
            if (finished) return
            finished = true
            try {
                nsd.stopServiceDiscovery(listener)
            } catch (_: Exception) {
            }
            done(address)
        }

        fun resolveNext() {
            if (finished || resolving || candidates.isEmpty()) return
            val candidate = candidates.removeFirst()
            resolving = true
            try {
                nsd.resolveService(candidate, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(service: NsdServiceInfo, code: Int) {
                        main.post {
                            resolving = false
                            resolveNext()
                        }
                    }

                    override fun onServiceResolved(service: NsdServiceInfo) {
                        main.post {
                            resolving = false
                            val id = service.attributes["id"]?.toString(Charsets.UTF_8)
                            val host = service.host?.hostAddress
                            if (id == expected && host != null && !host.contains(":") && service.port > 0) {
                                finish("http://$host:${service.port}")
                            } else resolveNext()
                        }
                    }
                })
            } catch (_: Exception) {
                resolving = false
                main.post { resolveNext() }
            }
        }

        listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}

            override fun onServiceFound(info: NsdServiceInfo) {
                if (!info.serviceType.contains("_fotoshare._tcp")) return
                main.post {
                    if (!finished) {
                        candidates.add(info)
                        resolveNext()
                    }
                }
            }

            override fun onServiceLost(info: NsdServiceInfo) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, code: Int) {
                main.post { finish(null) }
            }
            override fun onStopDiscoveryFailed(serviceType: String, code: Int) {}
        }

        try {
            nsd.discoverServices("_fotoshare._tcp.", NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (_: Exception) {
            finish(null)
            return
        }
        main.postDelayed({ finish(null) }, 5000)
    }
}
