package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Executor;
import java.util.concurrent.ThreadFactory;

/**
 * Gives up the files of a FuseAppLoop that ends. Android serves open files from the thread of
 * such a loop. The loop ends whenever its last file closes, and also when it cannot read a
 * request or write an answer. Then other files can still be open. Android drops their buffers and
 * never calls onRelease for them. Has no Android types.
 */
final class MacFolderLoops implements ThreadFactory {
    /** An open file. Android normally releases it. */
    interface OpenFile {
        /** Android has stopped serving this file, and its contents may be incomplete. */
        void abandon();
    }

    @FunctionalInterface
    interface Opener<T, E extends Exception> {
        T open(ThreadFactory loops) throws E;
    }

    private static final class Loop {
        boolean ended;
    }

    private final Executor mHandler;
    private final Object mOpening = new Object();
    private final Map<OpenFile, Loop> mFiles = new HashMap<>();
    private Loop mNewest;

    /** {@code handler} runs a task after everything that Android's loops have already given it. */
    MacFolderLoops(Executor handler) {
        mHandler = handler;
    }

    /** Opens one file at a time, because Android does not say which loop serves it. */
    <T, E extends Exception> T open(OpenFile file, Opener<T, E> opener) throws E {
        synchronized (mOpening) {
            T opened = opener.open(this);
            synchronized (this) {
                if (mNewest == null || !mNewest.ended) {
                    mFiles.put(file, mNewest);
                    return opened;
                }
            }
            // The loop ended before this file was on its list.
            file.abandon();
            return opened;
        }
    }

    synchronized void closed(OpenFile file) {
        mFiles.remove(file);
    }

    /** Android asks for a thread for each new loop, and only opens files on the newest one. */
    @Override
    public synchronized Thread newThread(Runnable serve) {
        Loop loop = new Loop();
        mNewest = loop;
        return new Thread(() -> {
            try {
                serve.run();
            } finally {
                end(loop);
            }
        }, "mac-folder-loop");
    }

    private void end(Loop loop) {
        synchronized (this) {
            loop.ended = true;
        }
        // The loop can have passed on writes and the close of a complete file before it broke.
        // They come first, or a good save would be lost.
        mHandler.execute(() -> abandonFilesOf(loop));
    }

    private void abandonFilesOf(Loop loop) {
        List<OpenFile> left = new ArrayList<>();
        synchronized (this) {
            mFiles.forEach((file, owner) -> {
                if (owner == loop) {
                    left.add(file);
                }
            });
            left.forEach(mFiles::remove);
        }
        for (OpenFile file : left) {
            try {
                file.abandon();
            } catch (Throwable ignored) {
                // One file must not keep the others open or end the service.
            }
        }
    }
}
