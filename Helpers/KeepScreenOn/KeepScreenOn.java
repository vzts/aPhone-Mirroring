package io.github.vzts.aphone;

import android.content.Context;
import android.os.Looper;
import android.os.PowerManager;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import java.io.FileDescriptor;

/** A short-lived shell process. No APK, settings change or simulated input. */
@SuppressWarnings("deprecation")
public final class KeepScreenOn {
    // app_process has no Application. Bind the power service to the shell identity.
    private static Context shellContext() throws Exception {
        Looper.prepareMainLooper();
        Class<?> thread = Class.forName("android.app.ActivityThread");
        Object main = thread.getMethod("systemMain").invoke(null);
        Context context = (Context) thread.getMethod("getSystemContext").invoke(main);
        return context.createPackageContext("com.android.shell", 0);
    }

    public static void main(String[] args) throws Exception {
        PowerManager power = (PowerManager) shellContext().getSystemService(Context.POWER_SERVICE);
        // No ACQUIRE_CAUSES_WAKEUP. The power button can still put the phone to sleep.
        PowerManager.WakeLock lock = power.newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK,
                "aPhone:Mirror");
        StructPollfd input = new StructPollfd();
        input.fd = FileDescriptor.in;
        input.events = (short) OsConstants.POLLIN;
        StructPollfd[] poll = {input};
        try {
            lock.acquire();
            System.out.write('1');
            System.out.flush();
            // A lost mobile route can leave a half-open ADB connection behind.
            // Leave on EOF or after three missed ten-second heartbeats.
            while (Os.poll(poll, 30000) > 0 && (input.revents & OsConstants.POLLIN) != 0
                    && System.in.read() == '\n') {
                System.out.write('1');
                System.out.flush();
            }
        } finally {
            lock.release();
        }
    }
}
