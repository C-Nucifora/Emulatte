package org.local.emulatte.guest;

import android.os.SystemClock;
import android.text.Spanned;
import android.text.style.AccessibilityClickableSpan;
import android.text.style.ClickableSpan;
import android.view.Display;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

/** Move the bridge, editor and action targets at the boundaries of a watch write. */
final class A11yDeliveryTest {
    private final A11yBridge bridge = new A11yBridge();
    private final Displays displays = new Displays(bridge);
    private final long total = A11yBudget.SHARED.available();
    private int turns;

    public static void main(String[] args) throws Exception {
        new A11yDeliveryTest().registration(false);
        new A11yDeliveryTest().registration(true);
        new A11yDeliveryTest().delivery(false);
        new A11yDeliveryTest().delivery(true);
        new A11yDeliveryTest().editorChange(false);
        new A11yDeliveryTest().editorChange(true);
        new A11yDeliveryTest().unchanged();
        new A11yDeliveryTest().returningView(false);
        new A11yDeliveryTest().returningView(true);
        for (Change change : Change.values()) {
            new A11yDeliveryTest().link(change);
        }
        System.out.println("pass: bridge registration, completed writes and unchanged action data");
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    private void stream(ByteArrayOutputStream out) throws RequestException {
        SystemClock.now = 0;
        bridge.onServiceConnected();
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, out);
        } finally {
            bridge.onDestroy();
            GuestApplication.onCheck = () -> {};
            A11yEditor.current().finish();
            check(A11yBudget.SHARED.available() == total);
        }
    }

    void registration(boolean displace) throws Exception {
        A11yBridge other = new A11yBridge();
        bridge.displays.panels[1] = new Display(7, 3) {
            @Override public boolean getDisplayInfo(android.view.DisplayInfo info) {
                if (displace) {
                    other.onServiceConnected();
                } else {
                    bridge.onUnbind(null);
                }
                return super.getDisplayInfo(info);
            }
        };
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try {
            stream(out);
            throw new AssertionError("registered after disconnect: " + out);
        } catch (RequestException expected) {
            check("unavailable".equals(expected.getCode()) && out.size() == 0);
        } finally {
            other.onDestroy();
        }
    }

    private void show(AccessibilityNodeInfo node) {
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, node)));
    }

    private void next() {
        bridge.watches.iterator().next().schedule.request(SystemClock.now += 100);
    }

    private int id(int view) {
        return bridge.nodes.get(7).entrySet().stream()
                .filter(entry -> entry.getValue().key().view() == view)
                .findFirst().orElseThrow().getKey();
    }

    void delivery(boolean reject) throws Exception {
        show(new AccessibilityNodeInfo(42, 1, "first"));
        A11ySession.stop = () -> {
            switch (++turns) {
                case 2 -> {
                    show(new AccessibilityNodeInfo(42, 2, "second"));
                    next();
                }
                case 3 -> {
                    if (reject) {
                        check(bridge.nodes.isEmpty());
                        bridge.cache.clear(() -> true);
                        check(A11yBudget.SHARED.available() == total);
                    } else {
                        check(bridge.nodes.get(7).containsKey(id(2)));
                    }
                    return true;
                }
            }
            return false;
        };
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override public void flush() {
                if (turns != 2) {
                    return;
                }
                check(bridge.nodes.get(7).containsKey(id(1)));
                // The first slow permission check after flush must see the new actions.
                GuestApplication.onCheck = () -> {
                    GuestApplication.onCheck = () -> {};
                    if (reject) {
                        A11yEditor.start(7, 0x81);
                        return;
                    }
                    check(bridge.nodes.get(7).values().stream().noneMatch(t -> t.key().view() == 1));
                    try {
                        A11yActor.act(bridge, displays, new JSONObject(Map.of("grant", "test",
                                "display", 7, "node", id(2), "action", "click")));
                    } catch (RequestException e) {
                        throw new AssertionError(e);
                    }
                };
            }
        };
        stream(out);
        check(turns == 3);
    }

    /** The snapshot is visible to the Mac while the post-write permission check runs. */
    private void editorChange(boolean duringRefresh) throws Exception {
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(42, 11, "ordinary");
        field.editable = field.focused = true;
        show(field);
        A11ySession.stop = () -> ++turns > 1;
        int before = AccessibilityNodeInfo.performed;
        boolean[] checked = {false};
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override public void flush() {
                if (turns != 1) {
                    return;
                }
                GuestApplication.onCheck = () -> {
                    GuestApplication.onCheck = () -> {};
                    if (duringRefresh) {
                        field.onRefresh = () -> A11yEditor.start(7, 0x81);
                    } else {
                        A11yEditor.start(7, 0x81);
                        field.onRefresh = () -> { throw new AssertionError("refreshed a stale target"); };
                    }
                    try {
                        A11yActor.act(bridge, displays, new JSONObject(Map.of("grant", "test",
                                "display", 7, "node", id(11), "action", "setText", "text", "••")));
                        throw new AssertionError("edited a password with a rejected frame");
                    } catch (RequestException expected) {
                        check("stale".equals(expected.getCode()));
                        checked[0] = true;
                    }
                };
            }
        };
        stream(out);
        check(checked[0] && AccessibilityNodeInfo.performed == before);
    }

    private record Paragraph(String value, int offset, int spanId) implements Spanned {
        @Override public char charAt(int index) { return value.charAt(index); }
        @Override public int length() { return value.length(); }
        @Override public String subSequence(int start, int end) { return value.substring(start, end); }
        @Override public String toString() { return value; }
        @SuppressWarnings("unchecked")
        @Override public <T> T[] getSpans(int start, int end, Class<T> type) {
            return (T[]) new ClickableSpan[] { new AccessibilityClickableSpan(spanId) };
        }
        @Override public int getSpanStart(Object span) { return offset; }
        @Override public int getSpanEnd(Object span) { return offset + 5; }
    }

    /** A separate long label leaves the wire's truncated flag set when the value shrinks. */
    void unchanged() throws Exception {
        String visible = "Terms" + "x".repeat(16_384 - 5);
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(42, 3, visible + "a") {
            @Override public String getContentDescription() { return visible + "z"; }
        };
        field.editable = true;
        show(field);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11ySession.stop = () -> {
            if (++turns == 2) {
                check(bridge.nodes.get(7).get(id(3)).partial());
                field.text = visible;
                next();
            } else if (turns == 3) {
                A11yActions.Target now = bridge.nodes.get(7).get(id(3));
                check(A11yActions.canWrite("replacement", now, field.text));
                return true;
            }
            return false;
        };
        stream(out);
        check(turns == 3 && out.toString(StandardCharsets.UTF_8)
                .split("\"event\":\"snapshot\"", -1).length == 2);
    }

    /** A queued whole-link click is just a node number and "click" on the wire. */
    private void returningView(boolean rebind) throws Exception {
        show(new AccessibilityNodeInfo(42, 31, "Terms") {
            @Override public CharSequence getText() { return new Paragraph(text, 0, 71); }
        });
        int[] original = {0};
        A11ySession.stop = () -> {
            switch (++turns) {
                case 2 -> {
                    original[0] = id(31);
                    check(bridge.nodes.get(7).get(original[0]).paragraph() != null);
                    if (rebind) {
                        bridge.onServiceConnected();
                        return true;
                    }
                    show(new AccessibilityNodeInfo(42, 32, "Other"));
                    next();
                }
                case 3 -> {
                    check(rebind || !bridge.nodes.get(7).containsKey(original[0]));
                    show(new AccessibilityNodeInfo(42, 31, "Buy"));
                    next();
                }
                case 4 -> {
                    try {
                        A11yActor.act(bridge, displays, new JSONObject(Map.of("grant", "test",
                                "display", 7, "node", original[0], "action", "click")));
                        throw new AssertionError("redirected click after "
                                + (rebind ? "rebind" : "removal"));
                    } catch (RequestException expected) {
                        check("stale".equals(expected.getCode()) && id(31) != original[0]);
                    }
                    return true;
                }
            }
            return false;
        };
        bridge.onServiceConnected();
        try {
            JSONObject request = new JSONObject(Map.of("display", 7, "grant", "test"));
            A11yWatch.stream(bridge, displays, request, null, new ByteArrayOutputStream());
            if (rebind) {
                A11yWatch.stream(bridge, displays, request, null, new ByteArrayOutputStream());
            }
            check(turns == 4);
        } finally {
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    private enum Change { SUFFIX, RANGE, HIDDEN, SPAN, CONNECTION, SIBLING, REJECT }

    private void link(Change change) throws Exception {
        String prefix = "Terms" + "x".repeat(16_379);
        String original = prefix + "Terms Terms";
        int[] start = {change == Change.RANGE ? 16_384 : 0};
        int[] span = {81};
        AccessibilityNodeInfo label = new AccessibilityNodeInfo(42, 21, original) {
            @Override public String getContentDescription() { return "Read"; }
            @Override public CharSequence getText() { return new Paragraph(text, start[0], span[0]); }
        };
        label.focused = true;
        label.editable = change != Change.HIDDEN;
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, 20, "root");
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(42, 22, "other") {
            @Override public AccessibilityNodeInfo getLabeledBy() { return label; }
        };
        field.editable = true;
        root.children.addAll(List.of(label, field));
        show(root);
        int[] first = {0};
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override public void write(byte[] bytes) {
                if (turns == 2) {
                    check(id(21) == first[0]);
                    check(bridge.ids.known(new A11yNode.Key(42, 21)).id() == first[0]);
                }
                writeBytes(bytes);
            }
        };
        A11ySession.stop = () -> {
            switch (++turns) {
                case 2 -> {
                    first[0] = id(21);
                    check(bridge.nodes.get(7).get(first[0]).links() == 1);
                    switch (change) {
                        case CONNECTION -> label.connectionId = 2;
                        case SPAN -> span[0]++;
                        case RANGE -> start[0] += 6;
                        case HIDDEN -> {
                            label.text = "other Terms";
                            start[0] = 6;
                        }
                        default -> label.text += "z";
                    }
                    if (change == Change.SIBLING) {
                        field.text = "new";
                    }
                    if (change == Change.REJECT) {
                        GuestApplication.onCheck = new Runnable() {
                            int checks;
                            @Override public void run() {
                                if (++checks == 2) {
                                    A11yEditor.start(7, 0x81);
                                }
                            }
                        };
                    }
                    next();
                }
                case 3 -> {
                    if (change == Change.REJECT) {
                        check(bridge.ids.of(new A11yNode.Key(42, 21)) == first[0]);
                        check(id(21) == first[0]);
                        check(!out.toString().contains("\"seq\":2,"));
                        GuestApplication.onCheck = () -> {};
                        A11yEditor.current().finish();
                        label.text = original;
                    } else {
                        int current = id(21);
                        if (current == first[0]) {
                            throw new AssertionError(change);
                        }
                        String frames = out.toString(StandardCharsets.UTF_8);
                        String second = frames.substring(frames.indexOf("\"seq\":2,"));
                        check(second.contains("\"children\":[" + current + ","));
                        check(second.contains("\"focus\":" + current + ","));
                        if (change == Change.HIDDEN) {
                            check(second.contains("\"labeledBy\":" + current));
                        }
                        try {
                            actOnLink(first[0]);
                            throw new AssertionError("old link still active");
                        } catch (RequestException stale) {
                            check("stale".equals(stale.getCode()));
                        }
                        try {
                            actOnLink(current);
                        } catch (RequestException e) {
                            throw new AssertionError(e);
                        }
                    }
                    next();
                }
                default -> { return turns > 3; }
            }
            return false;
        };
        stream(out);
        check(turns == 4 && out.toString().split("\"event\":\"snapshot\"", -1).length
                == (change == Change.REJECT ? 2 : 3));
    }

    private void actOnLink(int node) throws RequestException {
        A11yActor.act(bridge, displays, new JSONObject(Map.of("grant", "test", "display", 7,
                "node", node, "action", new JSONObject(Map.of("id", 1)))));
    }
}
