package com.fotoshare.fotoshare_saver

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        SaverChannel.attach(flutterEngine.dartExecutor.binaryMessenger, applicationContext)
    }
}
