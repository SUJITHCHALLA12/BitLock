package com.sujithchalla.bitlock

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.StatFs
import android.provider.OpenableColumns
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.view.WindowManager
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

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
 *
 * And the `bitlock/biometric` channel (format v2, issue #12): the
 * vault DEK wrapped by an Android Keystore AES-256-GCM key that
 * requires a fresh strong-biometric authentication for every use.
 * Both enrolment (encrypt) and unlock (decrypt) run a
 * BiometricPrompt with a CryptoObject, so the biometric check
 * authorises the cryptographic operation itself, never a boolean
 * gate in front of a readable secret. The key is invalidated when
 * biometric enrolment changes; that surfaces to Dart as the
 * `invalidated` error code so the app can wipe the blob and fall
 * back to the vault password. The vault password never crosses
 * this channel and is never stored.
 */
class MainActivity : FlutterFragmentActivity() {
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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bitlock/biometric")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> result.success(biometricAvailable())
                    "enroll" -> {
                        val dek = call.argument<ByteArray>("dek")
                        val vaultId = call.argument<ByteArray>("vaultId")
                        if (dek == null || vaultId == null) {
                            result.error("bad_args", "Missing enrolment data", null)
                        } else {
                            enrollBiometric(dek, vaultId, result)
                        }
                    }
                    "unlock" -> {
                        val blob = call.argument<ByteArray>("blob")
                        val vaultId = call.argument<ByteArray>("vaultId")
                        if (blob == null || vaultId == null) {
                            result.error("bad_args", "Missing unlock data", null)
                        } else {
                            unlockBiometric(blob, vaultId, result)
                        }
                    }
                    "disable" -> {
                        deleteBiometricKey()
                        result.success(null)
                    }
                    "freeSpace" -> result.success(freeSpaceBytes())
                    else -> result.notImplemented()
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

    // ------------------------------------------------------------------
    // Biometric vault-DEK wrapper (format v2)
    // ------------------------------------------------------------------

    private fun biometricAvailable(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            return false
        }
        val manager = BiometricManager.from(this)
        return manager.canAuthenticate(
            BiometricManager.Authenticators.BIOMETRIC_STRONG,
        ) == BiometricManager.BIOMETRIC_SUCCESS
    }

    /**
     * Creates a fresh Keystore key and, after a biometric prompt
     * authorises the encrypt operation, returns
     * `iv[12] || ciphertext || tag[16]` wrapping [dek] with
     * `ASCII("VAULT-DEK-BIO") || 0x02 || vaultId` as AAD.
     */
    private fun enrollBiometric(
        dek: ByteArray,
        vaultId: ByteArray,
        result: MethodChannel.Result,
    ) {
        if (!biometricAvailable()) {
            result.success(null)
            return
        }
        try {
            deleteBiometricKey()
            val key = generateBiometricKey()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key)
            showBiometricPrompt(
                cipher,
                onSuccess = { authorised ->
                    try {
                        authorised.updateAAD(biometricAad(vaultId))
                        val wrapped = authorised.doFinal(dek)
                        result.success(authorised.iv + wrapped)
                    } catch (e: Exception) {
                        deleteBiometricKey()
                        result.success(null)
                    }
                },
                onFailure = {
                    deleteBiometricKey()
                    result.success(null)
                },
            )
        } catch (e: Exception) {
            result.success(null)
        }
    }

    /**
     * After a biometric prompt authorises the decrypt operation,
     * unwraps [blob] and returns the vault DEK. A permanently
     * invalidated key (biometric enrolment changed) is reported
     * with the `invalidated` error code; every other failure is a
     * plain null so the UI falls back to the password generically.
     */
    private fun unlockBiometric(
        blob: ByteArray,
        vaultId: ByteArray,
        result: MethodChannel.Result,
    ) {
        if (blob.size <= 12 + 16) {
            result.success(null)
            return
        }
        try {
            val key = loadBiometricKey() ?: run {
                result.error("invalidated", "Biometric key is gone", null)
                return
            }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                key,
                GCMParameterSpec(128, blob.copyOfRange(0, 12)),
            )
            showBiometricPrompt(
                cipher,
                onSuccess = { authorised ->
                    try {
                        authorised.updateAAD(biometricAad(vaultId))
                        result.success(
                            authorised.doFinal(blob.copyOfRange(12, blob.size)),
                        )
                    } catch (e: Exception) {
                        result.success(null)
                    }
                },
                onFailure = { result.success(null) },
            )
        } catch (e: KeyPermanentlyInvalidatedException) {
            result.error("invalidated", "Biometric key invalidated", null)
        } catch (e: Exception) {
            result.success(null)
        }
    }

    private fun showBiometricPrompt(
        cipher: Cipher,
        onSuccess: (Cipher) -> Unit,
        onFailure: () -> Unit,
    ) {
        val prompt = BiometricPrompt(
            this,
            ContextCompat.getMainExecutor(this),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(
                    authResult: BiometricPrompt.AuthenticationResult,
                ) {
                    val authorised = authResult.cryptoObject?.cipher
                    if (authorised == null) {
                        onFailure()
                    } else {
                        onSuccess(authorised)
                    }
                }

                override fun onAuthenticationError(
                    errorCode: Int,
                    errString: CharSequence,
                ) {
                    onFailure()
                }
            },
        )
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle("BitLock")
            .setSubtitle("Confirm it's you to use biometric unlock")
            .setNegativeButtonText("Use password")
            .setAllowedAuthenticators(
                BiometricManager.Authenticators.BIOMETRIC_STRONG,
            )
            .build()
        prompt.authenticate(info, BiometricPrompt.CryptoObject(cipher))
    }

    private fun biometricAad(vaultId: ByteArray): ByteArray =
        "VAULT-DEK-BIO".toByteArray(Charsets.US_ASCII) +
            byteArrayOf(2) +
            vaultId

    private fun generateBiometricKey(): SecretKey {
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            "AndroidKeyStore",
        )
        fun spec(strongBox: Boolean): KeyGenParameterSpec {
            val builder = KeyGenParameterSpec.Builder(
                BIOMETRIC_KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setUserAuthenticationRequired(true)
                .setInvalidatedByBiometricEnrollment(true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                builder.setUserAuthenticationParameters(
                    0,
                    KeyProperties.AUTH_BIOMETRIC_STRONG,
                )
            }
            if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                builder.setIsStrongBoxBacked(true)
            }
            return builder.build()
        }
        // StrongBox preferred; TEE fallback is still hardware-backed
        // on devices without a secure element. A software key is
        // never requested.
        try {
            generator.init(spec(strongBox = true))
            return generator.generateKey()
        } catch (e: StrongBoxUnavailableException) {
            generator.init(spec(strongBox = false))
            return generator.generateKey()
        }
    }

    private fun loadBiometricKey(): SecretKey? {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        return keyStore.getKey(BIOMETRIC_KEY_ALIAS, null) as? SecretKey
    }

    private fun deleteBiometricKey() {
        try {
            val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (keyStore.containsAlias(BIOMETRIC_KEY_ALIAS)) {
                keyStore.deleteEntry(BIOMETRIC_KEY_ALIAS)
            }
        } catch (e: Exception) {
            // Best effort; a leftover key without its blob wraps
            // nothing reachable.
        }
    }

    private fun freeSpaceBytes(): Long? = try {
        StatFs(filesDir.absolutePath).availableBytes
    } catch (e: Exception) {
        null
    }

    // ------------------------------------------------------------------
    // Incoming share packages
    // ------------------------------------------------------------------

    /**
     * If [intent] carries a file (ACTION_VIEW data or an
     * ACTION_SEND stream), copies it into the cache directory and
     * returns the local path; otherwise returns null. The copy is
     * the only processing done here — Dart screens and redeems.
     */
    private fun copyIncomingFile(intent: Intent?): String? {
        if (intent == null) {
            return null;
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

    companion object {
        private const val BIOMETRIC_KEY_ALIAS = "bitlock_biometric_wrap_v2"
    }
}
