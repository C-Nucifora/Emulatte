package org.local.emulatte.guest;

import android.os.Bundle;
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
        new A11yDeliveryTest().editorFinishedBeforeWrite(2);
        new A11yDeliveryTest().editorFinishedBeforeWrite(3);
        new A11yDeliveryTest().unchanged();
        new A11yDeliveryTest().typing(false, false);
        new A11yDeliveryTest().typing(true, false);
        new A11yDeliveryTest().typing(false, true);
        new A11yDeliveryTest().typing(true, true);
        for (Gap gap : Gap.values()) {
            new A11yDeliveryTest().interrupted(gap);
        }
        new A11yDeliveryTest().restart(false);
        new A11yDeliveryTest().restart(true);
        new A11yDeliveryTest().returningView(false);
        new A11yDeliveryTest().returningView(true);
        for (WebChange change : WebChange.values()) {
            new A11yDeliveryTest().webLink(change);
        }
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
        stream(out, GuestLimits.REPLY_BYTES);
    }

    private void stream(ByteArrayOutputStream out, int replyBytes) throws RequestException {
        SystemClock.now = 0;
        bridge.onServiceConnected();
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, out, replyBytes);
        } finally {
            bridge.onDestroy();
            GuestApplication.onCheck = () -> {};
            GuestApplication.locked = false;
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

    /** Stop the editor during preparation or at the final check before writing any bytes. */
    private void editorFinishedBeforeWrite(int finishAt) throws Exception {
        AccessibilityNodeInfo link = new AccessibilityNodeInfo(42, 15, "Read Terms") {
            @Override public CharSequence getText() { return new Paragraph(text, 5, 84); }
        };
        show(link);
        int[] original = {0};
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11ySession.stop = () -> {
            switch (++turns) {
                case 2 -> {
                    original[0] = id(15);
                    out.reset();
                    link.text = "Read Terms again";
                    A11yEditor password = A11yEditor.start(7, 0x81);
                    GuestApplication.onCheck = new Runnable() {
                        int checks;
                        @Override public void run() {
                            if (++checks == finishAt) {
                                check(password.finish());
                            }
                        }
                    };
                    next();
                }
                case 3 -> {
                    GuestApplication.onCheck = () -> {};
                    check(A11yEditor.current().on(7) == A11yEditor.State.NONE);
                    check(out.size() == 0);
                    check(bridge.nodes.containsKey(7) && id(15) == original[0]);
                    link.text = "Read Terms";
                    try {
                        actOnLink(original[0]);
                    } catch (RequestException e) {
                        throw new AssertionError(e);
                    }
                    next();
                }
                case 4 -> {
                    check(out.size() == 0 && id(15) == original[0]);
                    return true;
                }
            }
            return false;
        };
        stream(out);
        check(turns == 4);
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

    private static final class Field extends AccessibilityNodeInfo {
        int offset = 5;
        boolean multiLine, disabled, hidden, sensitive;

        Field(int view) {
            super(42, view, "Read Terms Terms");
            editable = focused = true;
        }

        @Override public CharSequence getText() {
            return offset < 0 ? text : new Paragraph(text, offset, 81);
        }
        @Override public boolean isMultiLine() { return multiLine; }
        @Override public boolean isEnabled() { return !disabled; }
        @Override public boolean isVisibleToUser() { return !hidden; }
        @Override public boolean isAccessibilityDataSensitive() { return sensitive; }
    }

    /** Only a renumbering gets a hint. It must not generate a second, hint-free frame. */
    private void typing(boolean multiLine, boolean inWebView) throws Exception {
        Field field = new Field(101);
        field.text = "Read Terms ";
        field.multiLine = multiLine;
        if (inWebView) {
            AccessibilityNodeInfo web = new AccessibilityNodeInfo(42, 100, null) {
                @Override public String getClassName() { return "android.webkit.WebView"; }
            };
            web.focused = true;
            web.children.add(field);
            show(web);
        } else {
            show(field);
        }
        A11yEditor.start(7, 1).connected(7);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        int[] previous = {0};
        A11yWatch.Commit[] edit = new A11yWatch.Commit[1];
        A11ySession.stop = () -> {
            if (++turns == 1) {
                return false;
            }
            String wire = out.toString(StandardCharsets.UTF_8);
            out.reset();
            int current = id(101);
            if (turns == 2) {
                check(!wire.contains("previousField") && wire.contains("\"focus\":" + current));
                edit[0] = A11yWatch.committing(A11yEditor.current(), 7);
                check(edit[0] != null);
            } else if (turns == 5 || turns == 11) {
                check(wire.isEmpty() && current == previous[0]);
                if (turns == 11) {
                    // Link changes alone never moved the keyboard to a new field.
                    A11ySchedule schedule = bridge.watches.iterator().next().schedule;
                    check(!schedule.actionPending());
                    edit[0].confirmed();
                    check(schedule.actionPending());
                }
            } else if (turns == 8) {
                check(current == previous[0] && wire.contains("Read Terms abx")
                        && !wire.contains("previousField"));
            } else {
                check(current != previous[0]);
                stale(previous[0], new JSONObject(Map.of("id", 1)));
                stale(previous[0], "click");
                stale(previous[0], "setText");
                if (!wire.contains("{\"id\":" + current + ",\"previousField\":" + previous[0] + ",")
                        || wire.split("\"previousField\"", -1).length != 2) {
                    throw new AssertionError("missing predecessor on edit " + turns
                            + " inWebView=" + inWebView);
                }
                check(wire.contains("\"focus\":" + current));
            }
            previous[0] = current;
            switch (turns) {
                case 2 -> field.text += "a";
                case 3 -> field.text += "b";
                case 4 -> {}
                case 5 -> field.offset = 0;
                case 6 -> field.offset = -1;
                case 7 -> field.text += "x";
                case 8 -> {
                    field.offset = 0;
                    field.text = "Terms";
                }
                case 9 -> field.text = "Rules";
                case 10 -> {}
                default -> { return true; }
            }
            next();
            return false;
        };
        stream(out);
        check(turns == 11);
    }

    private void stale(int node, Object action) {
        try {
            A11yActor.act(bridge, displays, new JSONObject(Map.of("grant", "test", "display", 7,
                    "node", node, "action", action, "text", "replacement")));
            throw new AssertionError("performed a stale action on node " + node);
        } catch (RequestException expected) {
            check("stale".equals(expected.getCode()));
        }
    }

    private enum Gap {
        FOCUS, DISABLED, HIDDEN, SENSITIVE, PASSWORD, PARTIAL, FRAME, MISSING, ROLE, READ_ONLY,
        VIEW, CONNECTION, TASK, WINDOW_MOVED, EMBEDDED, TWO_WINDOWS, TWO_FIELDS, NO_INPUT,
        OTHER_DISPLAY, FINISH, RESTART, SAME_BYTES, SENSITIVE_SAME_BYTES, RECONNECT,
        REFUSED, DURING_CHECK, DURING_WRITE, FOCUSED_SIBLING, MASKED_FOCUS, WEB_UNAVAILABLE,
        ROOT_UNAVAILABLE, HOST_UNAVAILABLE
    }

    private void showField(Field field, Gap gap, boolean middle) {
        if (gap == Gap.WEB_UNAVAILABLE || gap == Gap.HOST_UNAVAILABLE) {
            AccessibilityNodeInfo page = new AccessibilityNodeInfo(42, 504, "form") {
                @Override public String getClassName() {
                    return gap == Gap.WEB_UNAVAILABLE ? "android.webkit.WebView" : "android.view.View";
                }
            };
            page.focused = true;
            page.children.add(middle ? null : field);
            show(page);
            return;
        }
        if (gap != Gap.EMBEDDED && gap != Gap.TWO_FIELDS && gap != Gap.FOCUSED_SIBLING
                && gap != Gap.MASKED_FOCUS) {
            show(field);
            return;
        }
        AccessibilityNodeInfo root = new AccessibilityNodeInfo(42, 500, "form");
        if (gap == Gap.EMBEDDED) {
            field.parent = root.id;
            field.window = middle ? 44 : 43;
        } else if (middle && gap == Gap.MASKED_FOCUS) {
            AccessibilityNodeInfo masked = new AccessibilityNodeInfo(42, 502, "secret group");
            AccessibilityNodeInfo child = new AccessibilityNodeInfo(42, 503, "secret child");
            masked.password = child.password = child.editable = child.focused = true;
            masked.children.add(child);
            root.children.add(masked);
        } else if (middle && gap == Gap.FOCUSED_SIBLING) {
            AccessibilityNodeInfo sibling = new AccessibilityNodeInfo(42, 501, "other");
            sibling.focused = true;
            root.children.add(sibling);
        } else if (middle) {
            root.children.add(new Field(501));
        }
        root.children.add(field);
        show(root);
    }

    /** A transition cannot start or end at an ineligible field, or skip over a failed read. */
    private void interrupted(Gap gap) throws Exception {
        int view = 200 + gap.ordinal();
        Field first = new Field(view);
        showField(first, gap, false);
        A11yWatch.Commit[] edit = new A11yWatch.Commit[1];
        A11yEditor editor = A11yEditor.start(7, 1);
        if (gap != Gap.NO_INPUT) {
            editor.connected(7);
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream() {
            @Override public void flush() {
                if (turns == 2 && gap == Gap.DURING_WRITE) {
                    A11yEditor.start(7, 1).connected(7);
                }
            }
        };
        A11ySession.stop = () -> {
            String wire = out.toString(StandardCharsets.UTF_8);
            out.reset();
            if (++turns == 1) {
                return false;
            }
            if (wire.contains("previousField") && !(turns == 3 && gap == Gap.DURING_WRITE)) {
                throw new AssertionError("continued through " + gap + " at " + turns);
            }
            if (turns == 4) {
                check(wire.contains("\"event\":\"snapshot\""));
                if (gap == Gap.PARTIAL || gap == Gap.FRAME || gap == Gap.ROOT_UNAVAILABLE
                        || gap == Gap.WEB_UNAVAILABLE || gap == Gap.HOST_UNAVAILABLE) {
                    A11ySchedule schedule = bridge.watches.iterator().next().schedule;
                    edit[0].confirmed();
                    check(!schedule.actionPending());
                    A11yWatch.Commit fresh = A11yWatch.committing(editor, 7);
                    if (fresh == null) {
                        throw new AssertionError("still waiting for focus after " + gap);
                    }
                    fresh.confirmed();
                    check(schedule.actionPending());
                } else if (gap == Gap.TWO_FIELDS || gap == Gap.WINDOW_MOVED || gap == Gap.VIEW
                        || gap == Gap.MASKED_FOCUS) {
                    check(A11yWatch.committing(editor, 7) == null);
                }
                return true;
            }
            if (turns == 3) {
                GuestApplication.onCheck = () -> {};
                GuestApplication.locked = false;
                switch (gap) {
                    case REFUSED, DURING_CHECK, SAME_BYTES, SENSITIVE_SAME_BYTES ->
                            check(wire.isEmpty() && id(view) > 0);
                    case DURING_WRITE -> check(wire.contains("previousField") && bridge.nodes.isEmpty());
                    case MASKED_FOCUS -> {
                        check(!wire.contains("secret child") && !wire.contains("secret group"));
                        check(A11yWatch.committing(editor, 7) == null);
                    }
                    case PARTIAL, FRAME, ROOT_UNAVAILABLE, WEB_UNAVAILABLE, HOST_UNAVAILABLE -> {
                        check(wire.contains("\"truncated\":true"));
                        check(wire.contains("\"focus\":null") ==
                                (gap == Gap.FRAME || gap == Gap.ROOT_UNAVAILABLE));
                        check(A11yWatch.committing(editor, 7) == null);
                    }
                    default -> check(wire.contains("\"event\":\"snapshot\""));
                }
                if (edit[0] != null) {
                    edit[0].confirmed();
                    if (bridge.watches.iterator().next().schedule.actionPending()) {
                        throw new AssertionError("late edit acquired priority after " + gap);
                    }
                }
                first.text += "ab";
                showField(first, gap, false);
                switch (gap) {
                    case RESTART, RECONNECT, NO_INPUT, OTHER_DISPLAY, FINISH ->
                            A11yEditor.start(7, 1).connected(7);
                    default -> {}
                }
                next();
                return false;
            }
            check(turns == 2 && wire.contains("\"focus\":" + id(view)));
            edit[0] = A11yWatch.committing(editor, 7);
            check((edit[0] == null) == (gap == Gap.NO_INPUT));
            Field middle = new Field(view);
            middle.text += "a";
            showField(middle, gap, true);
            switch (gap) {
                case FOCUS -> middle.focused = false;
                case DISABLED -> middle.disabled = true;
                case HIDDEN -> middle.hidden = true;
                case SENSITIVE -> middle.sensitive = true;
                case PASSWORD -> middle.password = true;
                case PARTIAL -> middle.text += "x".repeat(A11yTree.MAX_STRING_BYTES);
                case FRAME -> middle.text += "x".repeat(4_096);
                case MISSING -> bridge.windows.put(7, List.of());
                case ROOT_UNAVAILABLE -> show(null);
                case ROLE -> middle.multiLine = true;
                case READ_ONLY -> middle.editable = false;
                case VIEW -> middle.id++;
                case CONNECTION -> middle.connectionId++;
                case TASK -> bridge.windows.put(7,
                        List.of(new AccessibilityWindowInfo(42, 7, middle, 9)));
                case WINDOW_MOVED -> bridge.windows.put(7,
                        List.of(new AccessibilityWindowInfo(42, 8, middle)));
                case TWO_WINDOWS -> bridge.windows.put(7, List.of(
                        new AccessibilityWindowInfo(42, 7, middle),
                        new AccessibilityWindowInfo(43, 7, null)));
                case SENSITIVE_SAME_BYTES -> {
                    middle.text = first.text;
                    middle.sensitive = true;
                }
                case OTHER_DISPLAY -> A11yEditor.start(8, 1).connected(8);
                case FINISH -> editor.disconnected();
                case RESTART -> A11yEditor.start(7, 1).connected(7);
                case SAME_BYTES -> {
                    A11yEditor.start(7, 1).connected(7);
                    middle.text = first.text;
                }
                case RECONNECT -> editor.connected(7);
                case REFUSED, DURING_CHECK -> GuestApplication.onCheck = new Runnable() {
                    int checks;
                    @Override public void run() {
                        if (++checks == 2) {
                            if (gap == Gap.REFUSED) {
                                GuestApplication.locked = true;
                            } else {
                                A11yEditor.start(7, 1).connected(7);
                            }
                        }
                    }
                };
                case NO_INPUT, DURING_WRITE, EMBEDDED, TWO_FIELDS, FOCUSED_SIBLING,
                        MASKED_FOCUS, WEB_UNAVAILABLE -> {}
            }
            next();
            return false;
        };
        stream(out, gap == Gap.FRAME ? 2_048 : GuestLimits.REPLY_BYTES);
        check(turns == 4);
    }

    private void restart(boolean rebind) throws Exception {
        Field field = new Field(400);
        show(field);
        A11yEditor.start(7, 1).connected(7);
        bridge.onServiceConnected();
        try {
            JSONObject request = new JSONObject(Map.of("display", 7, "grant", "test"));
            for (int pass = 0; pass < 2; pass++) {
                turns = 0;
                A11ySession.stop = () -> ++turns == 2;
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                A11yWatch.stream(bridge, displays, request, null, out);
                String wire = out.toString(StandardCharsets.UTF_8);
                check(wire.contains("\"event\":\"snapshot\"") && !wire.contains("previousField"));
                field.text += "a";
                if (rebind) {
                    bridge.onServiceConnected();
                }
            }
        } finally {
            bridge.onDestroy();
            A11yEditor.current().finish();
        }
        check(A11yBudget.SHARED.available() == total);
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

    private enum WebChange { SAME, TEXT, LABEL, BUTTON, LINK, ABSENT }

    /** Chromium can offer a click without a span, even when the description is the only label. */
    private void webLink(WebChange change) throws Exception {
        class WebNode extends AccessibilityNodeInfo {
            String role = change == WebChange.LINK ? "button" : "link";
            String label = "Read";

            WebNode() { super(42, 31, change == WebChange.TEXT ? "Terms" : null); }

            @Override public String getContentDescription() { return label; }
            @Override public Bundle getExtras() {
                return new Bundle() {
                    @Override public CharSequence getCharSequence(String key) {
                        return key.equals("AccessibilityNodeInfo.chromeRole") ? role : null;
                    }
                };
            }
        }
        WebNode node = new WebNode();
        show(node);
        int[] first = {0};
        int before = AccessibilityNodeInfo.performed;
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        A11ySession.stop = () -> {
            if (++turns == 1) {
                return false;
            }
            if (turns == 2) {
                first[0] = id(31);
                String frame = out.toString(StandardCharsets.UTF_8);
                check(frame.contains("\"label\":\"Read\"") && !frame.contains("Terms"));
                out.reset();
                switch (change) {
                    case SAME -> {}
                    case TEXT -> node.text = "Privacy";
                    case LABEL -> node.label = "Buy";
                    case BUTTON -> node.role = "button";
                    case LINK -> node.role = "link";
                    case ABSENT -> show(new AccessibilityNodeInfo(42, 32, "Other"));
                }
                if (change != WebChange.SAME && change != WebChange.ABSENT) {
                    stale(first[0], "click"); // Refresh before the next publication.
                }
            } else if (turns == 3 && change == WebChange.ABSENT) {
                check(!bridge.nodes.get(7).containsKey(first[0]));
                node.role = "button";
                node.label = "Buy";
                show(node);
            } else {
                int current = id(31);
                if (change == WebChange.SAME) {
                    check(current == first[0] && out.size() == 0);
                } else {
                    stale(first[0], "click");
                    check(current != first[0] && out.toString(StandardCharsets.UTF_8)
                            .contains("{\"id\":" + current + ",\"role\":\"" + node.role + "\""));
                }
                try {
                    A11yActor.act(bridge, displays, new JSONObject(Map.of("grant", "test",
                            "display", 7, "node", current, "action", "click")));
                } catch (RequestException e) {
                    throw new AssertionError(change.name(), e);
                }
                return true;
            }
            next();
            return false;
        };
        stream(out);
        check(AccessibilityNodeInfo.performed == before + 1);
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
