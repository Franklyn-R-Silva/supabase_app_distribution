package com.devfrs.supabase_app_distribution

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.util.concurrent.Executors

/**
 * Installs the app's own update through a [PackageInstaller] session.
 *
 * Not `ACTION_VIEW` on a FileProvider URI, as most OTA plugins do: that always
 * shows the system confirmation. A session with `USER_ACTION_NOT_REQUIRED`
 * updates silently on Android 12+ when all of these hold, and quietly falls
 * back to the confirmation when one is missing:
 *  - the user allowed "Install unknown apps" for this app (no code can grant
 *    it; `adb shell appops set <application id> REQUEST_INSTALL_PACKAGES allow`
 *    or a device owner can);
 *  - `UPDATE_PACKAGES_WITHOUT_USER_ACTION` is declared (this plugin does);
 *  - the app updates itself and its targetSdk is above a floor that rises with
 *    each Android release (lowering targetSdk brings the dialog back, no error);
 *  - the APK is signed with the same key, or Android refuses it outright.
 */
class SupabaseAppDistributionPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener {

    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private var activity: ActivityPluginBinding? = null
    private var pendingSettings: MethodChannel.Result? = null
    private var pendingInstall: MethodChannel.Result? = null
    private var statusReceiver: BroadcastReceiver? = null

    // Set on the worker thread, read by the receiver on the main thread.
    @Volatile
    private var sessionId = NO_SESSION
    private val main = Handler(Looper.getMainLooper())

    // Copying an APK of tens of MB into the session on the UI thread is an ANR.
    private val worker = Executors.newSingleThreadExecutor()

    private val statusAction get() = "${context.packageName}.supabase_app_distribution.INSTALL_STATUS"

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "supabase_app_distribution")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        // No receiver, no answer: fail the call instead of leaving Dart waiting.
        finishInstall("INTERRUPTED", "The app stopped before the installer answered.")
        statusReceiver?.let { context.unregisterReceiver(it) }
        statusReceiver = null
        worker.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "appInfo" -> result.success(appInfo())
            "canRequestInstalls" -> result.success(canRequestInstalls())
            "openInstallSettings" -> openInstallSettings(result)
            "install" -> install(call.argument<String>("path"), result)
            else -> result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun appInfo(): Map<String, Any> {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        val build = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
        return mapOf(
            "packageName" to context.packageName,
            "build" to build,
            "cacheDir" to context.cacheDir.path,
        )
    }

    // Before Android 8 the manifest permission was enough.
    private fun canRequestInstalls(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
            context.packageManager.canRequestPackageInstalls()

    private fun openInstallSettings(result: MethodChannel.Result) {
        val binding = activity
        if (canRequestInstalls() || binding == null) {
            result.success(canRequestInstalls())
            return
        }
        pendingSettings?.success(canRequestInstalls())
        pendingSettings = result
        // For a result: without the return the app cannot know when to look again.
        binding.activity.startActivityForResult(
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}")),
            REQUEST_INSTALL_SETTINGS,
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_INSTALL_SETTINGS) return false
        // resultCode is CANCELED even when the user allows it; only the check tells.
        pendingSettings?.success(canRequestInstalls())
        pendingSettings = null
        return true
    }

    private fun install(path: String?, result: MethodChannel.Result) {
        val apk = path?.let(::File)
        if (apk == null || !apk.isFile) {
            result.error("NO_FILE", "There is no APK at $path.", null)
            return
        }
        // An earlier call whose broadcast never came (Dart gave up on it) is
        // answered now instead of being orphaned.
        finishInstall("REPLACED", "Another installation started before this one finished.")
        pendingInstall = result
        registerStatusReceiver()
        worker.execute {
            try {
                commit(apk)
            } catch (e: Exception) {
                main.post { finishInstall("SESSION_FAILED", e.message ?: e.toString()) }
            }
        }
    }

    private fun commit(apk: File) {
        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(context.packageName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        val id = installer.createSession(params)
        sessionId = id
        try {
            installer.openSession(id).use { session ->
                session.openWrite("update.apk", 0, apk.length()).use { out ->
                    apk.inputStream().use { it.copyTo(out) }
                    session.fsync(out)
                }
                // MUTABLE: the system fills in the status extras; an immutable
                // intent makes the commit fail on Android 12+.
                var flags = PendingIntent.FLAG_UPDATE_CURRENT
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) flags = flags or PendingIntent.FLAG_MUTABLE
                val status = PendingIntent.getBroadcast(
                    context, id, Intent(statusAction).setPackage(context.packageName), flags,
                )
                // Before the commit: a silent update kills the process, there is no after.
                UpdateReceiver.markReopen(context)
                session.commit(status.intentSender)
            }
        } catch (e: Exception) {
            // Staged bytes would stay in /data/app for days, one copy per retry.
            runCatching { installer.abandonSession(id) }
            UpdateReceiver.clearReopen(context)
            sessionId = NO_SESSION
            throw e
        }
    }

    private fun registerStatusReceiver() {
        if (statusReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                // Below Android 13 any app can send to this receiver: only the
                // status of the session committed here counts.
                val id = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, NO_SESSION)
                if (id == NO_SESSION || id != sessionId) return
                when (val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                    // A silent-update condition is missing (always before Android
                    // 12): the system hands back its confirmation screen to show.
                    PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                        if (pendingInstall == null) return
                        val confirm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            intent.getParcelableExtra(Intent.EXTRA_INTENT)
                        }
                        if (confirm == null) {
                            finishInstall("NO_CONFIRMATION", "The installer asked for a confirmation it did not provide.")
                            return
                        }
                        // The system installer's screen, never one of this app's
                        // own (and possibly non-exported) activities.
                        if (confirm.resolveActivity(context.packageManager)?.packageName == context.packageName) {
                            finishInstall("NO_CONFIRMATION", "The confirmation pointed back into the app.")
                            return
                        }
                        // The real confirmation carries no URI: never grant one.
                        confirm.removeFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
                        )
                        confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        (activity?.activity ?: context).startActivity(confirm)
                        // The user decides from here; nothing is left to wait for.
                        finishInstall(null, null)
                    }
                    // Rarely arrives: on success the system kills the process.
                    PackageInstaller.STATUS_SUCCESS -> {
                        sessionId = NO_SESSION
                        finishInstall(null, null)
                    }
                    else -> {
                        sessionId = NO_SESSION
                        // Failed or cancelled: no replacement is coming, so the
                        // mark must not reopen the app on an install it did not
                        // start. Even with no call waiting (a cancelled dialog).
                        UpdateReceiver.clearReopen(context)
                        finishInstall(
                            "STATUS_$status",
                            intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
                                ?: "Installation failed (status $status).",
                        )
                    }
                }
            }
        }
        val filter = IntentFilter(statusAction)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }
        statusReceiver = receiver
    }

    // A Result takes one answer; a second one throws IllegalStateException.
    private fun finishInstall(errorCode: String?, message: String?) {
        val result = pendingInstall ?: return
        pendingInstall = null
        if (errorCode == null) result.success(null) else result.error(errorCode, message, null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addActivityResultListener(this)
        // The app is open: the "tap to open" notice of the last update is done.
        UpdateReceiver.cancelNotice(context)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activity?.removeActivityResultListener(this)
        activity = null
    }

    private companion object {
        const val REQUEST_INSTALL_SETTINGS = 0x5AD1
        const val NO_SESSION = -1
    }
}
