package org.local.emulatte.guest;

/** All probe callbacks and cleanup run on the connection's private Looper. */
final class ProbeLoop implements AutoCloseable {
    private Runnable mQuit;
    private Runnable mDetach;
    private RequestException mFailure;

    ProbeLoop(Runnable quit) {
        mQuit = quit;
    }

    void attach(Runnable cancelCallbacks, Runnable dismissPanel, Runnable dismissBackground) {
        mDetach = () -> {
            try {
                cancelCallbacks.run();
            } finally {
                try {
                    dismissPanel.run();
                } finally {
                    dismissBackground.run();
                }
            }
        };
    }

    void dispatch(Wire.AccessCheck callback) {
        if (mQuit == null) return;
        try {
            callback.check();
        } catch (RequestException e) {
            mFailure = e;
            close();
        }
    }

    void checkFailure() throws RequestException {
        if (mFailure != null) throw mFailure;
    }

    @Override
    public void close() {
        Runnable quit = mQuit;
        if (quit == null) return;
        mQuit = null;
        // Each ViewRootImpl must remove its traversal barrier before quit clears the queue.
        try {
            if (mDetach != null) mDetach.run();
        } finally {
            quit.run();
        }
    }
}
