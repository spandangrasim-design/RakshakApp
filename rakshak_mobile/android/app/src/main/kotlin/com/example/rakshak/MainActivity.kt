package com.example.rakshak

import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // Selfie light: full screen brightness for this app's window only. No permission needed.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "rakshak/screen_light")
            .setMethodCallHandler { call, result ->
                if (call.method == "setBright") {
                    val attributes = window.attributes
                    attributes.screenBrightness = if (call.arguments == true) {
                        WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_FULL
                    } else {
                        WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                    }
                    window.attributes = attributes
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
    }
}
