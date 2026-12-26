package org.local.emulatte.guest;

import com.sun.management.ThreadMXBean;

import java.io.OutputStream;
import java.lang.management.ManagementFactory;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.List;
import java.util.function.Supplier;

/**
 * Prints what the largest snapshots cost on this machine. Asserts their shape but no time, because
 * a shared runner can be slow. Android's runtime differs, so only a guest gives the real figures.
 */
final class A11yCostTest {
    private static final int RUNS = 40;
    private static final ThreadMXBean THREADS =
            (ThreadMXBean) ManagementFactory.getThreadMXBean();

    /** Chains of 100 views below one window, with text in every view. */
    private static A11yNode window(String text, boolean everyField) {
        A11yNode window = A11yTreeTest.window();
        for (int id = 1; id < A11yTree.MAX_NODES;) {
            A11yNode parent = window;
            for (int depth = 2; depth <= A11yTree.MAX_DEPTH && id < A11yTree.MAX_NODES; depth++) {
                A11yNode view = A11yTreeTest.text(id++, text);
                if (everyField) {
                    A11yTreeTest.fill(view);
                }
                parent.children.add(view);
                parent = view;
            }
        }
        return window;
    }

    private static final class Cost {
        final long[] nanos = new long[RUNS];
        long bytes;

        <T> T run(int run, Supplier<T> work) {
            long before = THREADS.getCurrentThreadAllocatedBytes();
            long start = System.nanoTime();
            T result = work.get();
            nanos[run] = System.nanoTime() - start;
            bytes = THREADS.getCurrentThreadAllocatedBytes() - before;
            return result;
        }

        String text() {
            long first = nanos[0];
            // The first runs are not compiled yet.
            long[] later = Arrays.copyOfRange(nanos, RUNS / 2, RUNS);
            Arrays.sort(later);
            return String.format("%.1f ms (first %.1f ms), %.1f MB allocated",
                    later[later.length / 2] / 1e6, first / 1e6, bytes / 1e6);
        }
    }

    private static void measure(String name, String text, boolean everyField) {
        Cost copy = new Cost();
        Cost build = new Cost();
        Cost encode = new Cost();
        Cost send = new Cost();
        A11yIds ids = new A11yIds();
        int size = 0;
        for (int run = 0; run < RUNS; run++) {
            A11yNode window = copy.run(run, () -> window(text, everyField));
            A11yTree.Snapshot tree = build.run(run, () -> A11yTree.build(List.of(window), ids, false));
            A11yJson.Encoded encoded = encode.run(run,
                    () -> A11yJson.encode(tree, GuestLimits.REPLY_BYTES));
            size = send.run(run, () -> {
                int[] sent = {0};
                try {
                    Wire.writeReply(new OutputStream() {
                        @Override
                        public void write(int value) {
                            sent[0]++;
                        }

                        @Override
                        public void write(byte[] bytes, int offset, int length) {
                            sent[0] += length;
                        }
                    }, A11yJson.snapshot(1, encoded.body()));
                } catch (java.io.IOException e) {
                    throw new AssertionError(e);
                }
                return sent[0];
            });
            if (tree.truncated() || encoded.snapshot() != tree
                    || tree.nodes().size() != A11yTree.MAX_NODES || depth(tree.roots()) != 101) {
                throw new AssertionError(name + " is not the largest snapshot");
            }
        }
        int spent = (A11yTree.MAX_NODES - 1) * text.getBytes(StandardCharsets.UTF_8).length;
        System.out.printf("cost: %s, %d nodes, depth 101, %d bytes of text besides actions, %d byte frame%n", name,
                A11yTree.MAX_NODES, spent, size);
        System.out.println("cost:   copy views  " + copy.text());
        System.out.println("cost:   build tree  " + build.text());
        System.out.println("cost:   encode JSON " + encode.text());
        System.out.println("cost:   send frame  " + send.text());
    }

    private static int depth(List<A11yTree.Item> items) {
        return items.stream().mapToInt(item -> 1 + depth(item.children)).max().orElse(0);
    }

    public static void main(String[] args) {
        System.out.printf("cost: heap limit %d MiB%n", Runtime.getRuntime().maxMemory() >> 20);
        // 58 characters of three bytes in each view come within 5 KB of the text budget.
        measure("non-Latin text", "語".repeat(58), false);
        // JSON turns each of these into six bytes. Actions spend some of the text budget too.
        measure("every field", "\u0001".repeat(90), true);
    }
}
