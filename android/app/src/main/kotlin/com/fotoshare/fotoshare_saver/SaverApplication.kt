package com.fotoshare.fotoshare_saver

import android.app.Application
import com.pravera.flutter_foreground_task.FlutterForegroundTaskLifecycleListener
import com.pravera.flutter_foreground_task.FlutterForegroundTaskPlugin
import com.pravera.flutter_foreground_task.FlutterForegroundTaskStarter
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugins.GeneratedPluginRegistrant

/**
 * Runs before any activity or service. The foreground task (capture service)
 * creates its own Flutter engine, and that engine needs every plugin and our
 * platform channel registered. The listener below does that for each new
 * engine the service creates.
 */
class SaverApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        FlutterForegroundTaskPlugin.addTaskLifecycleListener(object : FlutterForegroundTaskLifecycleListener {
            override fun onEngineCreate(flutterEngine: FlutterEngine?) {
                if (flutterEngine == null) return
                GeneratedPluginRegistrant.registerWith(flutterEngine)
                SaverChannel.attach(flutterEngine.dartExecutor.binaryMessenger, applicationContext)
            }

            override fun onTaskStart(starter: FlutterForegroundTaskStarter) {}
            override fun onTaskRepeatEvent() {}
            override fun onTaskDestroy() {}
            override fun onEngineWillDestroy() {}
        })
    }
}
