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
            windows();
            refresh();
            watch();
            announcements();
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
        nested.password = true;
        check(!read().contains("nested") && BRIDGE.ids.markedWindows() == 1);
        BRIDGE.onAccessibilityEvent(new AccessibilityEvent(7, 42,
                AccessibilityEvent.TYPE_WINDOWS_CHANGED, AccessibilityEvent.WINDOWS_CHANGE_REMOVED));
        // Flood a different app while this one is covered. The returning window must
        // keep its exact mark without hiding other controls or ordinary text fields.
        for (int i = 1; i <= 20_000_000; i++) {
            BRIDGE.ids.markSecret(new A11yNode.Key(99, i));
        }
        for (int i = 100; i < 20_100; i++) {
            A11yNode other = new A11yNode(new A11yNode.Key(42, i), null);
            other.editable = i % 2 == 0;
            check(!BRIDGE.ids.isSecret(other));
        }
        check(BRIDGE.ids.markedWindows() == 2);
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
        info.refreshed = new AccessibilityNodeInfo(42, 11, "é".repeat(2049));
        refused("refused");
        check(AccessibilityNodeInfo.performed == 0);
        info.refreshed.text = "é".repeat(2048);
        A11yActor.act(BRIDGE, new Displays(BRIDGE), REQUEST);
        check(AccessibilityNodeInfo.performed == 1);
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
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11yWatch.stream(BRIDGE, new Displays(BRIDGE), REQUEST, null, out);
        return out.toString(StandardCharsets.UTF_8);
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

    private static void announcements() throws Exception {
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
