package org.local.emulatte.guest;

import android.content.Context;
import android.os.Build;
import android.os.Bundle;
import android.os.Process;
import android.os.ServiceManager;
import android.view.IWindowManager;

/** Entry point for adb shell in the instrumented guest APK only. No app component calls it. */
public final class SwipeLock {
    private SwipeLock() {}

    public static void main(String[] args) throws Exception {
        if (!Build.IS_DEBUGGABLE || Process.myUid() != Process.SHELL_UID || args.length != 1) {
            throw new IllegalStateException("Expected a development shell");
        }
        IWindowManager windows = IWindowManager.Stub.asInterface(
                ServiceManager.getServiceOrThrow(Context.WINDOW_SERVICE));
        if (windows.isKeyguardSecure(0)) {
            throw new IllegalStateException("Expected no credential or SIM lock");
        }
        switch (args[0]) {
            case "state" -> System.out.println(windows.isKeyguardLocked() ? "swipe" : "hidden");
            case "show" -> {
                Bundle options = new Bundle();
                options.putBoolean("force_show", true);
                windows.lockNow(options);
            }
            default -> throw new IllegalArgumentException();
        }
    }
}
