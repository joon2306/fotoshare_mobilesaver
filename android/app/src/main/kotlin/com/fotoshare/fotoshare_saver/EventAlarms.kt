package com.fotoshare.fotoshare_saver

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

/**
 * One start alarm per upcoming event window. Alarms are keyed by the event's
 * id, never its name, so renaming an event does not orphan its alarm. The
 * window list is also stored so boot can re-arm alarms without Dart running.
 */
object EventAlarms {
    const val ACTION_START = "com.fotoshare.fotoshare_saver.START_WINDOW"
    private const val PREFS = "saver_native"
    private const val KEY_WINDOWS = "windows"
    private const val KEY_PENDING = "pendingWork"

    data class Window(val id: String, val startMillis: Long, val endMillis: Long)

    /**
     * Stores every window that has not ended, arms an alarm for each window
     * that has not started, and cancels alarms for windows that were removed
     * or moved.
     */
    fun sync(context: Context, events: List<Map<String, Any?>>, pendingWork: Boolean) {
        val windows = events.mapNotNull { e ->
            val id = e["id"] as? String ?: return@mapNotNull null
            val start = (e["startMillis"] as? Number)?.toLong() ?: return@mapNotNull null
            val end = (e["endMillis"] as? Number)?.toLong() ?: return@mapNotNull null
            Window(id, start, end)
        }
        val now = System.currentTimeMillis()
        for (old in load(context)) {
            val unchanged = windows.any { it.id == old.id && it.startMillis == old.startMillis }
            if (!unchanged) cancelStart(context, old.id)
        }
        for (w in windows) {
            if (w.startMillis > now) armStart(context, w)
        }
        save(context, windows, pendingWork)
    }

    /**
     * Boot and app update: re-arm the alarms for windows that have not started.
     * Returns (a window is open now, uploads are still pending).
     */
    fun restore(context: Context): Pair<Boolean, Boolean> {
        val now = System.currentTimeMillis()
        val (windows, pending) = loadAll(context)
        val live = windows.filter { it.endMillis > now }
        for (w in live) {
            if (w.startMillis > now) armStart(context, w)
        }
        val open = live.any { now >= it.startMillis }
        return open to pending
    }

    private fun armStart(context: Context, w: Window) {
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = startIntent(context, w.id, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            ?: return
        // Exact alarms are needed for the start time. Without the permission
        // the start may be a few minutes late; the catch-up scan still covers it.
        if (Build.VERSION.SDK_INT < 31 || alarms.canScheduleExactAlarms()) {
            alarms.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, w.startMillis, pi)
        } else {
            alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, w.startMillis, pi)
        }
    }

    private fun cancelStart(context: Context, id: String) {
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = startIntent(context, id, PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE) ?: return
        alarms.cancel(pi)
        pi.cancel()
    }

    private fun startIntent(context: Context, id: String, flags: Int): PendingIntent? {
        val intent = Intent(context, AlarmReceiver::class.java)
            .setAction(ACTION_START)
            .putExtra("eventId", id)
        return PendingIntent.getBroadcast(context, id.hashCode(), intent, flags)
    }

    private fun save(context: Context, windows: List<Window>, pending: Boolean) {
        val array = JSONArray()
        for (w in windows) {
            array.put(JSONObject().put("id", w.id).put("start", w.startMillis).put("end", w.endMillis))
        }
        prefs(context).edit()
            .putString(KEY_WINDOWS, array.toString())
            .putBoolean(KEY_PENDING, pending)
            .apply()
    }

    private fun load(context: Context): List<Window> = loadAll(context).first

    private fun loadAll(context: Context): Pair<List<Window>, Boolean> {
        val prefs = prefs(context)
        val pending = prefs.getBoolean(KEY_PENDING, false)
        val windows = try {
            val array = JSONArray(prefs.getString(KEY_WINDOWS, "[]") ?: "[]")
            (0 until array.length()).map {
                val o = array.getJSONObject(it)
                Window(o.getString("id"), o.getLong("start"), o.getLong("end"))
            }
        } catch (_: Exception) {
            emptyList()
        }
        return windows to pending
    }

    private fun prefs(context: Context) =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
}
