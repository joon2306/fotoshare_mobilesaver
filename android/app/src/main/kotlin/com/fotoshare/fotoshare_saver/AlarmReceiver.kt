package com.fotoshare.fotoshare_saver

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Fired by an event's start alarm. Starts the capture service. */
class AlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != EventAlarms.ACTION_START) return
        CaptureLauncher.start(context)
    }
}
