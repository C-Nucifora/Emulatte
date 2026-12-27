package org.local.emulatte.guest;

import android.os.SystemClock;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.function.BooleanSupplier;

/** Drive the real watch with a label that stays stale until Android clears its cache. */
final class A11yQueuedReadTest {
    private final A11yBridge bridge = new A11yBridge();
    private final Displays displays = new Displays(bridge);
    private final List<A11yBudget.Read> busy = new ArrayList<>();
    private final List<String> reads = new ArrayList<>();
    private int polls;

    public static void main(String[] args) throws Exception {
        new A11yQueuedReadTest().queuedClick();
        for (Rejection reason : Rejection.values()) {
            new A11yQueuedReadTest().rejectedClick(reason);
        }
        for (Phase phase : Phase.values()) {
            new A11yQueuedReadTest().during(phase);
        }
        queued(false);
        queued(true);
        animation();
        System.out.println("pass: clicks while waiting for screen memory");
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    private A11ySchedule schedule() {
        return bridge.watches.iterator().next().schedule;
    }

    private void click() {
        int id = bridge.ids.of(new A11yNode.Key(42, 81));
        JSONObject request = new JSONObject(Map.of("display", 7, "node", id,
                "grant", "test", "action", "click"));
        try {
            A11yActor.act(bridge, displays, request);
        } catch (RequestException e) {
            throw new AssertionError(e);
        }
    }

    private void fillBudget() {
        try {
            while (A11yBudget.SHARED.available() >= A11yBudget.READ) {
                A11yBudget.Read room = A11yBudget.SHARED.new Read();
                busy.add(room);
                check(room.enter(0));
            }
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
    }

    private void queuedClick() throws Exception {
        long total = A11yBudget.SHARED.available();
        bridge.onServiceConnected();
        SystemClock.now = 0;
        AccessibilityNodeInfo button = new AccessibilityNodeInfo(42, 81, "Hide") {
            @Override public String getText() {
                String label = switch (bridge.clears) {
                    case 0 -> "Hide";
                    case 1 -> "Opening";
                    default -> "Reveal";
                };
                reads.add(label);
                return label;
            }
        };
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, button)));
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> {} // First snapshot publishes the button.
                case 2 -> {
                    fillBudget();
                    schedule().request(SystemClock.now = 100);
                }
                case 3 -> {
                    // The queued watch checks its connection between admission attempts.
                    check(reads.size() == 1);
                    SystemClock.now = 200;
                    click();
                    busy.forEach(A11yBudget.Read::close);
                    busy.clear();
                }
                case 4 -> {
                    if (!reads.equals(List.of("Hide", "Opening"))) {
                        throw new AssertionError("first available read after click: " + reads);
                    }
                    check(schedule().next() == 700);
                    SystemClock.now = 700;
                }
                default -> { return true; }
            }
            return false;
        };
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, out);
            check(reads.equals(List.of("Hide", "Opening", "Reveal")));
            check(out.toString(StandardCharsets.UTF_8).contains("Reveal"));
        } finally {
            busy.forEach(A11yBudget.Read::close);
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    private enum Rejection { READ, ACCEPT, SETTLED, OVERDUE, LOCK }

    /** A failed fresh read leaves a stale label in Android until the next clear. */
    private void rejectedClick(Rejection reason) throws Exception {
        long total = A11yBudget.SHARED.available();
        bridge.onServiceConnected();
        SystemClock.now = 0;
        AccessibilityNodeInfo button = new AccessibilityNodeInfo(42, 81, "Hide");
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, button)));
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        boolean lock = reason == Rejection.LOCK;
        boolean settled = reason == Rejection.SETTLED;
        int rejectAt = settled ? 3 : 2;
        bridge.onClear = () -> button.text = polls == rejectAt ? "Stale" : "Fresh " + polls;
        button.onRead = () -> {
            if (polls == rejectAt && !lock) {
                if (reason == Rejection.ACCEPT) {
                    GuestApplication.onCheck = () -> {
                        GuestApplication.onCheck = () -> {};
                        A11yEditor.start(7, 0x81);
                    };
                } else {
                    A11yEditor.start(7, 0x81);
                }
            }
        };
        A11ySession.stop = () -> {
            polls++;
            if (polls == 2) {
                SystemClock.now = 100;
                click();
                if (lock) {
                    fillBudget();
                }
            } else if (lock && polls == 3) {
                GuestApplication.locked = true;
                busy.forEach(A11yBudget.Read::close);
                busy.clear();
            } else if (settled && polls == 3) {
                check(schedule().next() == 600 && bridge.clears == 1);
                SystemClock.now = 600;
            } else if (polls == rejectAt + (lock ? 2 : 1)) {
                GuestApplication.locked = false;
                A11yEditor.current().finish();
                check(!out.toString(StandardCharsets.UTF_8).contains("Stale"));
                SystemClock.now = reason == Rejection.OVERDUE ? 800 : SystemClock.now + 100;
            } else if (polls > rejectAt + 1) {
                String sent = out.toString(StandardCharsets.UTF_8);
                if (!sent.contains("Fresh " + (polls - 1)) || sent.contains("Stale")) {
                    throw new AssertionError("stale retry after " + reason);
                }
                if (settled || bridge.clears == (lock ? 2 : 3)) {
                    return true;
                }
                check(schedule().next() == Math.max(600, SystemClock.now + 100));
                SystemClock.now = schedule().next();
            }
            return false;
        };
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, out);
            check(bridge.clears == (lock ? 2 : 3));
        } finally {
            busy.forEach(A11yBudget.Read::close);
            GuestApplication.locked = false;
            GuestApplication.onCheck = () -> {};
            A11yEditor.current().finish();
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    private enum Phase { CLEAR, READ, SEND }

    private void during(Phase phase) throws Exception {
        long total = A11yBudget.SHARED.available();
        bridge.onServiceConnected();
        SystemClock.now = 0;
        AccessibilityNodeInfo button = new AccessibilityNodeInfo(42, 81, "Hide");
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, button)));
        Runnable later = () -> {
            if (polls == 2) {
                click();
            }
        };
        if (phase == Phase.CLEAR) {
            bridge.onClear = later;
        } else if (phase == Phase.READ) {
            button.onRead = later;
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override public void write(byte[] bytes) {
                if (phase == Phase.SEND
                        && new String(bytes, StandardCharsets.UTF_8).contains("Opening")) {
                    later.run();
                }
                writeBytes(bytes);
            }
        };
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> {}
                case 2 -> {
                    button.text = "Opening";
                    SystemClock.now = 100;
                    click();
                }
                case 3 -> {
                    check(bridge.clears == 1 && schedule().next() == 200);
                    SystemClock.now = 200;
                }
                case 4 -> {
                    check(bridge.clears == 2 && schedule().next() == 600);
                    SystemClock.now = 600;
                }
                default -> { return true; }
            }
            return false;
        };
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, out);
            check(polls == 5 && bridge.clears == 3);
        } finally {
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    /** Even an already fresh turn must pick up queued clicks, once, without jumping the line. */
    private static void queued(boolean fresh) throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        if (fresh) {
            schedule.clicked(0);
        }
        A11ySchedule.Work work = schedule.take(0);
        int[] clears = {0};
        BooleanSupplier claim = () ->
                schedule.takeClick() || work == A11ySchedule.Work.REREAD;
        try (A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read first = budget.new Read()) {
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0));
                    check(!first.enter(0));
                    check(!next.enter(0, cache, () -> false, claim, 0));
                    schedule.clicked(10);
                }
                check(!next.enter(0, cache, () -> false, claim, 0));
                check(schedule.next() == 10 && first.enter(0));
                schedule.clicked(20);
                schedule.changed(300);
            }
            check(next.enter(0, cache, () -> ++clears[0] == 1, claim, 0));
            check(next.reread() && next.fresh() && clears[0] == 1);
            // A long queue outlasted the click timer. The settled read must still run.
            schedule.finished(600, 0);
            check(schedule.take(700) == A11ySchedule.Work.REREAD);
            check(schedule.next() == 800);
        }
        check(budget.available() == A11yBudget.READ);
    }

    private static void animation() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        for (int start = 0; start < 10_000; start += 200) {
            check(schedule.take(start) == A11ySchedule.Work.READ);
            try (A11yBudget.Read read = budget.new Read()) {
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0));
                    check(!read.enter(0, cache, () -> false, schedule::takeClick, 0));
                    for (int t = start; t < start + 100; t++) {
                        schedule.changed(t);
                    }
                }
                check(read.enter(0, cache, () -> false, schedule::takeClick, 0));
                check(!read.fresh() && !read.reread());
                schedule.finished(start + 100, 0);
                check(schedule.next() == start + 200);
            }
        }
        check(schedule.take(10_000) == A11ySchedule.Work.READ);
        check(schedule.take(10_599) == A11ySchedule.Work.REREAD);
        check(schedule.next() == Long.MAX_VALUE);
    }
}
