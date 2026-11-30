package com.fotoshare.fotoshare_saver

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Boot and app update. Re-arms the start alarms (alarms do not survive a
 * reboot). Starts the capture service only if a window is open now or uploads
 * are still waiting, so an idle phone stays idle.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val relevant = action == Intent.ACTION_BOOT_COMPLETED ||
            action == Intent.ACTION_MY_PACKAGE_REPLACED
        if (!relevant) return
        val (windowOpen, pending) = EventAlarms.restore(context)
        if (windowOpen || pending) CaptureLauncher.start(context)
    }
}
