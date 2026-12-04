package com.hiddify.hiddify.bg
import android.util.Log

import com.hiddify.hiddify.Settings
import android.content.Intent
import android.content.pm.PackageManager.NameNotFoundException
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.IBinder
import android.os.ParcelFileDescriptor
import com.hiddify.core.libbox.Libbox
import com.hiddify.core.libbox.Notification
import com.hiddify.hiddify.constant.PerAppProxyMode
import com.hiddify.hiddify.ktx.toIpPrefix
import com.hiddify.core.libbox.TunOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext

class VPNService : VpnService(), PlatformInterfaceWrapper {

    companion object {
        private const val TAG = "A/VPNService"

        /** The running service, so the app can read its always-on and lockdown (kill switch) state. */
        @Volatile
        var current: VPNService? = null

        /**
         * Build-117: the apps the Gemini app's answer depends on. The Gemini app is a shell: its
         * requests and its region check go through the Google app and Play services (one uid with
         * the services framework); Chrome and WebView open gemini.google.com. In the Gemini mode
         * they always go through the tunnel, whatever «Мимо VPN» or the per-app lists say.
         */
        val GOOGLE_PACKAGES = listOf(
            "com.google.android.apps.bard",
            "com.google.android.googlequicksearchbox",
            "com.google.android.gms",
            "com.google.android.gsf",
            "com.android.vending",
            "com.android.chrome",
            "com.google.android.webview",
        )

        /** Build-117: how the last tunnel was set up (for «Проверка телефона» and the check log). */
        @Volatile
        var lastRouting: Map<String, Any> = emptyMap()
    }

    private val service = BoxService(this, this)

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        current = this
        return service.onStartCommand()
    }

    override fun onBind(intent: Intent): IBinder {
        val binder = super.onBind(intent)
        if (binder != null) {
            return binder
        }
        return service.onBind(intent)
    }

    override fun onDestroy() {
        if (current === this) current = null
        service.onDestroy()
    }

    override fun onRevoke() {
        runBlocking {
            withContext(Dispatchers.Main) {
                service.onRevoke()
            }
        }
    }

    override fun autoDetectInterfaceControl(fd: Int) {
        protect(fd)
    }

    var systemProxyAvailable = false
    var systemProxyEnabled = false
    /** Adds [packageName] to the allow list; false when it was not added (Happify itself, or not installed). */
    fun addIncludePackage(builder: Builder, packageName: String): Boolean {
        if (packageName == this.packageName) {
            Log.d("VpnService","Cannot include myself: $packageName")
            return false
        }
        return try {
            Log.d("VpnService","Including $packageName")
            builder.addAllowedApplication(packageName)
            true
        } catch (e: NameNotFoundException) {
            false
        }
    }

    /**
     * The allow list of [requested] apps without the «Мимо VPN» ones. When nothing is left on it
     * (every listed app bypasses the VPN, or none is installed), only Happify itself is allowed:
     * an empty allow list would send every app through the VPN, and the full list would put the
     * bypassed apps back into it.
     */
    fun addIncludeList(builder: Builder, requested: List<String>, bypass: Set<String>) {
        var added = 0
        for (app in requested) {
            if (app.isBlank() || app in bypass) continue
            if (addIncludePackage(builder, app)) added++
        }
        if (added > 0) return
        try {
            Log.d("VpnService", "No listed app goes through the VPN: only $packageName is allowed")
            builder.addAllowedApplication(packageName)
        } catch (e: NameNotFoundException) {
        }
    }

    fun addExcludePackage(builder: Builder, packageName: String) {
        try {     
            Log.d("VpnService","Excluding $packageName")
            builder.addDisallowedApplication(packageName)
        } catch (e: NameNotFoundException) {
        }
    }

    override fun openTun(options: TunOptions): Int {
        var hasPermission = false
        for (i in 0 until 20) {
            if (prepare(this) != null) {
                Log.w("VPN", "android: missing vpn permission")
            } else {
                hasPermission = true
                break
            }
            Thread.sleep(50)
        }

        if (!hasPermission) {
             error("android: missing vpn permission")
    }
//        service.fileDescriptor?.close()

        val builder = Builder()
            .setSession("hiddify")
            .setMtu(options.mtu)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }

        val inet4Address = options.inet4Address
        while (inet4Address.hasNext()) {
            val address = inet4Address.next()
            builder.addAddress(address.address(), address.prefix())
        }

        val inet6Address = options.inet6Address
        while (inet6Address.hasNext()) {
            val address = inet6Address.next()
            builder.addAddress(address.address(), address.prefix())
        }

        // build-117: the Gemini mode (see GOOGLE_PACKAGES and the IPv6 route below)
        val geminiMode = Settings.happifyGeminiMode
        val google = if (geminiMode) GOOGLE_PACKAGES.toSet() else emptySet()
        var v6Routed = false
        var v6Blackholed = false
        var routingMode = "all"
        val listed = mutableSetOf<String>()

        if (options.autoRoute) {
            if (options.dnsMode.value != Libbox.DNSModeDisabled) {
                val dnsServerAddress = options.dnsServerAddress
                while (dnsServerAddress.hasNext()) {
                    builder.addDnsServer(dnsServerAddress.next())
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val inet4RouteAddress = options.inet4RouteAddress
                if (inet4RouteAddress.hasNext()) {
                    while (inet4RouteAddress.hasNext()) {
                        builder.addRoute(inet4RouteAddress.next().toIpPrefix())
                    }
                } else {
                    builder.addRoute("0.0.0.0", 0)
                }

                val inet6RouteAddress = options.inet6RouteAddress
                if (inet6RouteAddress.hasNext()) {
                    while (inet6RouteAddress.hasNext()) {
                        builder.addRoute(inet6RouteAddress.next().toIpPrefix())
                    }
                } else {
                    builder.addRoute("::", 0)
                }
                v6Routed = true

                val inet4RouteExcludeAddress = options.inet4RouteExcludeAddress
                while (inet4RouteExcludeAddress.hasNext()) {
                    builder.excludeRoute(inet4RouteExcludeAddress.next().toIpPrefix())
                }

                val inet6RouteExcludeAddress = options.inet6RouteExcludeAddress
                while (inet6RouteExcludeAddress.hasNext()) {
                    builder.excludeRoute(inet6RouteExcludeAddress.next().toIpPrefix())
                }
            } else {
                val inet4RouteAddress = options.inet4RouteRange
                if (inet4RouteAddress.hasNext()) {
                    while (inet4RouteAddress.hasNext()) {
                        val address = inet4RouteAddress.next()
                        builder.addRoute(address.address(), address.prefix())
                    }
                }

                val inet6RouteAddress = options.inet6RouteRange
                if (inet6RouteAddress.hasNext()) {
                    v6Routed = true
                    while (inet6RouteAddress.hasNext()) {
                        val address = inet6RouteAddress.next()
                        builder.addRoute(address.address(), address.prefix())
                    }
                }
            }

            // Build-117: with IPv4 only (the Gemini mode) the core asks for no IPv6 route. Below
            // Android 13 that left IPv6 OUTSIDE the tunnel: an app with an IPv6 address for Google
            // (Private DNS answers AAAA) went straight out over Wi-Fi / mobile with the phone's own,
            // Russian address — the Gemini app said «недоступен в вашем регионе (1060)» while the
            // check, over the server's IPv4, said OK. Now every IPv6 packet enters the tunnel, where
            // the IPv4-only core drops it, and the apps fall back to IPv4 through the server.
            if (geminiMode && !v6Routed) {
                builder.addRoute("::", 0)
                v6Routed = true
                v6Blackholed = true
                Log.i("VpnService", "Gemini mode: IPv6 routed into the tunnel (dropped there), no leak")
            }

            // Happify «Мимо VPN»: these apps stay out of the tunnel whatever the per-app settings say.
            // Android takes either an allow list or a deny list, never both: with an allow list they
            // are left out of it; otherwise they join the deny list.
            // Build-117: in the Gemini mode Google's apps are never left out (GOOGLE_PACKAGES).
            val bypass = Settings.happifyBypassApps.toSet() - google
            if (Settings.perAppProxyEnabled) {
                val appList = Settings.perAppProxyList.filter { it.isNotBlank() }
                if (Settings.perAppProxyMode == PerAppProxyMode.INCLUDE) {
                    routingMode = "include"
                    val wanted = (appList + google).distinct()
                    listed += wanted.filter { it !in bypass }
                    addIncludeList(builder, wanted, bypass)
//                    addIncludePackage(builder,packageName)
                } else {
                    routingMode = "exclude"
                    (appList + bypass).distinct().filter { it !in google }.forEach {
                        listed += it
                        addExcludePackage(builder,it)
                    }
                    addExcludePackage(builder,packageName)
                }
            } else {
                val includePackage = options.includePackage
                if (includePackage.hasNext()) {
                    routingMode = "include"
                    val included = mutableListOf<String>()
                    while (includePackage.hasNext()) {
                        included.add(includePackage.next())
                    }
                    val wanted = (included + google).distinct()
                    listed += wanted.filter { it !in bypass }
                    addIncludeList(builder, wanted, bypass)
                    //                    addIncludePackage(builder,packageName)
                }else {
                    routingMode = "exclude"
                    val excludePackage = options.excludePackage
                    if (excludePackage.hasNext()) {
                        while (excludePackage.hasNext()) {
                            val pkg = excludePackage.next()
                            if (pkg in google) continue
                            listed += pkg
                            addExcludePackage(builder, pkg)
                        }
                    }
                    bypass.forEach {
                        listed += it
                        addExcludePackage(builder, it)
                    }

                    addExcludePackage(builder, packageName)
                }
                
            }
        }

        if (options.isHTTPProxyEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            systemProxyAvailable = true
            systemProxyEnabled = Settings.systemProxyEnabled
            if (systemProxyEnabled) builder.setHttpProxy(
                ProxyInfo.buildDirectProxy(
                    options.httpProxyServer, options.httpProxyServerPort
                )
            )
        } else {
            systemProxyAvailable = false
            systemProxyEnabled = false
        }

        val pfd = builder.establish() ?: error("android: the application is not prepared or is revoked")
        // build-117: what the Gemini app's traffic gets — logged and kept for «Проверка телефона»
        val inTunnel = GOOGLE_PACKAGES.associateWith { pkg ->
            when (routingMode) {
                "include" -> pkg in listed
                "exclude" -> pkg !in listed
                else -> true
            }
        }
        lastRouting = mapOf(
            "gemini_mode" to geminiMode,
            "mode" to routingMode,
            "v6_routed" to v6Routed,
            "v6_blackholed" to v6Blackholed,
            "sdk" to Build.VERSION.SDK_INT,
            "in_tunnel" to inTunnel,
            "at" to System.currentTimeMillis(),
        )
        Log.i(
            "VpnService",
            "tunnel: gemini=$geminiMode mode=$routingMode v6Routed=$v6Routed sdk=${Build.VERSION.SDK_INT} google apps: " +
                inTunnel.entries.joinToString { "${it.key.substringAfterLast('.')}=${if (it.value) "VPN" else "BYPASS"}" }
        )
        service.fileDescriptor = pfd
        return pfd.fd
    }

//    override fun writeLog(message: String) = service.writeLog(message)

    override fun sendNotification(notification: Notification) {
//        service.sendNotification(notification)
    }

    override fun cancelNotification(identifier: String, typeID: Int) = service.cancelNotification(identifier, typeID)
}