package com.devfrs.supabase_app_distribution

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.util.Log

/**
 * Receives the install status of the plugin's session, and reopens the app
 * after it updated itself. Not exported: only the system reaches it, through
 * `MY_PACKAGE_REPLACED` or the plugin's own PendingIntent.
 *
 * Reopening:
 *
 * Replacing the package kills the process, and the new one starts in the
 * background, where Android 10+ silently blocks opening an activity unless the
 * app holds "Display over other apps" (`SYSTEM_ALERT_WINDOW`). So it does both:
 * posts a "tap to open" notification and tries to open the app; when the
 * start goes through, the plugin cancels the notification as the app opens.
 *
 * Only for an update the app started (the mark set right before the commit):
 * `MY_PACKAGE_REPLACED` also arrives for `flutter run`, `adb install -r` or an
 * APK installed by hand, and an app jumping to the screen unasked looks broken.
 */
class UpdateReceiver : BroadcastReceiver() {

    companion object {
        /** Action of the plugin's install-status PendingIntent. */
        const val INSTALL_STATUS = "com.devfrs.supabase_app_distribution.INSTALL_STATUS"

        /** Set by the plugin while an install call waits for its status. */
        @Volatile
        var statusListener: ((Intent) -> Unit)? = null

        private const val TAG = "SupabaseAppDistribution"
        private const val PREFS = "supabase_app_distribution"
        private const val REOPEN_UNTIL = "reopen_until"
        private const val REOPEN_SESSION = "reopen_session"
        private const val CHANNEL = "supabase_app_distribution"
        private const val NOTICE_ID = 0x5AD2

        // A silent install takes seconds; the margin covers someone slow to
        // confirm the system dialog.
        private const val WINDOW_MS = 30 * 60 * 1000L

        private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        // commit(), not apply(): the process may die before an async write lands.
        fun markReopen(context: Context, sessionId: Int) {
            prefs(context).edit()
                .putLong(REOPEN_UNTIL, System.currentTimeMillis() + WINDOW_MS)
                .putInt(REOPEN_SESSION, sessionId)
                .commit()
        }

        // sync: right before a commit, as in markReopen.
        fun clearReopen(context: Context, sync: Boolean = false) {
            val edit = prefs(context).edit().remove(REOPEN_UNTIL).remove(REOPEN_SESSION)
            if (sync) edit.commit() else edit.apply()
        }

        fun cancelNotice(context: Context) {
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(NOTICE_ID)
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == INSTALL_STATUS) {
            val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
            // Failed or cancelled: no replacement is coming, so the mark must not
            // reopen the app on an install it did not start. Even with no call
            // waiting any more (a cancelled confirmation). Only the marked
            // session's: an older one, abandoned by the next install, reports
            // ABORTED late.
            val session = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
            if (status != PackageInstaller.STATUS_PENDING_USER_ACTION && status != PackageInstaller.STATUS_SUCCESS &&
                session == prefs(context).getInt(REOPEN_SESSION, -1)
            ) {
                clearReopen(context)
            }
            statusListener?.invoke(intent)
            return
        }
        if (intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val until = prefs(context).getLong(REOPEN_UNTIL, 0L)
        clearReopen(context) // One mark, one replacement, whatever the outcome.
        if (System.currentTimeMillis() > until) return

        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        notice(context, launch)
        try {
            context.startActivity(launch)
        } catch (e: Exception) {
            Log.w(TAG, "Could not reopen the app after the update.", e)
        }
    }

    private fun notice(context: Context, launch: Intent) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL,
                    context.getString(R.string.supabase_app_distribution_channel),
                    NotificationManager.IMPORTANCE_HIGH,
                ),
            )
            Notification.Builder(context, CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        val label = context.applicationInfo.loadLabel(context.packageManager)
        val notification = builder
            .setSmallIcon(R.drawable.supabase_app_distribution_notification)
            .setContentTitle(context.getString(R.string.supabase_app_distribution_updated, label))
            .setContentText(context.getString(R.string.supabase_app_distribution_tap_to_open))
            .setContentIntent(
                PendingIntent.getActivity(
                    context, 0, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                ),
            )
            .setAutoCancel(true)
            .build()
        try {
            manager.notify(NOTICE_ID, notification)
        } catch (e: SecurityException) {
            // Notifications not allowed: the app just stays closed.
            Log.w(TAG, "Could not post the update notice.", e)
        }
    }
}
