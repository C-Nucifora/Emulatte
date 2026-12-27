package org.local.emulatte.guest;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.Random;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;

/** Interleave the same numbered view on every admitted display before advancing any of them. */
final class A11yParallelTest {
    private static final int ITEMS = 2_402;
    private static final long TARGETS = 1024 + 320L * ITEMS;
    private static final int[] PARCELS = {534, 1_000, 1_200, 1_800, 2_090};
    private final A11yBudget budget = new A11yBudget(192L << 20);
    private final A11yBudget.Cache cache = budget.new Cache();
    private final ArrayDeque<Display> queue = new ArrayDeque<>();
    private final int parcel;
    private int walks;

    private final class Display {
        A11yBudget.Read room = budget.new Read();
        long last;
        long kept;
        int views;
    }

    private A11yParallelTest(int parcel) {
        this.parcel = parcel;
    }

    public static void main(String[] args) throws Exception {
        for (int count : new int[]{2, 3, 4, 15}) {
            for (int parcel : PARCELS) {
                new A11yParallelTest(parcel).run(count);
            }
            mixed(count);
        }
        System.out.println("pass: parallel startup and repeated reads on 2, 3, 4 and 15 displays");
    }

    /** Grow, shrink and clear at different times. Each screen must finish every round. */
    private static void mixed(int count) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        CyclicBarrier start = new CyclicBarrier(count);
        var pool = Executors.newFixedThreadPool(count);
        List<Future<Long>> results = new ArrayList<>();
        try {
            for (int i = 0; i < count; i++) {
                int display = i;
                results.add(pool.submit(() -> {
                    Random sizes = new Random(display);
                    long last = 0;
                    long kept = 0;
                    for (int round = 0; round < 45; round++) {
                        start.await();
                        int parcel = PARCELS[(display + round / 3) % PARCELS.length];
                        int frame = 450_000 + sizes.nextInt(32);
                        boolean fresh = (display + round) % 11 == 0;
                        while (true) {
                            try (A11yBudget.Read room = budget.new Read()) {
                                while (!room.enter(1_000, cache, () -> true, () -> fresh, last)) {
                                    // As in the watch, retry after a wake or idle check.
                                }
                                int views = 0;
                                while (views < ITEMS && room.view(parcel)) {
                                    views++;
                                }
                                boolean full = views == ITEMS && room.frame(frame);
                                if (room.retry() && last != Long.MAX_VALUE) {
                                    last = Long.MAX_VALUE;
                                    continue;
                                }
                                if (!full || room.retry() || budget.available() < 0) {
                                    throw new AssertionError("cut display " + display
                                            + " in round " + round + " at " + views);
                                }
                                last = room.required();
                                room.cached();
                                if (!room.retain(TARGETS, kept)) {
                                    throw new AssertionError("targets did not fit");
                                }
                                room.sending(true);
                                kept = room.publish();
                                break;
                            }
                        }
                    }
                    return kept;
                }));
            }
            for (Future<Long> result : results) {
                budget.forget(result.get(60, TimeUnit.SECONDS));
            }
        } finally {
            pool.shutdownNow();
        }
        cache.disconnect();
        if (budget.available() != 96L << 20) {
            throw new AssertionError("lost screen memory");
        }
    }

    private void check(boolean condition) {
        if (!condition) {
            throw new AssertionError(parcel + " byte parcels, " + walks + " walks");
        }
    }

    private void run(int count) throws Exception {
        long total = budget.available();
        List<Display> displays = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            displays.add(new Display());
        }
        for (int round = 0; round < 2; round++) {
            queue.addAll(displays);
            walks = 0;
            while (!queue.isEmpty()) {
                List<Display> active = new ArrayList<>();
                for (Display display : queue) {
                    boolean admitted = display.room.enter(0, cache, () -> true,
                            () -> false, display.last);
                    if (admitted) {
                        active.add(display);
                    }
                }
                check(!active.isEmpty());
                walks += active.size();
                check(walks <= 2 * count);
                for (Display display : active) {
                    check(queue.removeFirst() == display);
                    display.views = 0;
                }
                for (int i = 0; i < ITEMS; i++) {
                    for (Display display : active) {
                        if (display.views == i && display.room.view(parcel)) {
                            display.views++;
                        }
                    }
                }
                for (Display display : active) {
                    finish(display);
                }
            }
            if (round == 1) {
                check(walks == count);
            }
        }
        for (Display display : displays) {
            check(display.kept == TARGETS);
            budget.forget(display.kept);
        }
        cache.disconnect();
        check(budget.available() == total);
    }

    private void finish(Display display) {
        try (A11yBudget.Read room = display.room) {
            boolean complete = display.views == ITEMS && room.frame(450_000);
            check(budget.available() >= 0);
            if (room.retry()) {
                check(!complete && display.last != Long.MAX_VALUE);
                display.last = Long.MAX_VALUE;
                queue.addLast(display);
            } else {
                check(complete);
                display.last = room.required();
                room.cached();
                check(room.retain(TARGETS, display.kept));
                room.sending(true);
                display.kept = room.publish();
            }
        }
        display.room = budget.new Read();
    }
}
