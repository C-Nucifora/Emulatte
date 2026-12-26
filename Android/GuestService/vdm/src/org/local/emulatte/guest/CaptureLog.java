package org.local.emulatte.guest;

import android.os.Build;
import android.util.Log;

import java.util.function.Consumer;

/** Only the development dispatch can install a capture trace sink. */
final class CaptureLog {
    static Consumer<String> sink() {
        return Build.IS_DEBUGGABLE ? line -> Log.i("EmulatteCapture", line) : null;
    }
}
