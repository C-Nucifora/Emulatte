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
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ThreadFactory;

/**
 * Hands out proxies in Android's order. One loop serves them at a time, as FuseAppLoop does, and
 * tests end the loop themselves.
 */
public class StorageManager {
    public final List<ProxyFileDescriptorCallback> files =
            Collections.synchronizedList(new ArrayList<>());
    /** Runs once Android has made the proxy and before the provider gets it. */
    public Runnable onOpen = () -> {};
    public long size;
    public boolean fails;
    /** An Android without the hidden call, or one that denies it to this app. */
    public Throwable hiddenCallFails;
    public Runnable onHiddenCall = () -> {};
    public int hiddenCalls;
    private Thread loop;
    private CountDownLatch end;

    public ParcelFileDescriptor openProxyFileDescriptor(int mode, ProxyFileDescriptorCallback callback,
            Handler handler, ThreadFactory factory) throws IOException {
        hiddenCalls++;
        onHiddenCall.run();
        if (hiddenCallFails instanceof Error missing) throw missing;
        if (hiddenCallFails instanceof RuntimeException denied) throw denied;
        return open(callback, factory);
    }

    public ParcelFileDescriptor openProxyFileDescriptor(int mode, ProxyFileDescriptorCallback callback,
            Handler handler) throws IOException {
        return open(callback, Thread::new);
    }

    private synchronized ParcelFileDescriptor open(ProxyFileDescriptorCallback callback,
            ThreadFactory factory) throws IOException {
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

    /** Ends the loop without a release for the files that are still open. */
    public void endLoop() { replaceLoop().run(); }

    /** Android can start another loop before the thread of a broken one ends. This ends it. */
    public synchronized Runnable replaceLoop() {
        Thread old = loop;
        CountDownLatch gate = end;
        loop = null;
        return () -> {
            gate.countDown();
            try {
                old.join(30_000);
            } catch (InterruptedException e) {
                throw new AssertionError(e);
            }
            if (old.isAlive()) throw new AssertionError("the loop did not end");
        };
    }
}
