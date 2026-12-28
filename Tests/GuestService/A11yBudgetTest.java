package org.local.emulatte.guest;

import android.os.SystemClock;
import android.system.Os;
import android.view.Display;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.lang.management.ManagementFactory;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;

/** Hold real watch loops at the Android and socket boundaries, with a guest-sized heap. */
final class A11yBudgetTest {
    private static final BooleanSupplier CACHED = () -> false;

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    public static void main(String[] args) throws Exception {
        accounting(192, 4);
        accounting(256, 5);
        buttonPage(false);
        buttonPage(true);
        repeatScreen(false);
        repeatScreen(true);
        cacheOverlap();
        editWhileWaitingForCache();
        reclaimBeforeRetry(false);
        reclaimBeforeRetry(true);
        admission();
        lostAdmission();
        pressureClick(false);
        pressureClick(true);
        displaced(192L << 20, Long.MAX_VALUE, false);
        displaced(96L << 20, 34L << 20, false);
        displaced(192L << 20, Long.MAX_VALUE, true);
        afterEdit(false);
        afterEdit(true);
        afterPublish(true, false);
        afterPublish(false, false);
        afterPublish(false, true);
        afterPublish(true, true);
        displacedAfterEdit(false);
        displacedAfterEdit(true);
        afterGrowth(false);
        afterGrowth(true);
        protectedClick();
        pressurePeers();
        settledClick();
        clickWake();
        expiredCommit();
        editorWake(A11yEditor::disconnected);
        editorWake(editor -> editor.connected(7));
        editorWake(editor -> A11yEditor.start(8, 1));
        editorWake(A11yEditor::finish);
        replacementClickDuringEdit();
        editDuringClear(false, false);
        editDuringClear(true, false);
        editDuringClear(false, true);
        editDuringClear(true, true);
        for (Blocker blocker : Blocker.values()) {
            for (Arrival arrival : Arrival.values()) {
                stalledPeer(blocker, arrival);
            }
        }
        continuousTraffic(1, false, false);
        continuousTraffic(4, false, false);
        continuousTraffic(4, true, false);
        continuousTraffic(4, false, true);
        continuousTraffic(4, true, true);
        cancelWait();
        retryScreen(false);
        retryScreen(true);
        rejectedFull(false);
        rejectedFull(true);
        shrinkingScreen(false);
        shrinkingScreen(true);
        replacedSocket(false);
        replacedSocket(true);
        fifteen();
        System.out.println("pass: shared screen memory, stalled read, replacement and blocked writes");
    }

    private static void accounting(int heap, int count) throws Exception {
        A11yBudget budget = new A11yBudget((long) heap << 20);
        long total = (long) heap << 19;
        check(budget.available() == total);
        A11yBudget.Cache cache = budget.new Cache();
        List<A11yBudget.Read> active = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            A11yBudget.Read read = budget.new Read();
            check(read.enter(0));
            active.add(read);
        }
        check(budget.available() == total - count * 24_674_304L);
        try (A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read waiting = budget.new Read()) {
                check(!waiting.enter(0) && !next.enter(0));
                active.remove(0).close();
                check(!next.enter(0)); // The first waiter owns the next turn.
            }
            check(next.enter(0, cache, () -> true, CACHED, 0));
            check(!next.view(Integer.MAX_VALUE));
            check(!next.frame(Integer.MAX_VALUE));
            check(!next.retain(total, 0));
            check(budget.available() >= 0);
        }
        active.forEach(A11yBudget.Read::close);
        check(budget.available() == total);

        long kept;
        try (A11yBudget.Read read = budget.new Read()) {
            check(read.enter(0, cache, () -> true, CACHED, 0));
            check(read.view(500) && read.frame(10_000));
            check(read.retain(6_000, 0));
            read.cached();
            read.sending(true);
            check(budget.available() < total - 16_000);
            kept = read.publish();
        }
        check(budget.available() == total - kept - 2_024);
        cache.clear(() -> {
            check(budget.available() == total - 6_000 - 2_024);
            return true;
        });
        try (A11yBudget.Read failed = budget.new Read()) {
            check(failed.enter(0) && failed.retain(7_000, kept));
            failed.sending(false);
            check(budget.available() == total - kept - 7_000);
        }
        check(budget.available() == total - kept);
        try (A11yBudget.Read smaller = budget.new Read()) {
            check(smaller.enter(0) && smaller.retain(500, kept));
            smaller.sending(false);
            check(budget.available() == total - kept - 500);
            kept = smaller.publish();
        }
        check(kept == 500 && budget.available() == total - kept);
        budget.forget(kept);
        check(budget.available() == total && budget.canGrow(total - A11yBudget.READ));
    }

    /** The settled 40 by 60 page can hide one short reply during taps or scrolling. */
    private static void buttonPage(boolean japanese) throws Exception {
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        long total = A11yBudget.SHARED.available();
        int[] seq = {0};
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(7, 1, "screen");
        for (int i = 0; i < 2_409; i++) {
            String label = i < 2_400 ? i + (japanese ? "語".repeat(144) : "") : "control";
            root.children.add(new AccessibilityNodeInfo(7, i + 2, label) {
                @Override public void writeToParcel(android.os.Parcel parcel, int flags) {
                    // Vary the cost of one read beyond the previous prediction. The Latin
                    // page runs out during the walk, the Japanese page while encoding.
                    parcel.size = japanese ? 2_090 : 1_800;
                    if (seq[0] == (japanese ? 6 : 7)) {
                        parcel.size += japanese ? 180 : 600;
                    }
                }
            });
        }
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(7, 7, root)));
        SystemClock.now = 0;
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11ySession.stop = () -> {
            if (seq[0] != 0) {
                String frame = out.toString(java.nio.charset.StandardCharsets.UTF_8);
                int count = bridge.nodes.get(7).size();
                if (count != 2_411 || !frame.contains("\"truncated\":false")
                        || !frame.contains("\"seq\":" + seq[0] + ",")) {
                    throw new AssertionError((japanese ? "Japanese" : "Latin")
                            + " sequence " + seq[0] + " sent " + count);
                }
                out.reset();
            }
            if (++seq[0] > 18) {
                return true;
            }
            root.text = "tap " + seq[0];
            bridge.watches.iterator().next().schedule.request(SystemClock.now += 500);
            return false;
        };
        try {
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", 7, "grant", "test")), null, out);
            check(seq[0] == 19);
        } finally {
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    /** A repeated read must not shrink because the previous visits filled the cache budget. */
    private static void repeatScreen(boolean huge) throws Exception {
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        long total = A11yBudget.SHARED.available();
        int[] reads = {0};
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(7, 1, "screen");
        for (int n = 2; n <= 2_000; n++) {
            AccessibilityNodeInfo row = new AccessibilityNodeInfo(7, n,
                    huge ? "x".repeat(1_500) : "text") {
                @Override public void writeToParcel(android.os.Parcel parcel, int flags) {
                    parcel.size = huge ? 51_200 : 3_584;
                }
            };
            row.onRead = () -> reads[0]++;
            root.children.add(row);
        }
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(7, 7, root)));
        SystemClock.now = 0;
        int[] turns = {0};
        A11ySession.stop = () -> {
            if (++turns[0] > 1) {
                int sent = bridge.nodes.get(7).size();
                if (huge) {
                    check(bridge.clears == 1 && reads[0] > 400 && sent == reads[0] + 2);
                    check(total - A11yBudget.SHARED.available() == 1024 + 320L * sent);
                    return true;
                }
                check(reads[0] == 1_999 && sent == 2_001);
                reads[0] = 0;
                root.text = "screen " + turns[0];
                bridge.watches.iterator().next().schedule.request(SystemClock.now += 100);
            }
            return turns[0] > 6;
        };
        try {
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", 7, "grant", "test")), null,
                    OutputStream.nullOutputStream());
            check(huge || (turns[0] == 7 && bridge.clears == 1));
        } finally {
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    private static void cacheOverlap() throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        long total = budget.available();
        try (A11yBudget.Read one = budget.new Read();
                A11yBudget.Read two = budget.new Read()) {
            check(one.enter(0, cache, () -> true, CACHED, 0));
            check(two.enter(0, cache, () -> true, CACHED, 0));
            check(one.view(5_000) && two.view(3_000));
            cache.clear(() -> true);
            check(budget.available() == total - 2 * A11yBudget.READ);
            check(two.view(2_000));
            one.cached();
            two.cached();
        }
        check(budget.available() == total - 5_024);
        try {
            cache.clear(() -> { throw new AssertionError("clear failed"); });
            throw new AssertionError("lost error");
        } catch (AssertionError expected) {
            check("clear failed".equals(expected.getMessage()));
        }
        check(budget.available() == total - 5_024);
        try {
            cache.clear(() -> false);
            throw new AssertionError("missing cache");
        } catch (IllegalStateException expected) {
            check(budget.available() == total - 5_024);
        }
        // A prediction alone must not clear the cache while another app is answering.
        try (A11yBudget.Read slow = budget.new Read();
                A11yBudget.Read other = budget.new Read()) {
            check(slow.enter(0, cache, () -> true, CACHED, 0));
            check(!other.enter(0, cache, () -> false, CACHED, total));
            check(!other.fresh());
            check(slow.view(200));
            cache.disconnect();
        }
        check(budget.available() == total);
    }

    /** A blocked writer owns no prefetch. Clear old copies before discarding a whole walk. */
    private static void reclaimBeforeRetry(boolean frame) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        long total = budget.available();
        try (A11yBudget.Read old = budget.new Read()) {
            check(old.enter(0, cache, () -> true, CACHED, 0));
            for (int i = 0; i < 200; i++) {
                check(old.view(99_600));
            }
        }
        check(total - budget.available() == 40_044_800);
        int[] clears = {0};
        try (A11yBudget.Read writer = budget.new Read();
                A11yBudget.Read read = budget.new Read()) {
            check(writer.enter(0) && writer.frame(1_200_000) && writer.retain(0, 0));
            writer.sending(true);
            check(read.enter(0, cache, () -> ++clears[0] == 1, CACHED, 0));
            for (int i = 0; i < (frame ? 270 : 320); i++) {
                check(read.view(50_000));
            }
            check(read.frame(frame ? 6_000_000 : 100_000));
            check(clears[0] == 1 && !read.retry() && budget.available() >= 0);
        }
        cache.disconnect();
        check(budget.available() == total);
    }

    /** A first waiter with enough reclaimable cache need not sleep until its idle check. */
    private static void admission() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        try (A11yBudget.Read one = budget.new Read()) {
            check(one.enter(0, cache, () -> true, CACHED, 0) && one.view(500));
        }
        check(budget.available() == A11yBudget.READ - 2_024);
        try (A11yBudget.Read next = budget.new Read()) {
            check(next.enter(0, cache, () -> true, CACHED, 0));
            check(next.fresh() && !next.reread());
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** A borrower can take the room freed while Android is clearing the cache. */
    private static void lostAdmission() throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        long total = budget.available();
        int[] clears = {0};
        A11ySchedule schedule = new A11ySchedule(0);
        check(schedule.take(0) == A11ySchedule.Work.READ);
        schedule.clicked(1);
        try (A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read borrower = budget.new Read()) {
                check(borrower.enter(0, cache, () -> true, CACHED, 0));
                check(!next.enter(0, cache, () -> {
                    clears[0]++;
                    schedule.clicked(2);
                    check(borrower.view(5_200_000));
                    return true;
                }, schedule::takeClick, 0, schedule));
                check(borrower.view(100)); // Android has refilled the cache.
            }
            check(next.enter(0, cache, () -> ++clears[0] == 2, schedule::takeClick, 0, schedule));
            check(next.reread() && next.fresh() && clears[0] == 2);
            check(schedule.actionPending() && schedule.take(2) == A11ySchedule.Work.REREAD);
        }
        check(budget.available() == total);
    }

    /** A pressure clear can lose admission before the walk claims a queued click. */
    private static void pressureClick(boolean lose) throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        long total = budget.available();
        try (A11yBudget.Read old = budget.new Read()) {
            check(old.enter(0, cache, () -> true, CACHED, 0) && old.view(500));
        }
        A11ySchedule schedule = new A11ySchedule(0);
        check(schedule.take(0) == A11ySchedule.Work.READ);
        int[] clears = {0};
        try (A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read borrower = budget.new Read()) {
                check(borrower.enter(0));
                boolean admitted = next.enter(0, cache, () -> {
                    clears[0]++;
                    if (lose) {
                        check(borrower.frame(22_000_000));
                    } else {
                        schedule.clicked(1);
                    }
                    return true;
                }, schedule::takeClick, 0, schedule);
                check(admitted != lose && clears[0] == 1);
                if (lose) {
                    schedule.clicked(1);
                }
            }
            if (lose) {
                check(next.enter(0, cache, () -> ++clears[0] == 2, schedule::takeClick, 0, schedule));
                check(next.reread() && next.fresh() && clears[0] == 2 && !schedule.actionPending());
            } else {
                check(!next.reread() && next.fresh() && clears[0] == 1 && schedule.actionPending());
                check(schedule.take(1) == A11ySchedule.Work.REREAD);
            }
            check(schedule.next() == 501);
        }
        check(budget.available() == total);
    }

    /** The notification that admitted a click cannot give away the displaced read's turn. */
    private static void displaced(long heap, long demand, boolean stalled) throws Exception {
        A11yBudget budget = new A11yBudget(heap);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule one = new A11ySchedule(0);
        A11ySchedule two = new A11ySchedule(0);
        one.clicked(0);
        two.clicked(0);
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read second = budget.new Read();
                A11yBudget.Read ordinary = budget.new Read()) {
            try (A11yBudget.Read first = budget.new Read()) {
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                    check(!large.enter(0, cache, () -> true, CACHED, demand));
                    check(!first.enter(0, cache, () -> true, one::takeClick, 0, one));
                    check(!second.enter(0, cache, () -> true, two::takeClick, 0, two));
                    check(!ordinary.enter(0));
                }
                check(first.enter(0, cache, () -> true, one::takeClick, 0, one));
                check(!large.enter(0, cache, () -> true, CACHED, demand));
                check(!second.enter(0, cache, () -> true, two::takeClick, 0, two));
                check(!ordinary.enter(0));
                if (stalled) {
                    // If the click itself hangs, the next check lets healthy watches through.
                    check(!large.enter(0, cache, () -> true, CACHED, demand));
                    check(second.enter(0, cache, () -> true, two::takeClick, 0, two));
                    check(ordinary.enter(0));
                }
            }
            if (!stalled) {
                check(!second.enter(0, cache, () -> true, two::takeClick, 0, two));
                check(large.enter(0, cache, () -> true, CACHED, demand));
            }
        }
        check(budget.available() == heap / 2);
    }

    /** The edit took the first turn. Only a full retry needs the edit itself to finish. */
    private static void afterEdit(boolean full) throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        long demand = full ? Long.MAX_VALUE : 0;
        A11ySchedule edit = new A11ySchedule(0);
        A11ySchedule click = new A11ySchedule(0);
        try (A11yBudget.Read first = budget.new Read();
                A11yBudget.Read next = budget.new Read();
                A11yBudget.Read last = budget.new Read();
                A11yBudget.Read again = budget.new Read()) {
            try (A11yBudget.Read press = budget.new Read()) {
                try (A11yBudget.Read typing = budget.new Read()) {
                    try (A11yBudget.Read busy = budget.new Read()) {
                        check(busy.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                        check(!first.enter(0));
                        check(!next.enter(0, cache, () -> true, CACHED, demand));
                        check(!last.enter(0, cache, () -> true, CACHED, demand));
                    }
                    check(edit.committed(() -> true));
                    check(typing.enter(0, cache, () -> true, CACHED, 0, edit));
                    check(first.enter(0));
                    if (full) {
                        first.sending(false);
                    }
                    check(!next.enter(0, cache, () -> true, CACHED, demand));
                    check(!last.enter(0, cache, () -> true, CACHED, demand));
                    click.clicked(1);
                    check(!press.enter(0, cache, () -> false, click::takeClick, demand, click));
                }
                check(press.enter(0, cache, () -> true, click::takeClick, demand, click) != full);
                check(click.actionPending() == full);
            }
            click.clicked(2);
            check(!again.enter(0, cache, () -> false, click::takeClick, 0, click));
            check(next.enter(0, cache, () -> true, CACHED, demand));
        }
        check(budget.available() == 2 * A11yBudget.READ);
    }

    /** Only a changed reply still holds memory after publishing its targets. */
    private static void afterPublish(boolean closeFirst, boolean changed) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule edit = new A11ySchedule(0);
        A11ySchedule click = new A11ySchedule(0);
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read press = budget.new Read()) {
            try (A11yBudget.Read first = budget.new Read();
                    A11yBudget.Read typing = budget.new Read()) {
                try (A11yBudget.Read small = budget.new Read()) {
                    try (A11yBudget.Read busy = budget.new Read()) {
                        check(busy.enter(0, cache, () -> true, CACHED, 70L << 20));
                        check(!first.enter(0, cache, () -> true, CACHED, 30L << 20));
                        check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
                        check(small.enter(0));
                    }
                    check(edit.committed(() -> true));
                    check(typing.enter(0, cache, () -> true, CACHED, 0, edit));
                    check(first.enter(0, cache, () -> true, CACHED, 30L << 20));
                    check(small.retain(1_024, 0));
                    small.sending(changed);
                    check(small.publish() == 1_024);
                    if (!closeFirst) {
                        check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
                    }
                }
                if (closeFirst) {
                    check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
                }
            }
            click.clicked(1);
            boolean admitted = press.enter(0, cache, () -> true, click::takeClick, 50L << 20, click);
            check(admitted == (closeFirst || !changed));
        }
        budget.forget(1_024);
        check(budget.available() == 96L << 20);
    }

    /** Yielding to a compatible edit must not give a later click a second idle interval. */
    private static void displacedAfterEdit(boolean yieldToEdit) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule edit = new A11ySchedule(0);
        A11ySchedule one = new A11ySchedule(0);
        A11ySchedule two = new A11ySchedule(0);
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read press = budget.new Read();
                A11yBudget.Read second = budget.new Read()) {
            try (A11yBudget.Read first = budget.new Read();
                    A11yBudget.Read typing = budget.new Read()) {
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0, cache, () -> true, CACHED, 70L << 20));
                    check(!first.enter(0, cache, () -> true, CACHED, 30L << 20));
                    check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
                }
                check(edit.committed(() -> true));
                check(typing.enter(0, cache, () -> true, CACHED, 0, edit));
                check(first.enter(0, cache, () -> true, CACHED, 30L << 20));
                if (yieldToEdit) {
                    check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
                }
            }
            one.clicked(1);
            check(press.enter(0, cache, () -> true, one::takeClick, 50L << 20, one));
            check(budget.available() == 46L << 20);
            two.clicked(2);
            check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
            check(!second.enter(0, cache, () -> true, two::takeClick, 0, two));
            check(!large.enter(0, cache, () -> true, CACHED, 55L << 20));
            check(second.enter(0, cache, () -> true, two::takeClick, 0, two));
        }
        check(budget.available() == 96L << 20);
    }

    /** Publishing another screen can make a once-compatible pair too large. */
    private static void afterGrowth(boolean publish) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        long targets = 1L << 20;
        long demand = budget.available() - A11yBudget.READ - targets / 2;
        A11ySchedule one = new A11ySchedule(0);
        A11ySchedule two = new A11ySchedule(0);
        one.clicked(0);
        two.clicked(0);
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read second = budget.new Read()) {
            try (A11yBudget.Read press = budget.new Read()) {
                try (A11yBudget.Read first = budget.new Read()) {
                    try (A11yBudget.Read busy = budget.new Read()) {
                        check(busy.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                        check(!first.enter(0));
                        check(!large.enter(0, cache, () -> true, CACHED, demand));
                        check(!press.enter(0, cache, () -> true, one::takeClick, 0, one));
                    }
                    check(press.enter(0, cache, () -> true, one::takeClick, 0, one));
                    check(first.enter(0));
                    if (publish) {
                        check(first.retain(targets, 0));
                        first.sending(false);
                        check(first.publish() == targets);
                    } else {
                        // Growth inside the click's reservation must count only once.
                        check(press.retain(targets, 0));
                        check(first.frame((int) targets));
                        first.sending(true);
                    }
                    check(budget.available() < demand);
                    check(!large.enter(0, cache, () -> true, CACHED, demand));
                }
            }
            check(second.enter(0, cache, () -> true, two::takeClick, 0, two) != publish);
            check(large.enter(0, cache, () -> true, CACHED, demand));
        }
        if (publish) {
            budget.forget(targets);
        }
        check(budget.available() == 96L << 20);
    }

    /** Protection from younger clicks still lets a window use its own click. */
    private static void protectedClick() throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule next = new A11ySchedule(0);
        A11ySchedule other = new A11ySchedule(0);
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read small = budget.new Read()) {
            try (A11yBudget.Read held = budget.new Read();
                    A11yBudget.Read clicked = budget.new Read()) {
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(held.enter(0) && busy.enter(0));
                    check(!large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                    check(!small.enter(0, cache, () -> true, next::takeClick, 0, next));
                }
                other.clicked(1);
                check(clicked.enter(0, cache, () -> true, other::takeClick, 0, other));
            }
            next.clicked(2);
            check(!large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
            check(small.enter(0, cache, () -> true, next::takeClick, 0, next));
            check(small.fresh() && !next.actionPending());
        }
    }

    /** A pressure clear races two clicks. The older watch must not sleep behind itself. */
    private static void pressurePeers() throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        try (A11yBudget.Read old = budget.new Read()) {
            check(old.enter(0, cache, () -> true, CACHED, 0) && old.view(500));
        }
        A11ySchedule one = new A11ySchedule(0);
        A11ySchedule two = new A11ySchedule(0);
        check(one.take(0) == A11ySchedule.Work.READ);
        try (A11yBudget.Read walker = budget.new Read();
                A11yBudget.Read next = budget.new Read();
                A11yBudget.Read other = budget.new Read()) {
            check(walker.enter(0, cache, () -> true, CACHED, 0));
            check(!next.enter(0, cache, () -> false, one::takeClick, 0, one));
            check(!other.enter(0, cache, () -> false, two::takeClick, 0, two));
            walker.cached();
            check(next.enter(0, cache, () -> {
                one.clicked(1);
                two.clicked(2);
                return true;
            }, one::takeClick, 0, one));
            check(next.fresh() && !next.reread() && one.actionPending());
            check(one.take(2) == A11ySchedule.Work.REREAD);
            next.sending(false);
            check(other.enter(0, cache, () -> true, two::takeClick, 0, two));
            check(other.fresh() && !two.actionPending());
        }
    }

    /** A settled reread that lost admission can still claim a later click. */
    private static void settledClick() throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        schedule.changed(0);
        check(schedule.take(500) == A11ySchedule.Work.REREAD);
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read borrower = budget.new Read()) {
                check(borrower.enter(0, cache, () -> true, CACHED, 0));
                check(!large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                check(!next.enter(0, cache, () -> {
                    check(borrower.view(5_200_000));
                    return true;
                }, () -> true, 0, schedule));
            }
            schedule.clicked(501);
            check(!large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
            check(next.enter(0, cache, () -> true, schedule::takeClick, 0, schedule));
            check(next.fresh() && next.reread() && !schedule.actionPending());
            check(!schedule.takeClick() && schedule.next() == 1_001);
        }
    }

    /** An editor can change while turn() is checking whether this read can pass an older one. */
    private static void expiredCommit() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        check(schedule.take(0) == A11ySchedule.Work.READ);
        try (A11yBudget.Read first = budget.new Read();
                A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read held = budget.new Read()) {
                check(held.enter(0));
                check(!first.enter(0));
                check(!next.enter(0, cache, () -> true, CACHED, 0, schedule));
            }
            // Eligible while checking the older reader and our own place. Gone at takeAction().
            int[] checks = {0};
            check(schedule.committed(() -> ++checks[0] <= 2));
            check(!next.enter(0, cache, () -> false, CACHED, 0, schedule));
            check(checks[0] == 3 && !schedule.actionPending() && !next.reread());
            check(first.enter(0));
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** A different display holds the cache until after the keyboard confirms a second edit. */
    private static void editWhileWaitingForCache() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        schedule.take(0);
        schedule.committed(() -> true);
        try (A11yBudget.Read edit = budget.new Read(true)) {
            FutureTask<Boolean> task = new FutureTask<>(
                    () -> edit.enter(0, cache, () -> true, CACHED, 0, schedule));
            Thread reader = new Thread(task, "edit waiting for cache");
            try {
                synchronized (cache) {
                    reader.start();
                    awaitCache(reader, cache);
                    check(!schedule.actionPending());
                    schedule.laterCommit(() -> true);
                }
                check(task.get(5, TimeUnit.SECONDS) && edit.fresh());
                schedule.startingFresh();
                schedule.finished(100, 20);
                check(schedule.next() == Long.MAX_VALUE);
            } finally {
                task.cancel(true);
                reader.join();
            }
        }
        check(budget.available() == A11yBudget.READ);
    }

    // Claiming the edit alone is too early. The reader must have reached Cache.clear().
    private static void awaitCache(Thread reader, A11yBudget.Cache cache) {
        var threads = ManagementFactory.getThreadMXBean();
        long start = System.nanoTime();
        while (System.nanoTime() - start < TimeUnit.SECONDS.toNanos(5)) {
            var info = threads.getThreadInfo(reader.getId());
            check(info != null);
            if (info.getThreadState() == Thread.State.BLOCKED
                    && info.getLockOwnerId() == Thread.currentThread().getId()
                    && info.getLockInfo().getIdentityHashCode() == System.identityHashCode(cache)) {
                return;
            }
            Thread.yield();
        }
        throw new AssertionError("Reader did not wait for the cache");
    }

    /** A click fits as soon as the edit ahead of it expires, even if no memory is released. */
    private static void editorWake(Consumer<A11yEditor> end) throws Exception {
        A11yBudget budget = A11yBudget.SHARED;
        long total = budget.available();
        A11yBudget.Cache cache = budget.new Cache();
        A11yEditor editor = A11yEditor.start(7, 1);
        editor.connected(7);
        A11yEditor.Input input = editor.input(7);
        input.requested = true;
        A11ySchedule typing = new A11ySchedule(0);
        typing.committed(() -> editor.input(7) == input);
        A11ySchedule click = new A11ySchedule(0);
        click.clicked(1);
        try (A11yBudget.Read edit = budget.new Read(true);
                A11yBudget.Read borrower = budget.new Read();
                A11yBudget.Read press = budget.new Read()) {
            try (A11yBudget.Read held = budget.new Read()) {
                check(held.enter(0));
                check(!edit.enter(0, cache, () -> true, CACHED, total, typing));
                check(borrower.enter(0));
            }
            check(!press.enter(0, cache, () -> true, click::takeClick, 0, click));
            CountDownLatch started = new CountDownLatch(1);
            FutureTask<Boolean> waiting = new FutureTask<>(() -> {
                synchronized (budget) {
                    started.countDown();
                    return press.enter(30_000, cache, () -> true, click::takeClick, 0, click);
                }
            });
            new Thread(waiting, "queued click").start();
            try {
                await(started);
                synchronized (budget) {
                    check(!waiting.isDone() && typing.actionPending());
                    end.accept(editor);
                }
                check(!waiting.get(5, TimeUnit.SECONDS));
                check(press.enter(0, cache, () -> true, click::takeClick, 0, click));
                check(edit.cancelled() && press.admittedAction() && press.fresh());
            } finally {
                waiting.cancel(true);
            }
        } finally {
            A11yEditor.current().finish();
        }
        check(budget.available() == total);
    }

    /** A late click from a replaced watch needs fresh data but cannot keep an early turn. */
    private static void replacementClickDuringEdit() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        schedule.take(0);
        schedule.finished(700, 700);
        boolean[] current = {true};
        schedule.committed(() -> current[0]);
        check(schedule.take(800) == A11ySchedule.Work.EDIT);
        schedule.clicked(801, false);
        try (A11yBudget.Read edit = budget.new Read(true)) {
            check(!edit.enter(0, cache, () -> {
                current[0] = false;
                return true;
            }, schedule::takeClick, 0, schedule));
            check(edit.cancelled() && !edit.admittedAction() && edit.reread());
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** Losing an editor must cost only the edit its turn, even after a second clear. */
    private static void editDuringClear(boolean lose, boolean click) throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        check(schedule.take(0) == A11ySchedule.Work.READ);
        boolean[] current = {true};
        int[] clears = {0};
        try (A11yBudget.Read first = budget.new Read();
                A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read held = budget.new Read()) {
                check(held.enter(0));
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0));
                    check(!first.enter(0));
                    check(!next.enter(0, cache, () -> false, CACHED, 0, schedule));
                }
                check(schedule.committed(() -> current[0]));
                if (click) {
                    schedule.clicked(1);
                }
                boolean admitted = next.enter(0, cache, () -> {
                    clears[0]++;
                    current[0] = false;
                    if (lose) {
                        check(held.frame(22_000_000));
                    }
                    return true;
                }, schedule::takeClick, 0, schedule);
                check(admitted == (click && !lose));
            }
            if (lose) {
                check(next.enter(0, cache, () -> {
                    clears[0]++;
                    return true;
                }, schedule::takeClick, 0, schedule) == click);
            }
            check(clears[0] == (lose && click ? 2 : 1));
            check(first.enter(0));
            if (!click) {
                check(next.enter(0, cache, () -> true, CACHED, 0, schedule));
            }
            check(!schedule.actionPending() && !schedule.takeClick());
        }
        check(budget.available() == 2 * A11yBudget.READ);
    }

    /** Only a queued watch that can change places needs to wake the budget on a click. */
    private static void clickWake() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        try (A11yBudget.Read read = budget.new Read();
                A11yBudget.Read cancelled = budget.new Read()) {
            try (A11yBudget.Read busy = budget.new Read()) {
                check(busy.enter(0));
                check(!read.enter(0, cache, () -> true, CACHED, 0, schedule));
                check(!cancelled.enter(0, cache, () -> true, CACHED, 0, new A11ySchedule(0)));
                cancelled.cancel();
                check(read.canPromote() && !cancelled.canPromote());
            }
            check(read.enter(0, cache, () -> true, CACHED, 0, schedule));
            check(!read.canPromote());
            read.cached();
            read.sending(true);
            check(!read.canPromote());
        }
    }

    private enum Blocker { WRITER, WALK, REVOKED, DISCONNECTED }
    private enum Arrival { FIRST, LATER, LATER_WITH_DEBT }

    /** Thirteen screens and a late arrival can pass a demand the stalled peer rules out. */
    private static void stalledPeer(Blocker blocker, Arrival arrival) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        long total = budget.available();
        A11yBudget.Cache cache = budget.new Cache();
        A11yBudget.Cache old = blocker == Blocker.DISCONNECTED ? budget.new Cache() : cache;
        boolean younger = arrival != Arrival.FIRST;
        long demand = younger || blocker == Blocker.WRITER ? Long.MAX_VALUE : 80L << 20;
        try (A11yBudget.Read large = budget.new Read();
                A11yBudget.Read overlap = budget.new Read();
                A11yBudget.Read later = budget.new Read()) {
            try (A11yBudget.Read held = budget.new Read()) {
                try (A11yBudget.Read original = budget.new Read()) {
                    if (younger) {
                        check(original.enter(0, cache, () -> true, CACHED, 0));
                        check(!large.enter(0, cache, () -> true, CACHED, demand));
                        if (arrival == Arrival.LATER_WITH_DEBT) {
                            check(original.view(534));
                        }
                    }
                    check(held.enter(0, old, () -> true, CACHED, 0));
                    switch (blocker) {
                        case WRITER -> {
                            check(held.frame(1_450_000));
                            held.cached();
                            check(held.retain(1_024, 0));
                            held.sending(true);
                        }
                        case WALK -> {}
                        case REVOKED -> held.cancel();
                        case DISCONNECTED -> {
                            held.cancel();
                            old.disconnect();
                        }
                    }
                }
                try (A11yBudget.Read first = budget.new Read()) {
                    if (younger) {
                        // The original reservation drained. Only the stalled borrower remains.
                        check(!first.enter(0));
                        check(!overlap.enter(0, cache, () -> true, CACHED, 0));
                    }
                    check(!large.enter(0, cache, () -> true, CACHED, demand));
                    if (younger) {
                        check(!overlap.enter(0, cache, () -> true, CACHED, 0));
                        first.cancel();
                        check(!first.enter(0));
                    }
                    check(overlap.enter(0, cache, () -> true, CACHED, 0));
                }
                for (int i = 0; i < 13; i++) {
                    try (A11yBudget.Read healthy = budget.new Read()) {
                        check(healthy.enter(0, cache, () -> true, CACHED, 0));
                        check(healthy.view(534) && healthy.frame(100_000));
                        healthy.cached();
                        check(healthy.retain(1_024, 0));
                        healthy.sending(true);
                        budget.forget(healthy.publish());
                    }
                }
                check(!large.enter(0, cache, () -> true, CACHED, demand));
            }
            // The stalled peer returned. A stream of new reads cannot keep
            // replacing the last borrower and starve the large screen.
            check(!later.enter(0, cache, () -> true, CACHED, 0));
            check(!large.enter(0, cache, () -> true, CACHED, demand));
            overlap.cached();
            overlap.sending(false);
            check(!later.enter(0, cache, () -> true, CACHED, 0));
            check(large.enter(0, cache, () -> true, CACHED, demand));
            check(budget.available() <= total - Math.min(demand, total));
            large.cached();
            large.sending(false);
            check(later.enter(0, cache, () -> true, CACHED, 0));
        }
        cache.disconnect();
        check(budget.available() == total);
    }

    /** Offer a replacement before each borrower releases its reservation. */
    private static void continuousTraffic(int checks, boolean clicked, boolean revoke) throws Exception {
        A11yBudget budget = new A11yBudget(192L << 20);
        A11yBudget.Cache cache = budget.new Cache();
        long total = budget.available();
        A11yBudget.Read active = budget.new Read();
        try (A11yBudget.Read large = budget.new Read()) {
            try (A11yBudget.Read original = budget.new Read()) {
                check(original.enter(0));
                check(!large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                check(active.enter(0));
            }
            // Each borrower holds on for at most this many checks. After that many
            // handoffs the next borrower must drain before its replacement can start.
            A11ySchedule schedule = new A11ySchedule(0);
            for (int round = 0; round <= checks; round++) {
                // A replacement watch can arrive before a cancelled Android call returns.
                if (revoke) {
                    active.cancel();
                }
                A11yBudget.Read next = budget.new Read();
                if (clicked) {
                    schedule.clicked(round);
                }
                check(!next.enter(0, cache, () -> true, schedule::takeClick, 0, schedule));
                boolean passed = false;
                for (int poll = 0; poll < checks && !passed; poll++) {
                    check(!large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
                    passed = next.enter(0, cache, () -> true, schedule::takeClick, 0, schedule);
                }
                active.close();
                active = next;
                check(passed == (round < checks));
            }
            check(large.enter(0, cache, () -> true, CACHED, Long.MAX_VALUE));
            check(budget.available() == 0);
            large.cached();
            large.sending(false);
            check(active.enter(0, cache, () -> true, schedule::takeClick, 0, schedule));
            check(active.reread() == clicked);
        } finally {
            active.close();
        }
        check(budget.available() == total);
    }

    /** Cancel in the wait, before a wait and between checking the socket and rejoining. */
    private static void cancelWait() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        try (A11yBudget.Read waiting = budget.new Read();
                A11yBudget.Read next = budget.new Read()) {
            CountDownLatch started = new CountDownLatch(1);
            FutureTask<Boolean> task;
            try (A11yBudget.Read busy = budget.new Read()) {
                check(busy.enter(0));
                task = new FutureTask<>(() -> {
                    synchronized (budget) {
                        started.countDown();
                        return waiting.enter(30_000);
                    }
                });
                new Thread(task, "waiting").start();
                await(started);
                waiting.cancel();
                check(!task.get(5, TimeUnit.SECONDS));
                check(!next.enter(0));
                next.cancel();
            }
            check(!waiting.enter(0) && !next.enter(0));
            try (A11yBudget.Read live = budget.new Read()) {
                check(live.enter(0));
            }
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** A partial walk or a short frame must not replace the last complete screen. */
    private static void retryScreen(boolean frame) throws Exception {
        long total = A11yBudget.SHARED.available();
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(7, 1, "first");
        int[] visits = {0};
        for (int i = 2; i <= 2_401; i++) {
            root.children.add(new AccessibilityNodeInfo(7, i, "row") {
                @Override public void writeToParcel(android.os.Parcel parcel, int flags) {
                    visits[0]++;
                    parcel.size = frame ? 1_300 : 2_090;
                }
            });
        }
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(7, 7, root)));
        List<A11yBudget.Read> others = new ArrayList<>();
        try {
            for (int i = 0; i < 3; i++) {
                A11yBudget.Read room = A11yBudget.SHARED.new Read();
                others.add(room);
                check(room.enter(0, bridge.cache, () -> true, CACHED, 0));
            }
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            int[] turns = {0};
            SystemClock.now = 0;
            A11ySession.stop = () -> {
                if (++turns[0] == 2) {
                    check(bridge.nodes.isEmpty() && !out.toString().contains("snapshot"));
                    check(bridge.clears == 0 && (frame ? visits[0] == 2_400 : visits[0] < 2_400));
                    others.forEach(A11yBudget.Read::close);
                    others.clear();
                    root.text = "complete";
                    SystemClock.now = 100;
                }
                return turns[0] == 3;
            };
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", 7, "grant", "test")), null, out);
            String wire = out.toString();
            check(turns[0] == 3 && wire.contains("complete") && !wire.contains("first")
                    && wire.contains("\"seq\":1,") && wire.contains("\"truncated\":false"));
        } finally {
            others.forEach(A11yBudget.Read::close);
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    /** Do not clear a rejected tree or clear twice when the same huge parcel still fails. */
    private static void rejectedFull(boolean reject) throws Exception {
        long total = A11yBudget.SHARED.available();
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(7, 1, "huge") {
            @Override public void writeToParcel(android.os.Parcel parcel, int flags) {
                parcel.size = Integer.MAX_VALUE;
                if (reject) {
                    A11yEditor.start(7, 0x81);
                }
            }
        };
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(7, 7, root)));
        try {
            if (!reject) {
                try (A11yBudget.Read old = A11yBudget.SHARED.new Read()) {
                    check(old.enter(0, bridge.cache, () -> true, CACHED, 0) && old.view(200));
                }
            }
            int[] turns = {0};
            A11ySession.stop = () -> ++turns[0] == 2;
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", 7, "grant", "test")), null, out);
            check(bridge.clears == (reject ? 0 : 1));
            check(out.toString().contains("\"truncated\":true") != reject);
        } finally {
            A11yEditor.current().finish();
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    /** Fill the retained space with other displays. Only the first display can make room. */
    private static void shrinkingScreen(boolean click) throws Exception {
        A11yBudget budget = A11yBudget.SHARED;
        long total = budget.available();
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(7, 1, "wide");
        for (int i = 2; i <= 100; i++) {
            root.children.add(new AccessibilityNodeInfo(7, i, "row"));
        }
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(7, 7, root)));
        long others = total - A11yBudget.READ - (1024 + 320 * 101);
        long held = 0;
        try {
            while (held < others) {
                try (A11yBudget.Read room = budget.new Read()) {
                    check(room.enter(0) && room.retain(Math.min(5_040_000, others - held), 0));
                    room.sending(false);
                    held += room.publish();
                }
            }
            SystemClock.now = 0;
            int[] turns = {0};
            A11ySession.stop = () -> {
                A11ySchedule schedule = bridge.watches.iterator().next().schedule;
                switch (++turns[0]) {
                    case 1 -> {}
                    case 2 -> {
                        check(bridge.nodes.get(7).size() == 101);
                        root.children.add(new AccessibilityNodeInfo(7, 101, "too many"));
                        if (click) {
                            schedule.clicked(SystemClock.now = 100);
                        } else {
                            schedule.request(SystemClock.now = 100);
                        }
                    }
                    case 3 -> {
                        // No retry every 100 ms when the display cannot grow.
                        check(schedule.next() == (click ? 600 : Long.MAX_VALUE));
                        // Release the cache debt so pressure alone cannot force a fresh read.
                        bridge.cache.clear(() -> true);
                        root.children.clear();
                        root.text = "small";
                        schedule.request(SystemClock.now = 200);
                    }
                    default -> {
                        check(bridge.nodes.get(7).size() == 2);
                        check(bridge.clears == (click ? 2 : 1));
                        return true;
                    }
                }
                return false;
            };
            ByteArrayOutputStream sent = new ByteArrayOutputStream();
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", 7, "grant", "test")), null, sent);
            check(turns[0] == 4 && sent.toString().contains("small")
                    && !sent.toString().contains("too many"));
        } finally {
            budget.forget(held);
            bridge.onDestroy();
        }
        check(budget.available() == total);
    }

    private static void await(CountDownLatch latch) {
        try {
            check(latch.await(30, TimeUnit.SECONDS));
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
    }

    private static FutureTask<Void> start(A11yBridge bridge, int display, OutputStream out) {
        FutureTask<Void> task = new FutureTask<>(() -> {
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", display, "grant", "test")), null, out);
            return null;
        });
        new Thread(task, "watch-" + display).start();
        return task;
    }

    /** Replacing a watch must break a write, even if nobody ever reads another byte. */
    private static void replacedSocket(boolean rebind) throws Exception {
        long total = A11yBudget.SHARED.available();
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(7, 1, "first frame");
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(7, 7, root)));
        A11ySession.stop = () -> {
            SystemClock.now += 200;
            return false;
        };
        CountDownLatch writing = new CountDownLatch(1);
        CountDownLatch shutdown = new CountDownLatch(1);
        Os.onShutdown = shutdown::countDown;
        try (FileInputStream in = new FileInputStream("/dev/null")) {
            OutputStream blocked = new OutputStream() {
                @Override public void write(int b) {}
                @Override public void write(byte[] bytes) throws IOException {
                    if (bytes.length > 1_000) {
                        writing.countDown();
                        await(shutdown);
                        throw new IOException("socket shut down");
                    }
                    if (new String(bytes, java.nio.charset.StandardCharsets.UTF_8).contains("first frame")) {
                        root.text = "second frame".repeat(1_000);
                        bridge.watches.iterator().next().schedule.request(SystemClock.now);
                    }
                }
            };
            FutureTask<Void> old = new FutureTask<>(() -> {
                A11yWatch.stream(bridge, new Displays(bridge),
                        new JSONObject(Map.of("display", 7, "grant", "test")), in, blocked);
                return null;
            });
            new Thread(old).start();
            try {
                await(writing);
                check(Os.writeTimeout == 5_000 && bridge.nodes.containsKey(7));
                if (rebind) {
                    bridge.onServiceConnected();
                } else {
                    start(bridge, 7, new OutputStream() {
                        @Override public void write(int b) throws IOException {
                            throw new IOException("replacement closed");
                        }
                    }).get(5, TimeUnit.SECONDS);
                }
                check(bridge.nodes.isEmpty() && shutdown.getCount() == 0);
                old.get(5, TimeUnit.SECONDS);
                check(Os.shutdown == in.getFD() && bridge.watches.isEmpty());
            } finally {
                shutdown.countDown();
                old.get(5, TimeUnit.SECONDS);
            }
        } finally {
            Os.onShutdown = null;
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    private static void fifteen() throws Exception {
        A11yBridge bridge = new A11yBridge();
        long total = Runtime.getRuntime().maxMemory() / 2;
        check(A11yBudget.SHARED.available() == total);
        bridge.onServiceConnected();
        A11ySession.stop = () -> false;
        CountDownLatch reading = new CountDownLatch(1);
        CountDownLatch resume = new CountDownLatch(1);
        CountDownLatch writing = new CountDownLatch(15);
        CountDownLatch close = new CountDownLatch(1);
        OutputStream blocked = new OutputStream() {
            @Override public void write(int b) {}
            @Override public void write(byte[] bytes) throws IOException {
                if (bytes.length > 1_000) {
                    writing.countDown();
                    await(close);
                    throw new IOException("peer closed");
                }
            }
        };
        bridge.displays.panels = new Display[15];
        for (int i = 1; i <= 15; i++) {
            bridge.displays.panels[i - 1] = new Display(i, i);
            AccessibilityNodeInfo root = new AccessibilityNodeInfo(i, 1, "screen");
            for (int n = 2; n < 2_500; n++) {
                root.children.add(new AccessibilityNodeInfo(i, n, "語".repeat(139)));
            }
            bridge.windows.put(i, List.of(new AccessibilityWindowInfo(i, i, root)));
        }
        List<FutureTask<Void>> sends = new ArrayList<>();
        try {
            AccessibilityNodeInfo old = new AccessibilityNodeInfo(1, 1, "obsolete");
            old.onRead = () -> {
                reading.countDown();
                await(resume);
            };
            var fresh = bridge.windows.put(1, List.of(new AccessibilityWindowInfo(1, 1, old)));
            ByteArrayOutputStream stale = new ByteArrayOutputStream();
            FutureTask<Void> earlier = start(bridge, 1, stale);
            await(reading);
            check(A11yBudget.SHARED.available() == total - A11yBudget.READ);
            bridge.windows.put(1, fresh);
            for (int i = 1; i <= 15; i++) {
                sends.add(start(bridge, i, blocked));
            }
            await(writing);
            // Nobody has received even the first complete frame.
            check(bridge.nodes.isEmpty());
            long used = total - A11yBudget.SHARED.available();
            check(used <= total && used > A11yBudget.READ + 15L * (1_000_000 + 2_500 * 320));
            resume.countDown();
            earlier.get(30, TimeUnit.SECONDS);
            check(!stale.toString().contains("snapshot") && bridge.nodes.isEmpty());
        } finally {
            resume.countDown();
            close.countDown();
            for (var send : sends) {
                send.get(30, TimeUnit.SECONDS);
            }
            bridge.onDestroy();
        }
        check(bridge.nodes.isEmpty() && bridge.watches.isEmpty());
        check(A11yBudget.SHARED.available() == total);
    }
}
