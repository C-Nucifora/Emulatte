package android.os.storage;

import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.ProxyFileDescriptorCallback;
import android.system.ErrnoException;

import java.io.FileDescriptor;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** Hands out proxies in Android's order. */
public class StorageManager {
    public final List<ProxyFileDescriptorCallback> files =
            Collections.synchronizedList(new ArrayList<>());
    /** Runs once Android has made the proxy and before the provider gets it. */
    public Runnable onOpen = () -> {};
    public long size;
    public boolean fails;

    public synchronized ParcelFileDescriptor openProxyFileDescriptor(int mode, ProxyFileDescriptorCallback callback,
            Handler handler) throws IOException {
        if (fails) throw new IOException();
        // The kernel queues the release of a closed file before the lookup of a new one, and
        // AppFuse passes both to the handler in that order.
        Looper.drain();
        try {
            size = callback.onGetSize();
        } catch (ErrnoException e) {
            throw new AssertionError("Android would give up the loop of every open file", e);
        }
        files.add(callback);
        onOpen.run();
        return new ParcelFileDescriptor(new FileDescriptor());
    }
}
