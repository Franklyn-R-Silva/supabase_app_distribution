package com.devfrs.supabase_app_distribution

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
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
    private var pendingReopen: MethodChannel.Result? = null
    private var pendingInstall: MethodChannel.Result? = null

    // UpdateGate.autoUpdate's install: a confirmation is dropped, not shown.
    private var silentOnly = false
    private val statusListener: (Intent) -> Unit = { onInstallStatus(it) }

    // Set on the worker thread, read on the main thread.
    @Volatile
    private var sessionId = NO_SESSION
    private val main = Handler(Looper.getMainLooper())

    // Copying an APK of tens of MB into the session on the UI thread is an ANR.
    private val worker = Executors.newSingleThreadExecutor()

    // A confirmation that came while the app was in the background, where
    // Android 10+ blocks starting it without a word: kept, with its session,
    // until an activity of the app resumes.
    private var heldConfirm: Intent? = null
    private val resumed = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityResumed(activity: Activity) = showConfirmation(activity)
        override fun onActivityCreated(activity: Activity, state: Bundle?) {}
        override fun onActivityStarted(activity: Activity) {}
        override fun onActivityPaused(activity: Activity) {}
        override fun onActivityStopped(activity: Activity) {}
        override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) {}
        override fun onActivityDestroyed(activity: Activity) {}
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "supabase_app_distribution")
        channel.setMethodCallHandler(this)
        (context as? Application)?.registerActivityLifecycleCallbacks(resumed)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        (context as? Application)?.unregisterActivityLifecycleCallbacks(resumed)
        // Nobody left to hear the answer: fail the call instead of leaving Dart waiting.
        finishInstall("INTERRUPTED", "The app stopped before the installer answered.")
        worker.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "appInfo" -> result.success(appInfo())
            "canRequestInstalls" -> result.success(canRequestInstalls())
            "openInstallSettings" -> openInstallSettings(result)
            "canReopenAfterUpdate" -> result.success(canReopenAfterUpdate())
            "openReopenSettings" -> openReopenSettings(result)
            "install" -> install(
                call.argument<String>("path"),
                call.argument<Boolean>("silentOnly") == true,
                call.argument<Boolean>("background") == true,
                call.argument<Boolean>("ignoreForegroundService") == true,
                result,
            )
            "isNetworkMetered" -> result.success(isNetworkMetered())
            "canUpdateSilently" -> result.success(canUpdateSilently())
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
            // In the device's order of preference; the codec takes a List, not an array.
            "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
            // Compared with a release's minSdk: one it cannot install is not offered.
            "sdk" to Build.VERSION.SDK_INT,
            // Kept until the app's data is cleared, unlike the cache, and left
            // out of Auto Backup, so a restore never brings it to a new device.
            "noBackupDir" to context.noBackupFilesDir.path,
            // For the fleet view's check-ins (reportCheckIns), with sdk above.
            "versionName" to (info.versionName ?: ""),
            // Every update closes the app. Android 10 and 11 confirm each one,
            // and a session's confirmation just finishes, with no "Open"
            // button; on 12+ only silent updates (the permission kept) ask.
            "canAskToReopen" to (
                canAskToReopen() &&
                    (Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                        declares(Manifest.permission.UPDATE_PACKAGES_WITHOUT_USER_ACTION))
                ),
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
        try {
            binding.activity.startActivityForResult(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}")),
                REQUEST_INSTALL_SETTINGS,
            )
        } catch (e: ActivityNotFoundException) {
            // A build without this screen: answer now, or never.
            pendingSettings = null
            result.success(canRequestInstalls())
        }
    }

    // Metered too with no network, or when it cannot tell: asking costs a tap,
    // guessing wrong costs someone's data plan.
    private fun isNetworkMetered(): Boolean = runCatching {
        (context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).isActiveNetworkMetered
    }.getOrDefault(true)

    // The conditions of the class comment the app can see; the signing key is
    // the publisher's to keep. The installed targetSdk stands for the update's.
    // Only a pre-filter: a wrong guess ends in NEEDS_CONFIRMATION, not a dialog.
    private fun canUpdateSilently(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            canRequestInstalls() &&
            declares(Manifest.permission.UPDATE_PACKAGES_WITHOUT_USER_ACTION) &&
            context.applicationInfo.targetSdkVersion >= silentTargetSdkFloor()

    // SessionParams.setRequireUserAction: 29 on Android 12, 30 on 13, 31 on
    // 14, then two below the release (33 on 15, 34 on 16, 35 on 17).
    // shortcut: assumes Android 18+ keeps that step; check each new release.
    private fun silentTargetSdkFloor(): Int = when (val sdk = Build.VERSION.SDK_INT) {
        Build.VERSION_CODES.S, Build.VERSION_CODES.S_V2 -> 29
        Build.VERSION_CODES.TIRAMISU -> 30
        Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> 31
        else -> sdk - 2
    }

    // Android 10+ only: below it an app may open itself from the background.
    // An undeclared permission shows a greyed-out switch, and Android Go has
    // no such setting: never send the user there.
    private fun canAskToReopen(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            !(context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).isLowRamDevice &&
            declares(Manifest.permission.SYSTEM_ALERT_WINDOW)

    // In the merged manifest, so a tools:node="remove" counts.
    @Suppress("DEPRECATION")
    private fun declares(permission: String): Boolean =
        context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_PERMISSIONS)
            .requestedPermissions?.contains(permission) == true

    private fun canReopenAfterUpdate(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            (canAskToReopen() && Settings.canDrawOverlays(context))

    private fun openReopenSettings(result: MethodChannel.Result) {
        val binding = activity
        if (canReopenAfterUpdate() || !canAskToReopen() || binding == null) {
            result.success(canReopenAfterUpdate())
            return
        }
        pendingReopen?.success(canReopenAfterUpdate())
        pendingReopen = result
        // Android 11+ ignores the package and opens the list of apps.
        try {
            binding.activity.startActivityForResult(
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${context.packageName}")),
                REQUEST_REOPEN_SETTINGS,
            )
        } catch (e: ActivityNotFoundException) {
            pendingReopen = null
            result.success(false)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        // resultCode is CANCELED even when the user allows it; only the check tells.
        when (requestCode) {
            REQUEST_INSTALL_SETTINGS -> {
                pendingSettings?.success(canRequestInstalls())
                pendingSettings = null
            }
            REQUEST_REOPEN_SETTINGS -> {
                pendingReopen?.success(canReopenAfterUpdate())
                pendingReopen = null
            }
            else -> return false
        }
        return true
    }

    private fun install(
        path: String?,
        silentOnly: Boolean,
        background: Boolean,
        ignoreForegroundService: Boolean,
        result: MethodChannel.Result,
    ) {
        val apk = path?.let(::File)
        if (apk == null || !apk.isFile) {
            result.error("NO_FILE", "There is no APK at $path.", null)
            return
        }
        // An earlier call whose broadcast never came (Dart gave up on it) is
        // answered now instead of being orphaned.
        finishInstall("REPLACED", "Another installation started before this one finished.")
        pendingInstall = result
        this.silentOnly = silentOnly
        UpdateReceiver.statusListener = statusListener
        worker.execute {
            try {
                commit(apk, silentOnly, background, ignoreForegroundService)
            } catch (e: Exception) {
                val code = if (e is AppInUse) "IN_USE" else "SESSION_FAILED"
                main.post { finishInstall(code, e.message ?: e.toString()) }
            }
        }
    }

    private fun commit(apk: File, silentOnly: Boolean, background: Boolean, ignoreForegroundService: Boolean) {
        val installer = context.packageManager.packageInstaller
        // The statuses of the sessions dropped below must not answer this call.
        sessionId = NO_SESSION
        // Each session holds a full copy of the APK for days: drop those of
        // earlier tries (a confirmation left open, a process killed mid-copy).
        installer.mySessions
            .filter { it.appPackageName == context.packageName }
            .forEach { runCatching { installer.abandonSession(it.sessionId) } }
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(context.packageName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        val id = installer.createSession(params)
        sessionId = id
        try {
            installer.openSession(id).use { session ->
                // Opened first: to make room, openWrite() may clear app caches,
                // this APK included, and an open file is still read in full.
                apk.inputStream().use { input ->
                    session.openWrite("update.apk", 0, apk.length()).use { out ->
                        input.copyTo(out)
                        session.fsync(out)
                    }
                }
                // MUTABLE: the system fills in the status extras; an immutable
                // intent makes the commit fail on Android 12+.
                var flags = PendingIntent.FLAG_UPDATE_CURRENT
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) flags = flags or PendingIntent.FLAG_MUTABLE
                    // Explicit, to a non-exported receiver: no other app can send it a
                // forged status, on any Android version.
                val status = PendingIntent.getBroadcast(
                    context,
                    id,
                    Intent(UpdateReceiver.INSTALL_STATUS).setClass(context, UpdateReceiver::class.java),
                    flags,
                )
                // installInBackground: nobody asked for this update, so it
                // never ends the app in use.
                if (background && inUse(ignoreForegroundService)) throw AppInUse()
                // Before the commit: a silent update kills the process, there is no after.
                if (reopensAfter(silentOnly, importance())) {
                    UpdateReceiver.markReopen(context, id)
                } else {
                    // A mark left by an earlier try must not reopen this one either.
                    UpdateReceiver.clearReopen(context, sync = true)
                }
                session.commit(status.intentSender)
            }
        } catch (e: Exception) {
            // Staged bytes would stay in /data/app for days, one copy per retry.
            runCatching { installer.abandonSession(id) }
            UpdateReceiver.clearReopen(context)
            throw e
        }
    }

    // A screen of the app open, even stopped or behind a screen that is off,
    // or the process in use by its importance. Checked last thing before the
    // commit: copying the APK takes seconds.
    private fun inUse(ignoreForegroundService: Boolean): Boolean =
        attachedActivities > 0 || inUseAt(importance(), ignoreForegroundService)

    private fun importance(): Int =
        ActivityManager.RunningAppProcessInfo().also(ActivityManager::getMyMemoryState).importance

    private fun onInstallStatus(intent: Intent) {
        // Only the system can reach the receiver now; still, act only on the
        // session committed here, while a call waits for it.
        val id = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, NO_SESSION)
        if (id == NO_SESSION || id != sessionId || pendingInstall == null) return
        when (val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            // A silent-update condition is missing (always before Android 12):
            // the system hands back its confirmation screen to show.
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                // A confirmation no tap asked for looks like a scam: the app
                // offers "Install" instead, and that tap installs again.
                if (silentOnly) {
                    runCatching { context.packageManager.packageInstaller.abandonSession(id) }
                    UpdateReceiver.clearReopen(context)
                    finishInstall("NEEDS_CONFIRMATION", "Android asked to confirm the update.")
                    return
                }
                val confirm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_INTENT)
                }
                // The system installer's screen, never one of this app's own
                // (and possibly non-exported) activities.
                if (confirm == null || confirm.resolveActivity(context.packageManager)?.packageName == context.packageName) {
                    finishInstall("NO_CONFIRMATION", "The installer asked for a confirmation it did not provide.")
                    return
                }
                // The real confirmation carries no URI: never grant one.
                // Not removeFlags(): API 26, so a crash on Android 7.
                confirm.flags = confirm.flags and (
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                ).inv()
                confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                heldConfirm = confirm
                if (importance() <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND) {
                    showConfirmation(activity?.activity ?: context)
                }
            }
            // Rarely arrives: on success the system kills the process.
            PackageInstaller.STATUS_SUCCESS -> finishInstall(null, null)
            else -> {
                // Android 16 QPR2+ (API 36.1): developer verification refused the APK.
                // A cancel has the same status; only this extra tells them apart.
                // Spelled out because compileSdk 36 lacks the constant.
                val reason = intent.getIntExtra("android.content.pm.extra.DEVELOPER_VERIFICATION_FAILURE_REASON", -1)
                finishInstall(
                    if (reason >= 0) "DEVELOPER_VERIFICATION_$reason" else "STATUS_$status",
                    intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: "Installation failed (status $status).",
                )
            }
        }
    }

    private fun showConfirmation(from: Context) {
        val confirm = heldConfirm ?: return
        heldConfirm = null
        from.startActivity(confirm)
        // The user decides from here; nothing is left to wait for.
        finishInstall(null, null)
    }

    // A Result takes one answer; a second one throws IllegalStateException.
    private fun finishInstall(errorCode: String?, message: String?) {
        heldConfirm = null
        val result = pendingInstall ?: return
        pendingInstall = null
        sessionId = NO_SESSION
        if (UpdateReceiver.statusListener === statusListener) UpdateReceiver.statusListener = null
        if (errorCode == null) result.success(null) else result.error(errorCode, message, null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        if (activity == null) attachedActivities++
        activity = binding
        binding.addActivityResultListener(this)
        // The app is open: the "tap to open" notice of the last update is done.
        UpdateReceiver.cancelNotice(context)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        if (activity != null) attachedActivities--
        activity?.removeActivityResultListener(this)
        activity = null
    }

    private companion object {
        const val REQUEST_INSTALL_SETTINGS = 0x5AD1
        const val REQUEST_REOPEN_SETTINGS = 0x5AD3
        const val NO_SESSION = -1

        // The app's Flutter screens alive in this process, from any engine:
        // the background job's has none.
        @Volatile
        var attachedActivities = 0
    }
}

private class AppInUse : Exception("The app is in use; the update waits for it to close.")

// Whether a process of this importance is in use: visible, or running a
// foreground service, unless the app says its service runs all day (a push
// connection, say) and starts again after an update.
internal fun inUseAt(importance: Int, ignoreForegroundService: Boolean): Boolean =
    importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE &&
        !(ignoreForegroundService && importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE)

// Whether the app opens again after this update. Not after one nobody tapped
// (autoUpdate, installInBackground) while the app was off screen: it would
// jump over the app the person switched to (#129).
internal fun reopensAfter(silentOnly: Boolean, importance: Int): Boolean =
    !silentOnly || importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
