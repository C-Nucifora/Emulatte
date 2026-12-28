package org.local.emulatte.guest;

import android.os.Build;
import android.os.SystemClock;
import android.util.Log;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONObject;

import java.io.OutputStream;
import java.util.Collections;
import java.util.List;
import java.util.Map;

/** The test clock ticks once per sample, plus the time spent in each simulated call. */
final class ReadProfileTest {
    private static final String PROFILE = "log.tag.EmulatteLabProfile";

    private static final class View extends AccessibilityNodeInfo {
        boolean huge;
        int parcels;

        View(int id) {
            super(42, id, "private label");
        }

        @Override public AccessibilityNodeInfo getChild(int i, int flags) {
            SystemClock.nanos += 10;
            return super.getChild(i, flags);
        }

        @Override public AccessibilityNodeInfo getLabeledBy() {
            SystemClock.nanos += 20;
            return null;
        }

        @Override public void writeToParcel(android.os.Parcel parcel, int flags) {
            SystemClock.nanos += 30;
            parcels++;
            parcel.size = huge ? Integer.MAX_VALUE : 500;
        }

        @Override public int getConnectionId() {
            SystemClock.nanos += 40;
            return super.getConnectionId();
        }
    }

    private record Run(List<String> records, long samples, int largeParcels) {}

    private static Run run(int display) throws Exception {
        A11yBridge bridge = new A11yBridge();
        bridge.onServiceConnected();
        View root = new View(1);
        root.children.addAll(List.of(new View(2), new View(3)));
        View duplicate = new View(1);
        duplicate.huge = true;
        bridge.windows.put(display, List.of(new AccessibilityWindowInfo(42, display, root)));
        bridge.onClear = () -> {
            SystemClock.nanos += 50;
            SystemClock.now += 3;
        };
        Log.lines.clear();
        SystemClock.now = 1;
        SystemClock.samples = 0;
        int[] polls = {0};
        A11ySession.stop = () -> {
            A11ySchedule schedule = bridge.watches.iterator().next().schedule;
            if (++polls[0] == 2) {
                schedule.request(SystemClock.now += 100); // Same screen, no second frame.
            } else if (polls[0] == 3) {
                // A click clears at entry. Repeated large parcels fill even a large host
                // heap's budget, forcing a second clear without adding nodes to the tree.
                root.children.clear();
                root.children.addAll(Collections.nCopies(A11yTree.MAX_NODES, duplicate));
                schedule.clicked(SystemClock.now += 100);
            } else if (polls[0] == 4) {
                bridge.windows.clear();
                schedule.request(SystemClock.now += 100);
            }
            return polls[0] > 4;
        };
        try {
            A11yWatch.stream(bridge, new Displays(bridge),
                    new JSONObject(Map.of("display", display, "grant", "test")),
                    null, OutputStream.nullOutputStream());
            assert polls[0] == 5;
            List<String> records = Log.lines.stream().filter(line -> !line.contains(" marks ")
                    && !line.contains(" window ") && !line.contains(" uncached "))
                    .map(line -> line.replaceFirst("heapKB [0-9]+$", "heapKB")).toList();
            return new Run(records, SystemClock.samples, duplicate.parcels);
        } finally {
            bridge.onDestroy();
        }
    }

    public static void main(String[] args) throws Exception {
        System.clearProperty(PROFILE);
        Run baseline = run(12);
        for (String disabled : List.of("off", "unknown")) {
            System.setProperty(PROFILE, disabled);
            assert run(12).equals(baseline);
        }
        System.setProperty(PROFILE, "on");
        Run timed = run(7);
        int n = timed.largeParcels;
        assert n > 0;
        assert timed.records.equals(List.of(
                "7 cachedRead 0", "7 budgetWait 0", "7 viewsRead 3", "7 nodesSent 4", "7 heapKB",
                "7 readProfileNs 1 22 69 93 121 1 0 0",
                "7 cachedRead 0", "7 budgetWait 0", "7 readGap 100", "7 viewsRead 3",
                "7 nodesSent 4", "7 heapKB", "7 readProfileNs 1 22 69 93 121 1 0 0",
                "7 clickDrain 0", "7 clickDisplaced 0",
                "7 freshRead 3", "7 budgetWait 3", "7 readGap 106", "7 viewsRead " + (1 + n),
                "7 nodesSent 2", "7 heapKB",
                "7 readProfileNs 1 " + 11 * n + " 0 " + 31 * (1 + n) + " 41 1 51 51",
                "7 cachedRead 0", "7 viewsRead 0", "7 nodesSent 0", "7 heapKB",
                "7 readProfileNs 0 0 0 0 1 1 0 0")) : timed;
        // Two samples per fetch, parcel, tree, encode and clear. The labels patch also
        // reads the clock once per walk, whether profiling is enabled or disabled.
        assert timed.samples - baseline.samples == 2 * ((25 + n) + (7 + n) + 4 + 4 + 2);
        assert baseline.records.equals(timed.records.stream()
                .filter(line -> !line.contains("readProfileNs"))
                .map(line -> line.replaceFirst("^7 ", "12 ")).toList()) : baseline;
        Log.debug = false;
        assertSilent(baseline.samples);
        Log.debug = true;
        Build.IS_DEBUGGABLE = false;
        assertSilent(baseline.samples);
        Build.IS_DEBUGGABLE = true;
        Build.TYPE = "user";
        assertSilent(baseline.samples);
    }

    private static void assertSilent(long samples) throws Exception {
        Run disabled = run(7);
        assert disabled.records.isEmpty() && disabled.samples == samples : disabled;
    }
}
