package org.local.emulatte.guest;

import android.content.Context;
import android.system.ErrnoException;

import java.io.FileInputStream;
import java.util.function.BooleanSupplier;

final class A11ySession {
    static BooleanSupplier stop;
    static boolean closed(FileInputStream in, int wait) throws java.io.IOException, ErrnoException { return stop.getAsBoolean(); }
    static boolean allows(Context context, String grant) { return grant.equals("test"); }
    static boolean refuse(Runnable disable) { return false; }
    static boolean isOpen() { return true; }
}
