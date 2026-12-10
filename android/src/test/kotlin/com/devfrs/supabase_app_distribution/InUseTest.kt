package com.devfrs.supabase_app_distribution

import android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_CACHED
import android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
import android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE
import android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_SERVICE
import android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class InUseTest {
    @Test
    fun aForegroundServiceIsTheAppInUseByDefault() {
        assertTrue(inUseAt(IMPORTANCE_FOREGROUND_SERVICE, ignoreForegroundService = false))
        assertTrue(inUseAt(IMPORTANCE_VISIBLE, ignoreForegroundService = false))
        // The WorkManager job of a closed app.
        assertFalse(inUseAt(IMPORTANCE_SERVICE, ignoreForegroundService = false))
        assertFalse(inUseAt(IMPORTANCE_CACHED, ignoreForegroundService = false))
    }

    @Test
    fun ignoreForegroundServiceIgnoresOnlyTheService() {
        // The CRM's push connection, up all day.
        assertFalse(inUseAt(IMPORTANCE_FOREGROUND_SERVICE, ignoreForegroundService = true))
        assertTrue(inUseAt(IMPORTANCE_FOREGROUND, ignoreForegroundService = true))
        assertTrue(inUseAt(IMPORTANCE_VISIBLE, ignoreForegroundService = true))
    }
}
