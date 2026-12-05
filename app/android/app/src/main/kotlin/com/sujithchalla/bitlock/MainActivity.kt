package com.sujithchalla.bitlock

import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

/**
 * Main activity. Hosts the `bitlock/security` method channel used by
 * the Dart `SecureScreen` widget to toggle FLAG_SECURE while
 * controlled-viewing screens are visible, so those screens block
 * supported capture paths (screenshots / screen recording on
 * standard Android). FLAG_SECURE does not stop rooted devices or an
 * external camera, and no UI copy claims otherwise.
 *
 * Also hosts the `bitlock/deep_links` channel: the manifest declares
 * VIEW intent filters for `bitlock://share/<token>` and for the
 * https share landing URL, and this activity hands the raw link
 * string to Dart, which validates its shape and routes it to the
 * Received tab. Opening a link never grants access by itself;
 * redemption remains a separate, user-confirmed step in the app.
 *
 * And the `bitlock/incoming_files` channel: the manifest declares
 * VIEW/SEND filters for `application/octet-stream` so a `.bitlock`
 * package attached in a messaging app can be opened with BitLock
 * (Android cannot filter content URIs by extension, so the generic
 * binary type is what can be declared). This activity copies the
 * incoming stream into the app's cache directory and hands Dart the
 * resulting path; Dart screens the container header and routes the
 * file to the Received tab. URIs and file contents are never logged.
 */
class MainActivity : FlutterActivity() {
    private var deepLinkChannel: MethodChannel? = null
    private var incomingFileChannel: MethodChannel? = null
    private var pendingIncomingFile: String? = null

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
        val files = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "bitlock/incoming_files",
        )
        incomingFileChannel = files
        files.setMethodCallHandler { call, result ->
            if (call.method == "getInitialFile") {
                val pending = pendingIncomingFile ?: copyIncomingFile(intent)
                pendingIncomingFile = pending
                result.success(pending)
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
        val path = copyIncomingFile(intent)
        if (path != null) {
            pendingIncomingFile = path
            incomingFileChannel?.invokeMethod("onFile", path)
        }
    }

    /**
     * If [intent] carries a file (ACTION_VIEW data or an
     * ACTION_SEND stream), copies it into the cache directory and
     * returns the local path; otherwise returns null. The copy is
     * the only processing done here — Dart screens and redeems.
     */
    private fun copyIncomingFile(intent: Intent?): String? {
        if (intent == null) {
            return null
        }
        val uri: Uri? = when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> intent.getParcelableExtra(Intent.EXTRA_STREAM)
            else -> null
        }
        if (uri == null) {
            return null
        }
        return try {
            val dir = File(cacheDir, "bitlock-incoming").apply { mkdirs() }
            val dest = File(dir, displayNameFor(uri))
            contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(dest).use { output -> input.copyTo(output) }
            } ?: return null
            dest.absolutePath
        } catch (e: Exception) {
            null
        }
    }

    /**
     * A filesystem-safe version of the incoming file's display
     * name, or a neutral fallback. The name is only a label for
     * the cache copy; nothing in the app trusts it.
     */
    private fun displayNameFor(uri: Uri): String {
        var name: String? = null
        try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0 && cursor.moveToFirst()) {
                    name = cursor.getString(index)
                }
            }
        } catch (e: Exception) {
            name = null
        }
        val cleaned = (name ?: "shared-package.bitlock")
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .trimStart('.')
        return cleaned.ifEmpty { "shared-package.bitlock" }
    }
}
