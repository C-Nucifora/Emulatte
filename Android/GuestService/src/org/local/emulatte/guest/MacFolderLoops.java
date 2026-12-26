package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ThreadFactory;

/**
 * Releases the files of a FuseAppLoop that ends. Android serves open files from the thread of
 * such a loop. The loop ends whenever its last file closes, and also when it cannot read a
 * request or write an answer. Then other files can still be open. Android drops their buffers and
 * never calls onRelease for them. Has no Android types.
 */
final class MacFolderLoops implements ThreadFactory {
    /** An open file. Its release can come from here and from Android. */
    interface OpenFile {
        void release();
    }

    @FunctionalInterface
    interface Opener<T, E extends Exception> {
        T open(ThreadFactory loops) throws E;
    }

    private static final class Loop {
        boolean ended;
    }

    private final Object mOpening = new Object();
    private final Map<OpenFile, Loop> mFiles = new HashMap<>();
    private Loop mNewest;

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
            file.release();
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
        List<OpenFile> left = new ArrayList<>();
        synchronized (this) {
            loop.ended = true;
            mFiles.forEach((file, owner) -> {
                if (owner == loop) {
                    left.add(file);
                }
            });
            left.forEach(mFiles::remove);
        }
        for (OpenFile file : left) {
            try {
                file.release();
            } catch (Throwable ignored) {
                // One file must not keep the others open or end the service.
            }
        }
    }
}
