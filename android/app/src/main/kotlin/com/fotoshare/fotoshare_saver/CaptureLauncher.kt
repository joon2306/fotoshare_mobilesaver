package com.fotoshare.fotoshare_saver

import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import com.pravera.flutter_foreground_task.models.ForegroundServiceAction
import com.pravera.flutter_foreground_task.models.ForegroundServiceStatus
import com.pravera.flutter_foreground_task.models.ForegroundTaskData
import com.pravera.flutter_foreground_task.service.ForegroundService

/**
 * Starts the capture service without Dart. The plugin stores the Dart entry
 * point and notification settings the first time the app starts the service,
 * and reuses them here. Alarms and boot both start the service this way.
 */
object CaptureLauncher {
    private const val TAG = "CaptureLauncher"

    fun start(context: Context) {
        if (ForegroundService.isRunningServiceState.value) return
        // The first start must come from Dart (the screen primes it). Without
        // a saved entry point there is nothing for the service to run.
        if (ForegroundTaskData.getData(context).callbackHandle == null) {
            Log.w(TAG, "Capture service has not been started from Dart yet; skipping.")
            return
        }
        try {
            ForegroundServiceStatus.setData(context, ForegroundServiceAction.REBOOT)
            val intent = Intent(context, ForegroundService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        } catch (e: Exception) {
            // Android can refuse a background start (e.g. without exact-alarm
            // or battery exemption). The next alarm or boot tries again, and
            // the catch-up scan covers the gap.
            Log.e(TAG, "Could not start the capture service", e)
        }
    }
}
