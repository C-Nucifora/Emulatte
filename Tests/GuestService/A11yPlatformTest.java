package org.local.emulatte.guest;

import android.os.SystemClock;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

/** Exercise the actual Android-facing reader, watch, bridge and actor using host test doubles. */
final class A11yPlatformTest {
    private static final A11yBridge BRIDGE = new A11yBridge();
    private static final JSONObject REQUEST = new JSONObject(Map.of("grant", "test", "display", 7,
            "node", 1, "action", "setText", "text", "replacement"));

    public static void main(String[] args) throws Exception {
        BRIDGE.onServiceConnected();
        try {
            metadata();
            headers();
            windows();
            restart(false);
            restart(true);
            replacement(42);
            replacement(-1);
            reconnect();
            refresh();
            watch();
            silentClick();
            announcements();
            trimmed();
            slowScreen();
            normalClose();
            removedDuringRegistration();
            removal();
            leaseEnds();
            leasedDisplay();
        } finally {
            BRIDGE.onDestroy();
        }
        System.out.println("pass: window boundaries, refresh, keyboard changes and delivery");
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    private static void show(AccessibilityNodeInfo root) {
        BRIDGE.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, root)));
    }

    private static String read() {
        return A11yJson.body(new A11yReader(BRIDGE).read(7, new A11yRead(7)));
    }

    private static void metadata() {
        AccessibilityNodeInfo label = new AccessibilityNodeInfo(42, 32, "Town");
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(42, 33, "x") {
            @Override public AccessibilityNodeInfo getLabeledBy() { return label; }
            @Override public String getError() { return "Invalid"; }
            @Override public String getContentDescription() { return "City"; }
        };
        field.editable = true;
        field.children.add(label);
        show(field);
        String body = read();
        check(body.contains("\"labeledBy\":") && body.contains("\"label\":\"City\""));
        check(body.contains("\"error\":\"Invalid\""));
        label.host = 43;
        check(!read().contains("labeledBy"));
    }

    private static void headers() {
        AccessibilityNodeInfo grid = new AccessibilityNodeInfo(42, 34, null) {
            @Override public CollectionInfo getCollectionInfo() { return new CollectionInfo(2, 2); }
        };
        boolean[] sensitive = {false};
        AccessibilityNodeInfo header = new AccessibilityNodeInfo(42, 35, "March") {
            @Override public android.os.Bundle getExtras() {
                return new android.os.Bundle() {
                    @Override public CharSequence getCharSequence(String key) {
                        return key.equals("AccessibilityNodeInfo.chromeRole") ? "rowHeader" : null;
                    }
                };
            }
            @Override public boolean isAccessibilityDataSensitive() { return sensitive[0]; }
            @Override public CollectionItemInfo getCollectionItemInfo() {
                return new CollectionItemInfo(1, 0, 1, 1);
            }
        };
        AccessibilityNodeInfo value = new AccessibilityNodeInfo(42, 36, "42") {
            @Override public CollectionItemInfo getCollectionItemInfo() {
                return new CollectionItemInfo(1, 1, 1, 1);
            }
        };
        grid.children.addAll(List.of(header, value));
        show(grid);
        check(read().contains("\"rowHeader\":"));
        sensitive[0] = true;
        check(!read().contains("\"rowHeader\":"));
    }

    private static void windows() {
        AccessibilityNodeInfo foreign = new AccessibilityNodeInfo(43, 9, "foreign");
        show(foreign);
        check(!read().contains("foreign"));
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, 1, "host");
        root.children.add(foreign);
        show(root);
        check(!read().contains("foreign"));
        foreign.host = 42;
        check(!read().contains("foreign"));
        foreign.parent = 1;
        AccessibilityNodeInfo nested = new AccessibilityNodeInfo(44, 10, "nested");
        nested.host = 42;
        nested.parent = 9;
        foreign.children.add(nested);
        check(read().contains("nested"));
        // SurfaceView supplies its own window ID, even when it too is embedded.
        nested.host = 43;
        nested.outer = 42;
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(44, 11, "inner field");
        field.host = 43;
        field.outer = 42;
        field.editable = true;
        nested.children.add(field);
        check(read().contains("inner field"));
        nested.outer = 45;
        check(!read().contains("inner field"));
        nested.outer = 42;
        nested.parent = 8;
        check(!read().contains("inner field"));
        nested.parent = 9;
        field.window = 45;
        check(!read().contains("inner field"));
        field.window = 44;
        // With accessibility initially off the host ID can be undefined.
        nested.host = field.host = 44;
        check(read().contains("inner field"));
        nested.password = true;
        check(!read().contains("nested") && BRIDGE.ids.markedWindows() == 1);
        BRIDGE.onAccessibilityEvent(new AccessibilityEvent(7, 42,
                AccessibilityEvent.TYPE_WINDOWS_CHANGED, AccessibilityEvent.WINDOWS_CHANGE_REMOVED));
        // Flood a different app while this one is covered. The returning window must
        // keep its exact mark without hiding other controls or ordinary text fields.
        for (int i = 1; i <= 20_000_000; i++) {
            BRIDGE.ids.markSecret(new A11yNode.Mark(99, 99, i));
        }
        for (int i = 100; i < 20_100; i++) {
            A11yNode other = new A11yNode(new A11yNode.Key(42, i), null);
            other.editable = i % 2 == 0;
            check(!BRIDGE.ids.isSecret(other));
        }
        check(BRIDGE.ids.markedWindows() == 2);
        nested.host = field.host = 43;
        nested.password = false;
        check(!read().contains("nested"));
    }

    private static void refresh() throws Exception {
        AccessibilityNodeInfo info = new AccessibilityNodeInfo(42, 11, "short");
        BRIDGE.nodes.put(7, Map.of(1, A11yReader.copy(info)));
        info.refreshed = new AccessibilityNodeInfo(43, 11, "another window");
        refused("stale");
        info.refreshed = new AccessibilityNodeInfo(42, 12, "another view");
        refused("stale");
        info.refreshed = new AccessibilityNodeInfo(42, 11, "é".repeat(8193));
        refused("refused");
        check(AccessibilityNodeInfo.performed == 0);
        info.refreshed.text = "é".repeat(8192);
        A11yActor.act(BRIDGE, new Displays(BRIDGE), REQUEST);
        check(AccessibilityNodeInfo.performed == 1);
        AccessibilityNodeInfo inner = new AccessibilityNodeInfo(44, 11, "nested");
        inner.host = 43;
        inner.outer = 42;
        BRIDGE.nodes.put(7, Map.of(1, new A11yNode(new A11yNode.Key(42, 44, 11), inner)));
        A11yActor.act(BRIDGE, new Displays(BRIDGE), REQUEST);
        check(AccessibilityNodeInfo.performed == 2);
        inner.outer = 45;
        refused("stale");
    }

    private static void refused(String code) throws Exception {
        try {
            A11yActor.act(BRIDGE, new Displays(BRIDGE), REQUEST);
            throw new AssertionError("applied a stale or incomplete edit");
        } catch (RequestException expected) {
            check(code.equals(expected.getCode()));
        }
    }

    private static String once() throws Exception {
        int[] reads = {0};
        A11ySession.stop = () -> reads[0]++ > 0;
        return stream();
    }

    private static String stream() throws Exception {
        return stream(BRIDGE);
    }

    private static String stream(A11yBridge bridge) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11yWatch.stream(bridge, new Displays(bridge), REQUEST, null, out);
        return out.toString(StandardCharsets.UTF_8);
    }

    /** Exercise the real bridge callback, watch loop, reader, schedule and output. */
    private static void restart(boolean consecutive) throws Exception {
        long base = consecutive ? 60 : 50;
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, base, "");
        AccessibilityNodeInfo first = composeField(base + 1, "first secret");
        AccessibilityNodeInfo second = composeField(base + 2, "ordinary");
        first.focused = true;
        root.children.add(first);
        root.children.add(second);
        show(root);
        SystemClock.now = 0;
        A11yEditor.start(7, 0x8081);
        int[] turns = {0};
        A11ySession.stop = () -> {
            A11yWatch watch = BRIDGE.watches.iterator().next();
            switch (++turns[0]) {
                case 1 -> {} // Initial read.
                case 2 -> SystemClock.now = 500; // Quiet screen, confirmed password.
                case 3 -> {
                    SystemClock.now = 600;
                    if (consecutive) {
                        first.focused = false;
                        second.focused = true;
                        second.text = "second secret";
                    }
                    A11yEditor previous = A11yEditor.current();
                    A11yEditor.start(7, 0x8081);
                    A11yBridge.editorChanged(previous);
                    check(watch.schedule.next() == 600);
                }
                case 4 -> {
                    // Focus moves before the keyboard reports the ordinary input type.
                    SystemClock.now = 700;
                    first.focused = false;
                    second.focused = !consecutive;
                    BRIDGE.onAccessibilityEvent(new AccessibilityEvent(7, 42,
                            AccessibilityEvent.TYPE_WINDOWS_CHANGED, 0));
                }
                case 5 -> {
                    SystemClock.now = 800;
                    A11yEditor previous = A11yEditor.current();
                    A11yEditor.start(7, 0x8001);
                    A11yBridge.editorChanged(previous);
                }
                default -> { return true; }
            }
            return false;
        };
        String wire = stream();
        check(turns[0] == 6 && wire.contains("snapshot") && !wire.contains("secret"));
        check(read().contains(second.text) != consecutive);
        if (!consecutive) {
            check(wire.lastIndexOf("ordinary") > wire.indexOf("ordinary"));
        }
        A11yEditor.current().finish();
    }

    private static AccessibilityNodeInfo composeField(long id, String value) {
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(42, id, value) {
            @Override public List<String> getAvailableExtraData() {
                return List.of("androidx.compose.ui.semantics.id");
            }
        };
        field.editable = true;
        return field;
    }

    private static void replacement(int task) throws Exception {
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(100, 91, "");
        AccessibilityNodeInfo password = new AccessibilityNodeInfo(100, 92, "private");
        password.password = true;
        root.children.add(password);
        AccessibilityWindowInfo old = new AccessibilityWindowInfo(100, 7, root, task);
        BRIDGE.windows.put(7, List.of(old));
        String masked = once();
        check(masked.contains("snapshot") && !masked.contains("private"));

        // A new process starts numbering views at zero, even with the same task ID.
        AccessibilityNodeInfo next = new AccessibilityNodeInfo(101, 91, "");
        next.children.add(new AccessibilityNodeInfo(101, 92, "Send"));
        BRIDGE.windows.put(7, List.of(new AccessibilityWindowInfo(101, 7, next, task)));
        String fresh = once();
        check(fresh.contains("Send") && !fresh.contains("\"password\":true"));

        // Two different processes may both have a password at these numbers.
        AccessibilityNodeInfo second = next.children.get(0);
        second.password = true;
        second.text = "second secret";
        check(!once().contains("second secret"));
        AccessibilityNodeInfo third = new AccessibilityNodeInfo(102, 91, "");
        third.children.add(new AccessibilityNodeInfo(102, 92, "Next"));
        BRIDGE.windows.put(7, List.of(new AccessibilityWindowInfo(102, 7, third, task)));
        check(once().contains("Next"));

        // Both covered windows can still return without their password signal.
        second.password = false;
        BRIDGE.windows.put(7, List.of(new AccessibilityWindowInfo(101, 7, next, task)));
        String previous = once();
        check(previous.contains("snapshot") && !previous.contains("second secret"));
        password.password = false;
        BRIDGE.windows.put(7, List.of(old));
        String back = once();
        check(back.contains("snapshot") && !back.contains("private"));
    }

    private static void reconnect() throws Exception {
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, 70, "");
        AccessibilityNodeInfo secret = composeField((1L << 32) | 71, "private");
        AccessibilityNodeInfo ordinary = composeField((2L << 32) | 71, "ordinary");
        root.children.add(secret);
        root.children.add(ordinary);
        secret.focused = true;
        show(root);
        A11yEditor.start(7, 0x8081);
        check(!once().contains("private"));
        secret.focused = false;
        ordinary.focused = true;
        A11yEditor.start(7, 0x8001);
        String same = once();
        check(same.contains("ordinary") && !same.contains("private"));

        BRIDGE.onUnbind(null);
        A11yBridge fresh = new A11yBridge();
        fresh.onServiceConnected();
        try {
            for (AccessibilityNodeInfo node : List.of(root, secret, ordinary)) {
                node.host = node.window = 72;
            }
            fresh.windows.put(7, List.of(new AccessibilityWindowInfo(72, 7, root, 42)));
            int[] reads = {0};
            A11ySession.stop = () -> reads[0]++ > 0;
            String first = stream(fresh);
            check(first.contains("ordinary") && !first.contains("private"));
            fresh.windows.put(7, List.of(new AccessibilityWindowInfo(72, 7, root, 43)));
            reads[0] = 0;
            check(stream(fresh).contains("private"));
        } finally {
            fresh.onDestroy();
            BRIDGE.onServiceConnected();
            A11yEditor.current().finish();
        }
    }

    private static void watch() throws Exception {
        AccessibilityNodeInfo input = new AccessibilityNodeInfo(42, 13, "private");
        input.editable = input.focused = true;
        show(input);
        A11yEditor.start(7, 0x81);
        String masked = once();
        check(masked.contains("snapshot") && !masked.contains("private"));
        input.onRead = () -> A11yEditor.start(7, 1);
        check(!once().contains("snapshot"));
        input.onRead = () -> {};
        int[] checks = {0};
        GuestApplication.onCheck = () -> {
            if (++checks[0] == 2) {
                A11yEditor.start(7, 0x81);
            }
        };
        check(!once().contains("snapshot"));
        GuestApplication.onCheck = () -> {};
        A11yEditor.current().finish();
    }

    private static void silentClick() throws Exception {
        SystemClock.now = 0;
        AccessibilityNodeInfo button = new AccessibilityNodeInfo(42, 81, "Hide");
        show(button);
        int[] turns = {0};
        int clears = BRIDGE.clears;
        A11ySession.stop = () -> {
            A11yWatch watch = BRIDGE.watches.iterator().next();
            switch (++turns[0]) {
                case 1 -> {}
                case 2 -> {
                    int id = BRIDGE.ids.of(new A11yNode.Key(42, 81));
                    JSONObject click = new JSONObject(Map.of("display", 7, "node", id,
                            "grant", "test", "action", "click"));
                    try {
                        A11yActor.act(BRIDGE, new Displays(BRIDGE), click);
                    } catch (RequestException e) {
                        throw new AssertionError(e);
                    }
                    check(watch.schedule.next() == 100);
                    SystemClock.now = 100;
                }
                case 3 -> {
                    check(BRIDGE.clears == clears + 1 && watch.schedule.next() == 500);
                    // Compose updates later without another accessibility event.
                    button.text = "Reveal";
                    SystemClock.now = 500;
                }
                default -> { return true; }
            }
            return false;
        };
        String wire = stream();
        check(wire.contains("Hide") && wire.contains("Reveal") && BRIDGE.clears == clears + 2);
    }

    private static void normalClose() throws Exception {
        GuestAccess access = GuestAccess.read(5702, new ByteArrayInputStream(new byte[] {3}));
        Displays window = new Displays(BRIDGE).forAccess(access);
        window.monitor(Runnable::run, () -> { throw new AssertionError("closed socket"); });
        var late = BRIDGE.displays.listener;
        window.close();
        late.onDisplayRemoved(7);
        // Submit, apply and composition cleanup can run on the IME thread after close.
        check(window.active() && window.owns(7));
        android.view.Display old = BRIDGE.displays.panels[1];
        try {
            BRIDGE.displays.panels[1] = new android.view.Display(20, 3);
            check(!window.active() && !window.owns(20));
        } finally {
            BRIDGE.displays.panels[1] = old;
        }
    }

    private static void removedDuringRegistration() throws Exception {
        GuestAccess access = GuestAccess.read(5702, new ByteArrayInputStream(new byte[] {3}));
        android.view.Display old = BRIDGE.displays.panels[1];
        BRIDGE.displays.registering = () -> BRIDGE.displays.panels[1] = new android.view.Display(20, 3);
        try (Displays window = new Displays(BRIDGE).forAccess(access)) {
            window.monitor(Runnable::run, () -> {});
            throw new AssertionError("kept a panel removed during registration");
        } catch (RequestException expected) {
            check("unknown operation".equals(expected.getMessage()));
        } finally {
            BRIDGE.displays.registering = () -> {};
            BRIDGE.displays.panels[1] = old;
        }
        check(BRIDGE.displays.listener == null);
    }

    private static void removal() throws Exception {
        int[] closed = {0};
        Displays manager = new Displays(BRIDGE);
        GuestAccess access = GuestAccess.read(5702, new ByteArrayInputStream(new byte[] {3}));
        android.view.Display old = BRIDGE.displays.panels[1];
        try (Displays window = manager.forAccess(access)) {
            window.monitor(Runnable::run, () -> closed[0]++);
            BRIDGE.displays.listener.onDisplayChanged(7);
            BRIDGE.displays.listener.onDisplayRemoved(12);
            check(window.active() && closed[0] == 0);
            BRIDGE.displays.panels[1] = new android.view.Display(20, 3);
            check(!window.active() && !window.owns(20));
            JSONObject reply = new JSONObject();
            window.list(reply);
            check(((JSONArray) reply.opt("displays")).length() == 0);
            BRIDGE.displays.listener.onDisplayRemoved(7);
            check(closed[0] == 1 && !window.owns(7));
            check(manager.forAccess(access).require(20) == 20);
        } finally {
            BRIDGE.displays.panels[1] = old;
        }
        check(BRIDGE.displays.listener == null);
    }

    private static void leaseEnds() throws Exception {
        Displays window = new Displays(BRIDGE).forAccess(
                GuestAccess.read(5702, new ByteArrayInputStream(new byte[] {3})));
        check(window.require(7) == 7);
        android.view.Display old = BRIDGE.displays.panels[1];
        try {
            BRIDGE.displays.panels[1] = new android.view.Display(20, 3);
            check(!window.stillAllowed(20));
        } finally {
            BRIDGE.displays.panels[1] = old;
        }
    }

    private static void leasedDisplay() throws Exception {
        GuestAccess access = GuestAccess.read(5702, new ByteArrayInputStream(new byte[] {3}));
        Displays manager = new Displays(BRIDGE);
        Displays window = manager.forAccess(access);
        JSONObject reply = new JSONObject();
        window.list(reply);
        JSONArray rows = (JSONArray) reply.opt("displays");
        check(rows.length() == 1 && ((JSONObject) rows.opt(0)).opt("id").equals(7));
        check(window.require(7) == 7 && !window.stillAllowed(12));
        try {
            window.require(12);
            throw new AssertionError("accepted another enabled panel");
        } catch (RequestException expected) {
            check(manager.require(12) == 12);
        }

        AccessibilityNodeInfo node = new AccessibilityNodeInfo(42, 15, "window text");
        show(node);
        node.onRead = () -> BRIDGE.displays.panels[1].port = 5;
        int[] reads = {0};
        A11ySession.stop = () -> reads[0]++ > 0;
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11yWatch.stream(BRIDGE, window, REQUEST, null, out);
        check(!out.toString(StandardCharsets.UTF_8).contains("snapshot"));
        window.list(reply);
        check(((JSONArray) reply.opt("displays")).length() == 0);
        manager.list(reply);
        check(((JSONArray) reply.opt("displays")).length() == 3);
        BRIDGE.nodes.put(7, Map.of(1, A11yReader.copy(node)));
        try {
            A11yActor.act(BRIDGE, window, REQUEST);
            throw new AssertionError("acted after the port changed");
        } catch (RequestException expected) {
            check("stale".equals(expected.getCode()));
        }
    }

    /**
     * The watch rests as long as it worked. A guest that slept meanwhile, an app that did not
     * answer, an editor that changed and a Mac that was slow to receive are not work.
     */
    private static void slowScreen() throws Exception {
        check(rest(false, false) == 700);
        check(rest(true, false) == A11ySchedule.INTERVAL_MS);
        check(rest(false, true) == A11ySchedule.INTERVAL_MS);
    }

    private static long rest(boolean hangs, boolean editorChanges) throws Exception {
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, 610, "slow") {
            @Override
            public String getText() {
                // The reader asks for the text once in each read.
                SystemClock.now += 700;
                SystemClock.asleep += 3_600_000;
                if (editorChanges) {
                    A11yEditor.start(7, 0x81);
                }
                return super.getText();
            }

            @Override
            public int getChildCount() {
                return hangs ? 1 : 0;
            }

            @Override
            public AccessibilityNodeInfo getChild(int index, int flags) {
                SystemClock.now += 5_000;
                return null;
            }
        };
        show(root);
        long[] rest = {0};
        int[] turns = {0};
        SystemClock.now = 0;
        A11ySession.stop = () -> {
            if (++turns[0] == 2) {
                A11yWatch watch = BRIDGE.watches.iterator().next();
                long now = SystemClock.elapsedRealtime();
                watch.schedule.changed(now);
                rest[0] = watch.schedule.next() - now;
            }
            return turns[0] > 1;
        };
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override
            public void write(byte[] frame) {
                SystemClock.now += 30_000;
                writeBytes(frame);
            }
        };
        try {
            A11yWatch.stream(BRIDGE, new Displays(BRIDGE), REQUEST, null, out);
        } finally {
            SystemClock.asleep = 0;
            A11yEditor.current().finish();
        }
        check(out.toString(StandardCharsets.UTF_8).contains("slow") != editorChanges);
        return rest[0];
    }

    /** What did not fit in the reply can be neither acted on nor announced. */
    private static void trimmed() throws Exception {
        SystemClock.now = 0;
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, 600, "first");
        AccessibilityNodeInfo last = new AccessibilityNodeInfo(42, 601, "last");
        last.live = 1;
        root.children.add(last);
        show(root);
        // Room for all but the last view.
        int tooSmall = A11yJson.snapshot(Long.MAX_VALUE, read()).length() - 20;
        for (boolean fits : new boolean[] {true, false}) {
            int[] turns = {0};
            Map<?, ?>[] kept = {null};
            SystemClock.now = 0;
            last.text = "last";
            A11ySession.stop = () -> {
                if (++turns[0] == 2) {
                    kept[0] = BRIDGE.nodes.get(7);
                    last.text = "changed";
                    BRIDGE.watches.iterator().next().schedule.changed(100);
                }
                SystemClock.now = (turns[0] - 1) * 100L;
                return turns[0] > 2;
            };
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            A11yWatch.stream(BRIDGE, new Displays(BRIDGE), REQUEST, null, out,
                    fits ? GuestLimits.REPLY_BYTES : tooSmall);
            String sent = out.toString(StandardCharsets.UTF_8);
            check(sent.contains("first") && sent.contains("\"truncated\":" + !fits));
            check(sent.contains("\"value\":\"last\"") == fits);
            check(sent.contains("\"announce\"") == fits);
            check(kept[0].size() == (fits ? 3 : 2));
        }
    }

    private static void announcements() throws Exception {
        SystemClock.now = 0;
        AccessibilityNodeInfo region = new AccessibilityNodeInfo(42, 14, "before");
        region.live = 1;
        show(region);
        int[] reads = {0};
        A11ySession.stop = () -> {
            int turn = ++reads[0];
            if (turn == 2) {
                A11yWatch watch = BRIDGE.watches.iterator().next();
                A11yEditor previous = A11yEditor.current();
                A11yEditor.start(8, 0x81);
                A11yBridge.editorChanged(previous);
                check(watch.schedule.next() == Long.MAX_VALUE);
                region.text = "after";
                watch.schedule.changed(100);
            }
            SystemClock.now = (turn - 1) * 100L;
            return turn > 3;
        };
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override
            public void write(byte[] frame) {
                check(!new String(frame, StandardCharsets.UTF_8).contains("announce")
                        || reads[0] == 3);
                writeBytes(frame);
                if (new String(frame, StandardCharsets.UTF_8).contains("after")) {
                    A11yEditor.start(7, 0x81);
                }
            }
        };
        A11yWatch.stream(BRIDGE, new Displays(BRIDGE), REQUEST, null, out);
        // The second snapshot changed the editor. Only the third read may announce.
        check(reads[0] == 4 && out.toString(StandardCharsets.UTF_8).contains("announce"));
        A11yEditor.current().finish();
    }
}
