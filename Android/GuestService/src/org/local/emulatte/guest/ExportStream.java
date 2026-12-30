package org.local.emulatte.guest;

import java.io.Closeable;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/**
 * Reads one document from an app that may never answer. Every call into the app runs on a thread
 * of its own, so the connection can end and drop its grant while that thread is stuck. The thread
 * goes away when the app answers or dies.
 */
final class ExportStream implements AutoCloseable {
    private static final long CHECK_MILLIS = 500;

    interface Check {
        void run() throws IOException;
    }

    /** The Mac is gone, perhaps in the middle of a chunk. Nothing more can be sent. */
    static final class Disconnected extends IOException {
        private static final long serialVersionUID = 1L;

        Disconnected() {
            super("export connection closed");
        }
    }

    private final ExecutorService mReader =
            Executors.newSingleThreadExecutor(work -> thread(work, "file-export-reader"));
    private final Check mConnected;
    private Closeable mSource;

    ExportStream(Check connected) {
        mConnected = connected;
    }

    private static Thread thread(Runnable work, String name) {
        Thread thread = new Thread(work, name);
        thread.setDaemon(true);
        return thread;
    }

    /** Waits as long as it takes, unless the Mac disconnects. */
    static <T> T await(Future<T> result, Check connected)
            throws IOException, RequestException, ExecutionException {
        while (true) {
            try {
                return result.get(CHECK_MILLIS, TimeUnit.MILLISECONDS);
            } catch (TimeoutException e) {
                connected.run();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new RequestException("The file transfer was interrupted.");
            }
        }
    }

    <T> T call(Callable<T> work) throws IOException, RequestException {
        CompletableFuture<T> result = new CompletableFuture<>();
        mReader.execute(() -> {
            try {
                T value = work.call();
                if (!result.complete(value) && value instanceof Closeable late) {
                    late.close();
                }
            } catch (Throwable t) {
                result.completeExceptionally(t);
            }
        });
        try {
            return await(result, mConnected);
        } catch (ExecutionException e) {
            Throwable cause = e.getCause();
            if (cause instanceof IOException failure) {
                throw failure;
            }
            if (cause instanceof RequestException failure) {
                throw failure;
            }
            throw new IOException("The document provider failed.");
        } catch (IOException | RequestException e) {
            // An answer that arrives after this closes itself. One that just beat it is ours.
            if (!result.cancel(false) && !result.isCompletedExceptionally()
                    && result.join() instanceof Closeable late) {
                closeLater(late);
            }
            throw e;
        }
    }

    /** Opens the document. {@link #close} closes it. */
    <T extends Closeable> T open(Callable<T> work) throws IOException, RequestException {
        T source = call(work);
        mSource = source;
        return source;
    }

    /** Sends the chunks but not the final zero length. Returns false if there is more than limit. */
    boolean copy(InputStream file, long length, DataOutputStream out, long limit,
            Wire.AccessCheck access) throws IOException, RequestException {
        byte[] buffer = new byte[Wire.MAX_REQUEST_BYTES];
        long sent = 0;
        while (true) {
            access.check();
            int count = call(() -> file.read(buffer));
            if (count < 0) {
                if (sent < length) {
                    throw new EOFException("The document ended before its original length.");
                }
                return true;
            }
            // The user can lock Android or the Mac can cancel while the app prepares its answer.
            access.check();
            mConnected.run();
            if (count > limit - sent) {
                return false;
            }
            if (count > 0) {
                try {
                    out.writeInt(count);
                    out.write(buffer, 0, count);
                } catch (IOException e) {
                    throw new Disconnected();
                }
                sent += count;
            }
        }
    }

    @Override
    public void close() {
        mReader.shutdownNow();
        if (mSource != null) {
            closeLater(mSource);
        }
    }

    /**
     * Closing wakes a read that waits on a pipe. For a file that the app serves itself, closing
     * asks the app too and can stall like the read did.
     */
    private static void closeLater(Closeable source) {
        thread(() -> {
            try {
                source.close();
            } catch (IOException | RuntimeException ignored) {
                // Nothing was written to it.
            }
        }, "file-export-close").start();
    }
}
