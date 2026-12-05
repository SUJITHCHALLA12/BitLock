package com.sujithchalla.bitlock

import android.content.Intent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Main activity. Hosts the `bitlock/security` method channel used by
 * the Dart `SecureScreen` widget to toggle FLAG_SECURE while
 * controlled-viewing screens are visible, so those screens block
 * supported capture paths (screenshots / screen recording on
 * standard Android). FLAG_SECURE does not stop rooted devices or an
 * external camera, and no UI copy claims otherwise.
 *
 * Also hosts the `bitlock/deep_links` channel: the manifest declares
 * a VIEW intent filter for `bitlock://share/<token>`, and this
 * activity hands the raw link string to Dart, which validates its
 * shape and routes it to the Received tab. Opening a link never
 * grants access by itself; redemption remains a separate,
 * server-checked step in the app.
 */
class MainActivity : FlutterActivity() {
    private var deepLinkChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bitlock/security")
            .setMethodCallHandler { call, result ->
                if (call.method == "setFlagSecure") {
                    val on = call.arguments as? Boolean ?: false
                    runOnUiThread {
                        if (on) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        val links = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "bitlock/deep_links",
        )
        deepLinkChannel = links
        links.setMethodCallHandler { call, result ->
            if (call.method == "getInitialLink") {
                result.success(intent?.dataString)
            } else {
                result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val link = intent.dataString
        if (link != null) {
            deepLinkChannel?.invokeMethod("onLink", link)
        }
    }
}
