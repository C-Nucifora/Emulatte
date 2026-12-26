package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;

/** Model pending ViewRootImpl traversals on the probe's private message queue. */
final class ProbeLoopTest {
    private static final class Queue {
        final List<String> events = new ArrayList<>();
        boolean backgroundBarrier = true;
        boolean panelBarrier = true;

        void quit() {
            events.add("quit");
            backgroundBarrier = panelBarrier = false;
        }

        void dismissPanel() {
            events.add("panel");
            if (!panelBarrier) throw new IllegalStateException("missing panel barrier");
            panelBarrier = false;
        }

        void dismissBackground() {
            events.add("background");
            if (!backgroundBarrier) throw new IllegalStateException("missing background barrier");
            backgroundBarrier = false;
        }

        void checkOrder() {
            if (!events.equals(List.of("cancel", "panel", "background", "quit"))) {
                throw new AssertionError(events);
            }
        }
    }

    public static void main(String[] args) throws RequestException {
        // The old image callback quit the queue. The presentation still owned a traversal.
        Queue old = new Queue();
        old.quit();
        try {
            old.dismissBackground();
            throw new AssertionError("expected missing barrier");
        } catch (IllegalStateException e) {
            if (!"missing background barrier".equals(e.getMessage())) throw e;
        }

        for (boolean failed : new boolean[] {false, true}) {
            Queue queue = new Queue();
            RequestException failure = CaptureSession.unavailable();
            try (ProbeLoop loop = new ProbeLoop(queue::quit)) {
                loop.attach(() -> queue.events.add("cancel"), queue::dismissPanel, queue::dismissBackground);
                if (failed) loop.dispatch(() -> { throw failure; });
                else loop.dispatch(loop::close);
                queue.checkOrder(); // Looper.loop() cannot return until this callback quits.
                loop.dispatch(() -> { throw new AssertionError("late callback"); });
                loop.checkFailure();
                if (failed) throw new AssertionError("lost original failure");
            } catch (RequestException e) {
                if (!failed || e != failure) throw e;
            }
            queue.checkOrder();
        }

        Queue interrupted = new Queue();
        RuntimeException error = new IllegalStateException("show failed");
        try (ProbeLoop loop = new ProbeLoop(interrupted::quit)) {
            loop.attach(() -> interrupted.events.add("cancel"), interrupted::dismissPanel,
                    interrupted::dismissBackground);
            loop.dispatch(() -> { throw error; });
            throw new AssertionError("callback failure was swallowed");
        } catch (RuntimeException e) {
            if (e != error) throw e;
        }
        interrupted.checkOrder();

        Queue broken = new Queue();
        broken.panelBarrier = false;
        try (ProbeLoop loop = new ProbeLoop(broken::quit)) {
            loop.attach(() -> broken.events.add("cancel"), broken::dismissPanel, broken::dismissBackground);
            loop.dispatch(loop::close);
            throw new AssertionError("dismiss failure was swallowed");
        } catch (IllegalStateException e) {
            if (!"missing panel barrier".equals(e.getMessage())) throw e;
        }
        broken.checkOrder();
        System.out.println("Probe teardown tests passed");
    }
}
