package android.os.storage;

import android.os.Handler;
import android.os.ParcelFileDescriptor;
import android.os.ProxyFileDescriptorCallback;

import java.io.FileDescriptor;
import java.io.IOException;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ThreadFactory;

/** Serves files from one loop at a time, as FuseAppLoop does. Tests end the loop themselves. */
public class StorageManager {
    public final List<ProxyFileDescriptorCallback> files = new ArrayList<>();
    public Runnable onOpen = () -> {};
    public boolean fails;
    /** An Android without the hidden call, or one that denies it to this app. */
    public Error hiddenCallMissing;
    public RuntimeException hiddenCallDenied;
    public int hiddenCalls;
    private Thread loop;
    private CountDownLatch end;

    public ParcelFileDescriptor openProxyFileDescriptor(int mode, ProxyFileDescriptorCallback callback,
            Handler handler, ThreadFactory factory) throws IOException {
        hiddenCalls++;
        if (hiddenCallMissing != null) throw hiddenCallMissing;
        if (hiddenCallDenied != null) throw hiddenCallDenied;
        return open(callback, factory);
    }

    public ParcelFileDescriptor openProxyFileDescriptor(int mode, ProxyFileDescriptorCallback callback,
            Handler handler) throws IOException {
        return open(callback, Thread::new);
    }

    private ParcelFileDescriptor open(ProxyFileDescriptorCallback callback, ThreadFactory factory)
            throws IOException {
        if (loop == null) {
            CountDownLatch gate = end = new CountDownLatch(1);
            loop = factory.newThread(() -> {
                try {
                    gate.await();
                } catch (InterruptedException e) {
                    throw new AssertionError(e);
                }
            });
            // A failed test must not wait for its loop.
            loop.setDaemon(true);
            loop.start();
        }
        if (fails) throw new IOException();
        files.add(callback);
        onOpen.run();
        return new ParcelFileDescriptor(new FileDescriptor());
    }

    /** Ends the loop without a release for the files that are still open. */
    public void endLoop() {
        end.countDown();
        try {
            loop.join(10_000);
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
        if (loop.isAlive()) throw new AssertionError("the loop did not end");
        loop = null;
    }
}
