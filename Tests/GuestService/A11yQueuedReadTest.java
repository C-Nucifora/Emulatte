package org.local.emulatte.guest;

import android.os.SystemClock;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;

/** Drive the real watch with a label that stays stale until Android clears its cache. */
final class A11yQueuedReadTest {
    private final A11yBridge bridge = new A11yBridge();
    private final Displays displays = new Displays(bridge);
    private final List<A11yBudget.Read> busy = new ArrayList<>();
    private final List<String> reads = new ArrayList<>();
    private final AccessibilityNodeInfo name = new AccessibilityNodeInfo(42, 81, "Name");
    private final ByteArrayOutputStream frames = new ByteArrayOutputStream();
    private A11yWatch.Commit edit;
    private int polls;

    public static void main(String[] args) throws Exception {
        for (Action action : Action.values()) {
            new A11yQueuedReadTest().queuedAction(action);
        }
        new A11yQueuedReadTest().focusAfterClick();
        new A11yQueuedReadTest().focusWithEdit(false);
        new A11yQueuedReadTest().focusWithEdit(true);
        for (SkipFocus reason : SkipFocus.values()) {
            new A11yQueuedReadTest().skipFocus(reason);
        }
        new A11yQueuedReadTest().slowScreen(false);
        new A11yQueuedReadTest().slowScreen(true);
        new A11yQueuedReadTest().expiredEdit(false);
        new A11yQueuedReadTest().expiredEdit(true);
        new A11yQueuedReadTest().expiredAfterFailedRefresh(false);
        new A11yQueuedReadTest().expiredAfterFailedRefresh(true);
        for (FocusChange change : FocusChange.values()) {
            new A11yQueuedReadTest().focusAfterFailedRefresh(change, false);
            new A11yQueuedReadTest().focusAfterFailedRefresh(change, true);
        }
        for (Retry retry : Retry.values()) {
            new A11yQueuedReadTest().commitAcrossRetry(retry);
        }
        for (QueuedEdit work : QueuedEdit.values()) {
            new A11yQueuedReadTest().disconnectWhileWaiting(work);
        }
        clickDuringExpiredEdit();
        expireDuringClear(false);
        expireDuringClear(true);
        new A11yQueuedReadTest().commitIdentity();
        new A11yQueuedReadTest().commitAcrossLock(false);
        new A11yQueuedReadTest().commitAcrossLock(true);
        for (Action action : List.of(Action.EDIT, Action.FOCUS)) {
            new A11yQueuedReadTest().lostAccessDuringClear(action, false);
            new A11yQueuedReadTest().lostAccessDuringClear(action, true);
        }
        new A11yQueuedReadTest().restartedEditor(false);
        new A11yQueuedReadTest().restartedEditor(true);
        for (Overlap overlap : Overlap.values()) {
            new A11yQueuedReadTest().overlap(overlap);
        }
        for (Rejection reason : Rejection.values()) {
            new A11yQueuedReadTest().rejectedClick(reason);
        }
        for (Phase phase : Phase.values()) {
            new A11yQueuedReadTest().during(phase);
        }
        queued(false);
        queued(true);
        cancelledAction();
        mixedSizes();
        animation();
        System.out.println("pass: clicks, focus and confirmed commits while waiting for screen memory");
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
        act("click", null);
    }

    private void act(String action, String error) {
        int id = bridge.ids.of(new A11yNode.Key(42, 81));
        JSONObject request = new JSONObject(Map.of("display", 7, "node", id,
                "grant", "test", "action", action));
        try {
            A11yActor.act(bridge, displays, request);
            check(error == null);
        } catch (RequestException e) {
            if (!e.getCode().equals(error)) {
                throw new AssertionError(e);
            }
        }
    }

    private static boolean enter(A11yBudget.Read read) {
        try {
            return read.enter(0);
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
    }

    private void fillBudget() {
        fillBudget(0);
    }

    private void fillBudget(long leave) {
        while (A11yBudget.SHARED.available() >= leave + A11yBudget.READ) {
            A11yBudget.Read room = A11yBudget.SHARED.new Read();
            busy.add(room);
            check(enter(room));
        }
    }

    private enum Action { CLICK, EDIT, FOCUS }

    private void queuedAction(Action action) throws Exception {
        long total = A11yBudget.SHARED.available();
        A11yBudget.Read first = A11yBudget.SHARED.new Read();
        bridge.onServiceConnected();
        SystemClock.now = 0;
        A11yEditor editor = A11yEditor.start(7, 1);
        if (action != Action.FOCUS) editor.connected(7);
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
        button.editable = action != Action.CLICK;
        button.focused = action == Action.EDIT;
        if (action == Action.FOCUS) {
            button.refreshed = new AccessibilityNodeInfo(42, 81, "Hide");
            button.refreshed.editable = true;
            bridge.onClear = () -> button.focused = true;
        }
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, button)));
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> {} // First snapshot publishes the button.
                case 2 -> {
                    fillBudget();
                    check(!enter(first));
                    schedule().request(SystemClock.now = 100);
                }
                case 3 -> {
                    // The queued watch checks its connection between admission attempts.
                    check(reads.size() == 1);
                    SystemClock.now = 200;
                    switch (action) {
                        case CLICK -> click();
                        case EDIT -> {
                            A11yWatch.Commit commit = A11yWatch.committing(editor, 7);
                            check(commit != null && !schedule().actionPending());
                            commit.confirmed();
                        }
                        case FOCUS -> act("focus", null);
                    }
                    busy.forEach(A11yBudget.Read::close);
                    busy.clear();
                    check(A11yBudget.SHARED.available() >= A11yBudget.READ);
                    if (enter(first)) {
                        throw new AssertionError("older reader ran before " + action);
                    }
                }
                case 4 -> {
                    if (!reads.equals(List.of("Hide", "Opening"))) {
                        throw new AssertionError("first available read after action: " + reads);
                    }
                    if (action == Action.FOCUS) {
                        // A second action cannot take the displaced reader's next turn.
                        tryClick();
                        check(reads.size() == 2);
                    }
                    check(enter(first));
                    if (action != Action.CLICK) {
                        if (action == Action.EDIT) {
                            // A later operation can be captured but does nothing until confirmed.
                            check(A11yWatch.committing(editor, 7) != null);
                            check(!schedule().actionPending());
                        }
                        check(bridge.clears == 1 && schedule().next() == Long.MAX_VALUE);
                        return true;
                    }
                    check(schedule().next() == 700);
                    SystemClock.now = 700;
                }
                default -> {
                    // A late success from a previous watch can require a fresh read only.
                    bridge.watches.iterator().next().clicked(800, new Object());
                    check(!schedule().actionPending() && schedule().takeClick());
                    return true;
                }
            }
            return false;
        };
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, frames);
            check(reads.equals(action == Action.CLICK ? List.of("Hide", "Opening", "Reveal")
                    : List.of("Hide", "Opening")));
            check(frames.toString(StandardCharsets.UTF_8).contains(
                    action == Action.CLICK ? "Reveal" : "Opening"));
            if (action == Action.FOCUS) {
                checkFocus(button);
            }
        } finally {
            editor.finish();
            first.close();
            busy.forEach(A11yBudget.Read::close);
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    /** The click still settles at 600. A commit during the focus clear needs its own read. */
    private void focusAfterClick() throws Exception {
        name.onRead = () -> {
            if (polls == 2) SystemClock.now += 250;
        };
        bridge.onClear = () -> {
            if (bridge.clears == 2) {
                name.focused = true;
                A11yEditor editor = A11yEditor.start(7, 1);
                editor.connected(7);
                edit = A11yWatch.committing(editor, 7);
                check(edit != null);
                edit.confirmed();
            }
        };
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> name.focused = false;
                case 2 -> {
                    SystemClock.now = 100;
                    click();
                }
                case 3 -> {
                    check(SystemClock.now == 350 && schedule().next() == 600);
                    act("focus", null);
                    check(schedule().take(449) == A11ySchedule.Work.NONE);
                    check(schedule().next() == 450);
                    SystemClock.now = 450;
                }
                case 4 -> {
                    checkFocus(name);
                    check(bridge.clears == 2 && schedule().actionPending());
                    check(schedule().next() == 550);
                    SystemClock.now = 550;
                }
                case 5 -> {
                    check(bridge.clears == 3 && !schedule().actionPending());
                    check(schedule().next() == 650);
                    SystemClock.now = 650;
                }
                default -> {
                    check(bridge.clears == 4 && schedule().next() == Long.MAX_VALUE);
                    return true;
                }
            }
            return false;
        };
        watchField();
        check(polls == 6);
    }

    /** Either request can expire during a shared clear. The other still owns the turn. */
    private void focusWithEdit(boolean expireEdit) throws Exception {
        bridge.onClear = () -> {
            if (expireEdit) {
                A11yEditor.current().disconnected();
            } else {
                bridge.nodes.remove(7);
            }
        };
        bridge.onWindows = () -> reads.add(name.text);
        A11ySession.stop = () -> {
            if (++polls == 1) return false;
            if (polls == 2) {
                SystemClock.now = 100;
                edit = A11yWatch.committing(A11yEditor.current(), 7);
                check(edit != null);
                name.focused = false;
                if (!expireEdit) edit.confirmed();
                act("focus", null);
                if (expireEdit) {
                    check(A11yWatch.committing(A11yEditor.current(), 7) != null);
                    edit.confirmed();
                }
                return false;
            }
            check(bridge.clears == 1 && schedule().next() == Long.MAX_VALUE);
            return true;
        };
        watchField();
        check(polls == 3 && reads.size() == 2);
    }

    private enum SkipFocus {
        EVENT, ACCESSIBILITY, REFUSED, FALLBACK, ALREADY, READ_ONLY, DISABLED, HIDDEN, SENSITIVE,
        PASSWORD, VISIBLE_PASSWORD, TOO_LONG, BAD_TEXT, STALE, GONE, REPLACED, REVOKED, PASSWORD_EDITOR,
        OTHER_WATCH, SHOWN_READ_ONLY, PARTIAL, CUT, FRAME, SHOWN_PASSWORD
    }

    private void skipFocus(SkipFocus reason) throws Exception {
        int[] attempts = {0};
        AccessibilityNodeInfo live = new AccessibilityNodeInfo(42, 81, "Name") {
            @Override public boolean isEnabled() { return reason != SkipFocus.DISABLED; }
            @Override public boolean isVisibleToUser() { return reason != SkipFocus.HIDDEN; }
            @Override public boolean isAccessibilityDataSensitive() { return reason == SkipFocus.SENSITIVE; }
            @Override public int getInputType() { return reason == SkipFocus.VISIBLE_PASSWORD ? 0x91 : 1; }

            @Override public CharSequence getText() {
                if (reason == SkipFocus.BAD_TEXT) throw new IllegalStateException();
                return super.getText();
            }

            @Override public boolean performAction(int action, android.os.Bundle args) {
                attempts[0]++;
                check(action == (reason == SkipFocus.ACCESSIBILITY
                        ? ACTION_ACCESSIBILITY_FOCUS : ACTION_FOCUS));
                switch (reason) {
                    case GONE -> bridge.nodes.remove(7);
                    case REPLACED -> bridge.watches.iterator().next().revoke();
                    case OTHER_WATCH -> {
                        int field = bridge.ids.of(new A11yNode.Key(42, 81));
                        bridge.nodes.get(7).compute(field, (id, shown) -> A11yActions.Target.from(
                                A11yReader.copy(name), shown.connection(), new Object(), shown.read()));
                    }
                    case REVOKED -> A11ySession.active = "new";
                    case PASSWORD_EDITOR -> A11yEditor.start(7, 0x81);
                    case REFUSED, FALLBACK -> { return false; }
                    default -> {}
                }
                return true;
            }
        };
        live.editable = reason != SkipFocus.READ_ONLY;
        live.focused = reason == SkipFocus.FALLBACK || reason == SkipFocus.ALREADY;
        live.password = reason == SkipFocus.PASSWORD;
        if (reason == SkipFocus.STALE) live.id++;
        if (reason == SkipFocus.TOO_LONG) live.text = "é".repeat(A11yTree.MAX_STRING_BYTES / 2 + 1);
        name.refreshed = live;
        if (reason == SkipFocus.PARTIAL) name.text = "x".repeat(A11yTree.MAX_STRING_BYTES + 1);
        name.password = reason == SkipFocus.SHOWN_PASSWORD;
        // A password mark survives the end of this watch.
        AccessibilityNodeInfo form = new AccessibilityNodeInfo(42, name.password ? 79 : 80, "Form");
        form.children.add(name);
        if (reason == SkipFocus.CUT) form.children.add(null);
        if (reason == SkipFocus.FRAME) {
            form.children.add(new AccessibilityNodeInfo(42, 82, "x".repeat(4096)));
        }
        A11ySession.stop = () -> {
            if (++polls == 1) {
                name.focused = false;
                name.editable = reason != SkipFocus.SHOWN_READ_ONLY;
                return false;
            }
            switch (reason) {
                case EVENT -> bridge.onAccessibilityEvent(new AccessibilityEvent(7, 42,
                        AccessibilityEvent.TYPE_WINDOWS_CHANGED, 0));
                case ACCESSIBILITY -> act("a11yFocus", null);
                case REFUSED -> act("focus", "refused");
                case STALE -> act("focus", "stale");
                default -> act("focus", null);
            }
            if (schedule().actionPending()
                    || schedule().next() != (reason == SkipFocus.EVENT ? 100 : Long.MAX_VALUE)) {
                throw new AssertionError("promoted " + reason);
            }
            return true;
        };
        watchField(form, reason == SkipFocus.FRAME ? 2048 : GuestLimits.REPLY_BYTES);
        check(polls == 2 && bridge.clears == 0);
        check(attempts[0] == (reason == SkipFocus.EVENT || reason == SkipFocus.STALE ? 0 : 1));
    }

    /** Capture before dispatch. Multiple operations can share one later editor answer. */
    private void commitIdentity() throws Exception {
        long total = A11yBudget.SHARED.available();
        bridge.onServiceConnected();
        SystemClock.now = 0;
        A11yEditor editor = A11yEditor.start(7, 1);
        editor.connected(7);
        check(A11yWatch.committing(editor, 7) == null);
        AccessibilityNodeInfo field = new AccessibilityNodeInfo(42, 81, "Name");
        field.focused = field.editable = true;
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, field)));
        A11yWatch.Commit[] pending = new A11yWatch.Commit[1];
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> {}
                case 2 -> {
                    pending[0] = A11yWatch.committing(editor, 7);
                    check(pending[0] != null);
                    field.focused = false;
                    schedule().request(SystemClock.now = 100);
                }
                case 3 -> {
                    pending[0].confirmed(); // The watch saw focus leave before the keyboard did.
                    check(!schedule().actionPending());
                    check(A11yWatch.committing(editor, 7) == null);
                    editor.connected(7);
                    check(A11yWatch.committing(editor, 12) == null);
                    A11yWatch.Commit old = A11yWatch.committing(editor, 7);
                    editor.disconnected();
                    old.confirmed();
                    check(!schedule().actionPending());
                    editor.connected(7);
                    old.confirmed();
                    check(!schedule().actionPending());
                    A11yWatch.Commit revoked = A11yWatch.committing(editor, 7);
                    A11ySession.active = "new";
                    revoked.confirmed();
                    check(A11yWatch.committing(editor, 7) == null);
                    A11ySession.active = "test";
                    check(!schedule().actionPending());
                    A11yWatch.Commit first = A11yWatch.committing(editor, 7);
                    A11yWatch.Commit second = A11yWatch.committing(editor, 7);
                    SystemClock.now = 200;
                    first.confirmed();
                    check(schedule().actionPending());
                    bridge.onClear = second::confirmed;
                }
                case 4 -> {
                    check(bridge.clears == 1 && schedule().next() == Long.MAX_VALUE);
                    check(!schedule().actionPending());
                    A11yEditor next = A11yEditor.start(7, 1);
                    next.connected(7);
                    A11yWatch.committing(next, 7).confirmed();
                    check(schedule().actionPending());
                    next.disconnected(); // Focus lost while queued.
                    check(!schedule().actionPending() && schedule().next() == Long.MAX_VALUE);
                    next.connected(7);
                    A11yWatch.committing(next, 7).confirmed();
                    SystemClock.now = 300;
                    schedule().clicked(300); // Both requests share one clear.
                }
                default -> {
                    check(polls == 5 && bridge.clears == 2 && schedule().next() == 800);
                    check(!schedule().actionPending());
                    A11yEditor password = A11yEditor.start(7, 0x81);
                    password.connected(7);
                    check(A11yWatch.committing(password, 7) == null);
                    return true;
                }
            }
            return false;
        };
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, new ByteArrayOutputStream());
            check(polls == 5);
        } finally {
            A11ySession.active = "test";
            A11yEditor.current().finish();
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    private void watchField() throws Exception {
        watchField(name);
    }

    private void watchField(AccessibilityNodeInfo root) throws Exception {
        watchField(root, GuestLimits.REPLY_BYTES);
    }

    private void watchField(AccessibilityNodeInfo root, int replyBytes) throws Exception {
        long total = A11yBudget.SHARED.available();
        bridge.onServiceConnected();
        SystemClock.now = 0;
        A11yEditor.start(7, 1).connected(7);
        name.focused = name.editable = true;
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, root)));
        try {
            A11yWatch.stream(bridge, displays, new JSONObject(Map.of("display", 7, "grant", "test")),
                    null, frames, replyBytes);
        } finally {
            GuestApplication.locked = false;
            A11ySession.active = "test";
            A11yEditor.current().finish();
            bridge.onDestroy();
        }
        check(A11yBudget.SHARED.available() == total);
    }

    /** Every walk costs 700 ms. Only a live action can shorten the next rest. */
    private void slowScreen(boolean expire) throws Exception {
        name.onRead = () -> SystemClock.now += 700;
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> {}
                case 2 -> {
                    schedule().request(700);
                    edit = A11yWatch.committing(A11yEditor.current(), 7);
                    edit.confirmed();
                    check(schedule().next() == 800);
                    check(schedule().take(799) == A11ySchedule.Work.NONE);
                    if (expire) {
                        bridge.onClear = A11yEditor.current()::disconnected;
                    }
                    SystemClock.now = 800;
                }
                case 3 -> {
                    check(bridge.clears == 1 && !schedule().actionPending());
                    if (expire) {
                        check(SystemClock.now == 800 && schedule().next() == 1_400);
                        return true;
                    }
                    check(SystemClock.now == 1_500 && schedule().next() == Long.MAX_VALUE);
                    edit.confirmed();
                    schedule().request(1_500);
                    check(schedule().next() == 2_200);
                    click();
                    check(schedule().next() == 1_600);
                    check(schedule().take(1_599) == A11ySchedule.Work.NONE);
                    SystemClock.now = 1_600;
                }
                default -> {
                    check(SystemClock.now == 2_300 && bridge.clears == 2);
                    check(!schedule().actionPending() && schedule().next() == 3_000);
                    return true;
                }
            }
            return false;
        };
        watchField();
        check(polls == (expire ? 3 : 4));
    }

    /** An expired edit must not insert a walk ahead of a settled click. */
    private void expiredEdit(boolean afterClick) throws Exception {
        name.onRead = () -> SystemClock.now += 200;
        A11ySession.stop = () -> {
            int poll = ++polls;
            if (poll == 1) {
                return false;
            }
            if (afterClick && poll == 2) {
                SystemClock.now = 300;
                click();
                return false;
            }
            if (poll == (afterClick ? 3 : 2)) {
                edit = A11yWatch.committing(A11yEditor.current(), 7);
                edit.confirmed();
                bridge.onClear = A11yEditor.current()::disconnected;
                SystemClock.now += 100;
                return false;
            }
            if (poll == 5) {
                check(SystemClock.now == 1_000 && bridge.clears == 3);
                return true;
            }
            check(!schedule().actionPending());
            check(schedule().next() == (afterClick ? 800 : Long.MAX_VALUE));
            if (afterClick) {
                check(SystemClock.now == 600 && bridge.clears == 2);
                SystemClock.now = 800;
            }
            return !afterClick;
        };
        watchField();
        check(polls == (afterClick ? 5 : 3));
    }

    /** A failed settled read must not keep the next edit alive after disconnection. */
    private void expiredAfterFailedRefresh(boolean settled) throws Exception {
        A11yBudget budget = A11yBudget.SHARED;
        bridge.onWindows = () -> reads.add("walk");
        A11ySession.stop = () -> {
            if (++polls == 1 && settled) {
                schedule().changed(0);
            } else if (polls == 2) {
                bridge.cache.clear(() -> true);
                name.children.add(new AccessibilityNodeInfo(42, 82, "Extra"));
                SystemClock.now = 500;
                if (!settled) {
                    schedule().request(500);
                }
            } else if (polls == 3) {
                check(bridge.nodes.get(7).size() == 2 && !budget.canGrow(1));
                check(schedule().next() == Long.MAX_VALUE && bridge.clears == (settled ? 1 : 0));
                bridge.cache.clear(() -> true);
                SystemClock.now = 600;
                A11yWatch.committing(A11yEditor.current(), 7).confirmed();
                bridge.onClear = () -> {
                    A11yEditor.current().disconnected();
                    check(!schedule().actionPending() && schedule().next() == Long.MAX_VALUE);
                    check(budget.available() == A11yBudget.READ);
                    // Only the first click can pass a stale ordinary waiter.
                    tryClick();
                    tryClick();
                };
            } else if (polls == 4) {
                check(!schedule().actionPending() && schedule().next() == Long.MAX_VALUE);
                return true;
            }
            return false;
        };
        watchWithoutRoomToGrow(name, 2);
        check(polls == 4);
        if (!reads.equals(List.of("walk", "walk", "click", "click"))) {
            throw new AssertionError("settled=" + settled + " reads=" + reads);
        }
    }

    private void tryClick() {
        check(A11yBudget.SHARED.available() >= A11yBudget.READ);
        A11ySchedule click = new A11ySchedule(SystemClock.now);
        click.clicked(SystemClock.now);
        try (A11yBudget.Read press = A11yBudget.SHARED.new Read()) {
            if (press.enter(0, bridge.cache, () -> true, click::takeClick, 0, click)) {
                check(press.admittedAction() && press.fresh());
                reads.add("click");
            }
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
    }

    private enum FocusChange { NONE, DISPLAY, CONNECTION, BLUR, READ_ONLY }

    /** Focus can change before the walk runs out of memory or the new targets fail to fit. */
    private void focusAfterFailedRefresh(FocusChange change, boolean retry) throws Exception {
        A11ySession.stop = () -> {
            switch (++polls) {
                case 2 -> {
                    edit = A11yWatch.committing(A11yEditor.current(), 7);
                    check(edit != null);
                    bridge.cache.clear(() -> true);
                    if (retry) {
                        // Three competing reads leave room for the field but not all its children.
                        fillBudget(A11yBudget.READ);
                        largeRows(name, 13);
                    } else {
                        name.children.add(new AccessibilityNodeInfo(42, 82, "Extra"));
                    }
                    switch (change) {
                        case DISPLAY -> bridge.windows.put(7,
                                List.of(new AccessibilityWindowInfo(42, 8, name)));
                        case CONNECTION -> name.connectionId++;
                        case BLUR -> name.focused = false;
                        case READ_ONLY -> name.editable = false;
                        case NONE -> {}
                    }
                    schedule().request(SystemClock.now = 500);
                }
                case 3 -> {
                    if (retry) {
                        check(bridge.nodes.get(7).size() == 2 && schedule().next() == 600);
                        busy.forEach(A11yBudget.Read::close);
                        busy.clear();
                        edit.confirmed();
                        if (schedule().actionPending()) reads.add("edit");
                        // A click can pass the retry during its clear unless the edit is live.
                        bridge.onClear = this::tryClick;
                        SystemClock.now = 600;
                        return false;
                    }
                    check(bridge.nodes.get(7).size() == 2 && !A11yBudget.SHARED.canGrow(1));
                    check(schedule().next() == Long.MAX_VALUE);
                    edit.confirmed();
                    if (schedule().actionPending() != (change == FocusChange.NONE)) {
                        throw new AssertionError("late confirmation after " + change);
                    }
                    return true;
                }
                case 4 -> { return true; }
            }
            return false;
        };
        if (retry) {
            try {
                watchField();
            } finally {
                busy.forEach(A11yBudget.Read::close);
            }
            check(polls == 4 && bridge.clears == 1);
            if (!reads.equals(List.of(change == FocusChange.NONE ? "edit" : "click"))) {
                throw new AssertionError("retry after " + change + " got " + reads);
            }
            return;
        }
        watchWithoutRoomToGrow(name, 2);
        check(polls == 3);
    }

    private enum Retry {
        RETAIN_SAME, RETAIN_MOVED, PARTIAL_SAME, PARTIAL_MOVED,
        MISSED_PENDING, MISSED_NEW, MISSED_MOVED, MISSED_RESTART,
        WEB_MISSED, WEB_BLURRED, PRUNED_CONFLICT, PRUNED_SAME, PRUNED_MOVED
    }

    private void checkFocus(AccessibilityNodeInfo field) {
        int id = bridge.ids.of(new A11yNode.Key(42, field.id));
        check(frames.toString(StandardCharsets.UTF_8).contains("\"focus\":" + id + ","));
        frames.reset();
    }

    /** Confirm only after the retry publishes focus. A stale edit must let a click pass. */
    private void commitAcrossRetry(Retry retry) throws Exception {
        boolean retain = retry == Retry.RETAIN_SAME || retry == Retry.RETAIN_MOVED;
        boolean moved = retry == Retry.RETAIN_MOVED || retry == Retry.PARTIAL_MOVED
                || retry == Retry.MISSED_MOVED || retry == Retry.PRUNED_MOVED;
        boolean missed = switch (retry) {
            case MISSED_PENDING, MISSED_NEW, MISSED_MOVED, MISSED_RESTART, WEB_MISSED -> true;
            default -> false;
        };
        boolean pruned = retry == Retry.PRUNED_SAME || retry == Retry.PRUNED_MOVED;
        boolean fresh = retry == Retry.MISSED_NEW || retry == Retry.MISSED_MOVED
                || retry == Retry.WEB_MISSED || retry == Retry.WEB_BLURRED || pruned;
        boolean lost = moved || retry == Retry.WEB_BLURRED || retry == Retry.PRUNED_CONFLICT;
        boolean web = retry == Retry.WEB_MISSED || retry == Retry.WEB_BLURRED;
        AccessibilityNodeInfo form = new AccessibilityNodeInfo(42, 80, "Form") {
            @Override public String getClassName() { return web ? "android.webkit.WebView" : null; }
        };
        form.focused = web;
        AccessibilityNodeInfo city = new AccessibilityNodeInfo(42, 99, "City");
        city.editable = true;
        form.children.addAll(List.of(name, city));
        A11ySession.stop = () -> {
            switch (++polls) {
                case 2 -> {
                    checkFocus(name);
                    if (!missed && !web && retry != Retry.PRUNED_CONFLICT) {
                        // The watch still shows Name from the previous input connection.
                        A11yEditor.start(7, 1).connected(7);
                    }
                    if (retry == Retry.MISSED_RESTART) {
                        form.onRead = () -> {
                            A11yEditor.start(7, 1).connected(7);
                            edit = A11yWatch.committing(A11yEditor.current(), 7);
                            check(edit != null);
                        };
                    } else if (!fresh) {
                        edit = A11yWatch.committing(A11yEditor.current(), 7);
                        check(edit != null);
                    }
                    name.onRead = () -> reads.add("Name");
                    bridge.cache.clear(() -> true);
                    if (retain) {
                        form.children.add(new AccessibilityNodeInfo(42, 82, "Extra"));
                    } else {
                        fillBudget(A11yBudget.READ);
                        if (retry == Retry.WEB_BLURRED) name.focused = false;
                        if (pruned || retry == Retry.PRUNED_CONFLICT) {
                            // Android reads the focused fields, but the text allowance
                            // runs out before one of them gets a Mac node number.
                            if (!pruned) city.focused = true;
                            city.onRead = () -> reads.add("City");
                            for (int i = 0; i < A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES; i++) {
                                form.children.add(pruned ? 0 : 1, new AccessibilityNodeInfo(
                                        42, 100 + i, "x".repeat(A11yTree.MAX_STRING_BYTES)));
                            }
                        }
                        if (missed) form.children.clear();
                        largeRows(form, 13);
                        if (missed) form.children.addAll(List.of(name, city));
                    }
                    // Leave a settled read due at 1,000 so the click can compete either way.
                    schedule().changed(SystemClock.now = 500);
                }
                case 3 -> {
                    check(frames.size() == 0);
                    if (pruned || retry == Retry.PRUNED_CONFLICT) {
                        check(reads.equals(List.of("Name", "City")));
                        form.children.clear();
                        form.children.addAll(List.of(name, city));
                        city.onRead = () -> {};
                    } else {
                        check(reads.size() == (missed ? 0 : 1));
                    }
                    name.onRead = () -> {};
                    form.onRead = () -> {};
                    if ((missed && retry != Retry.MISSED_RESTART) || pruned) {
                        check(A11yWatch.committing(A11yEditor.current(), 7) == null);
                    }
                    check(schedule().next() == (retain ? 1_000 : 600));
                    if (retain) {
                        check(!A11yBudget.SHARED.canGrow(1));
                        form.children.remove(2);
                        schedule().request(600);
                    }
                    busy.forEach(A11yBudget.Read::close);
                    busy.clear();
                    form.text = "Updated";
                    name.focused = !moved;
                    city.focused = moved;
                    SystemClock.now = 600;
                }
                case 4 -> {
                    checkFocus(moved ? city : name);
                    check(schedule().next() == 1_000);
                    if (fresh) {
                        edit = A11yWatch.committing(A11yEditor.current(), 7);
                        if ((edit == null) != lost) {
                            throw new AssertionError("wrong focus after " + retry);
                        }
                    }
                    if (edit != null) edit.confirmed();
                    reads.clear();
                    if (schedule().actionPending()) reads.add("edit");
                    bridge.cache.clear(() -> true);
                    bridge.onClear = this::tryClick;
                    SystemClock.now = schedule().next();
                }
                case 5 -> { return true; }
            }
            return false;
        };
        try {
            if (retain) watchWithoutRoomToGrow(form, 4);
            else watchField(form);
        } finally {
            busy.forEach(A11yBudget.Read::close);
        }
        boolean live = !lost && retry != Retry.MISSED_PENDING;
        check(polls == 5 && bridge.clears == 2);
        if (!reads.equals(List.of(live ? "edit" : "click"))
                || SystemClock.now != (live ? 700 : 1_000)) {
            throw new AssertionError(retry + " got " + reads + " at " + SystemClock.now);
        }
    }

    /** Other displays leave room for the initial targets, but no extra ones. */
    private void watchWithoutRoomToGrow(AccessibilityNodeInfo root, int targets) throws Exception {
        A11yBudget budget = A11yBudget.SHARED;
        long others = budget.available() - A11yBudget.READ - (1024 + 320 * targets);
        long held = 0;
        try {
            while (held < others) {
                try (A11yBudget.Read room = budget.new Read()) {
                    check(enter(room) && room.retain(Math.min(5_040_000, others - held), 0));
                    room.sending(false);
                    held += room.publish();
                }
            }
            watchField(root);
        } finally {
            budget.forget(held);
        }
    }

    private enum QueuedEdit {
        ALONE, OTHER_CLICK, OWN_CLICK, REPLACED_CLICK, ORDINARY, RESTING, SETTLED,
        FOCUS_BEFORE_INPUT, FOCUS_BEFORE_COMMIT
    }

    private static void largeRows(AccessibilityNodeInfo parent, int count) {
        for (int i = 0; i < count; i++) {
            parent.children.add(new AccessibilityNodeInfo(42, 82 + i, "Row") {
                @Override public void writeToParcel(android.os.Parcel parcel, int flags) {
                    parcel.size = 500_000;
                }
            });
        }
    }

    /** A small read still fits while the editor waits for a larger second walk. */
    private void disconnectWhileWaiting(QueuedEdit work) throws Exception {
        A11yBudget budget = A11yBudget.SHARED;
        boolean resting = work == QueuedEdit.RESTING || work == QueuedEdit.SETTLED;
        boolean focus = work == QueuedEdit.FOCUS_BEFORE_INPUT || work == QueuedEdit.FOCUS_BEFORE_COMMIT;
        boolean competing = work == QueuedEdit.OTHER_CLICK || focus;
        if (resting) {
            name.onRead = () -> {
                if (SystemClock.now == 0) {
                    // A change during the walk can settle before the screen has rested.
                    schedule().changed(work == QueuedEdit.SETTLED ? 250 : 650);
                }
                SystemClock.now += 700;
            };
        }
        largeRows(name, 26);
        bridge.onWindows = () -> reads.add(name.text);
        try (A11yBudget.Read held = budget.new Read()) {
            A11ySession.stop = () -> {
                switch (++polls) {
                    case 1 -> {
                        if (focus) name.focused = false;
                        if (work == QueuedEdit.FOCUS_BEFORE_INPUT) A11yEditor.current().disconnected();
                    }
                    case 2 -> {
                        // The next walk needs 56 MB. A walker leaves 50 MB free
                        // and prevents reclaiming the 26 MB still in Android's cache.
                        try {
                            check(held.enter(0, bridge.cache, () -> false, () -> false, 0));
                        } catch (InterruptedException e) {
                            throw new AssertionError(e);
                        }
                        SystemClock.now += 100;
                        if (work == QueuedEdit.ORDINARY) {
                            schedule().request(100);
                        }
                        if (focus) {
                            act("focus", null);
                        } else {
                            A11yWatch.committing(A11yEditor.current(), 7).confirmed();
                        }
                    }
                    case 3 -> {
                        check(reads.size() == 1 && bridge.clears == 0 && schedule().actionPending());
                        if (resting || competing) {
                            otherClick(held, work);
                            // Keep the original deadline if work was already pending.
                            if (work == QueuedEdit.OTHER_CLICK) {
                                schedule().request(100);
                            }
                            return false;
                        }
                        if (work == QueuedEdit.REPLACED_CLICK) {
                            // This click needs fresh data, but cannot keep the edit's turn.
                            schedule().clicked(SystemClock.now, false);
                            bridge.onClear = A11yEditor.current()::disconnected;
                        } else {
                            A11yEditor.current().disconnected();
                            if (work == QueuedEdit.OWN_CLICK) {
                                click();
                            }
                        }
                        held.cached(); // The watch can now fit by clearing the cache.
                    }
                    case 4 -> {
                        if (resting) {
                            check(reads.size() == 1 && bridge.clears == 1);
                            check(!schedule().actionPending() && schedule().next() == 1_400);
                            SystemClock.now = 1_400;
                            return false;
                        }
                        if (competing) {
                            return false;
                        }
                        if (work == QueuedEdit.REPLACED_CLICK) {
                            check(reads.size() == 1 && bridge.clears == 1);
                            check(!schedule().actionPending() && schedule().next() == 100);
                            held.sending(false);
                            return false;
                        }
                        check(!schedule().actionPending());
                        check(schedule().next() == (work == QueuedEdit.OWN_CLICK ? 600 : Long.MAX_VALUE));
                        held.sending(false);
                        return true;
                    }
                    default -> { return true; }
                }
                return false;
            };
            watchField();
            check(polls == (resting || competing || work == QueuedEdit.REPLACED_CLICK ? 5 : 4));
            check(reads.size() == (work == QueuedEdit.ALONE ? 1 : 2));
            int clears = switch (work) {
                case ALONE -> 0;
                case RESTING, SETTLED, REPLACED_CLICK -> 2;
                default -> 1;
            };
            check(bridge.clears == clears);
        }
    }

    private void otherClick(A11yBudget.Read held, QueuedEdit work) {
        A11yBudget budget = A11yBudget.SHARED;
        A11ySchedule click = new A11ySchedule(0);
        try (A11yBudget.Read borrower = budget.new Read();
                A11yBudget.Read press = budget.new Read()) {
            check(borrower.enter(0, bridge.cache, () -> false, () -> false, 0));
            held.cached();
            held.sending(false);
            // Only the younger borrower now blocks the edit. While it is live, let it drain.
            click.clicked(SystemClock.now);
            check(!press.enter(0, bridge.cache, bridge::clearCache, click::takeClick, 0, click));
            switch (work) {
                case FOCUS_BEFORE_INPUT -> passwordWhileWaiting(press, click, 0x81);
                case FOCUS_BEFORE_COMMIT -> passwordWhileWaiting(press, click, 0x91);
                default -> A11yEditor.current().disconnected();
            }
            check(press.enter(0, bridge.cache, bridge::clearCache, click::takeClick, 0, click));
            check(press.admittedAction() && press.fresh() && !click.actionPending());
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
    }

    /** A password cancels the focus turn without releasing any memory or confirming an edit. */
    private void passwordWhileWaiting(A11yBudget.Read press, A11ySchedule click, int type)
            throws InterruptedException {
        A11yBudget budget = A11yBudget.SHARED;
        CountDownLatch started = new CountDownLatch(1);
        FutureTask<Boolean> waiting = new FutureTask<>(() -> {
            synchronized (budget) {
                started.countDown();
                return press.enter(30_000, bridge.cache, bridge::clearCache, click::takeClick, 0, click);
            }
        });
        Thread reader = new Thread(waiting, "click behind focus");
        reader.start();
        try {
            check(started.await(30, TimeUnit.SECONDS));
            // The click releases this monitor only once it starts waiting.
            synchronized (budget) {
                check(!waiting.isDone() && schedule().actionPending());
            }
            A11yEditor previous = A11yEditor.current();
            A11yEditor.start(7, type);
            A11yBridge.editorChanged(previous);
            check(!waiting.get(5, TimeUnit.SECONDS));
            check(!schedule().actionPending());
        } catch (java.util.concurrent.ExecutionException | java.util.concurrent.TimeoutException e) {
            throw new AssertionError("password did not wake the queued click", e);
        } finally {
            waiting.cancel(true);
            reader.join();
        }
    }

    /** Only the click still owns a turn after the first clear. */
    private static void clickDuringExpiredEdit() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        int[] clears = {0};
        try (A11yBudget.Read first = budget.new Read()) {
            try (A11yBudget.Read busy = budget.new Read()) {
                check(busy.enter(0) && !first.enter(0));
            }
            schedule.committed(() -> clears[0] == 0);
            try (A11yBudget.Read next = budget.new Read()) {
                check(next.enter(0, cache, () -> {
                    if (++clears[0] == 1) {
                        schedule.clicked(10);
                    }
                    return true;
                }, schedule::takeClick, 0, schedule));
                check(next.admittedAction() && next.reread() && next.fresh());
                check(clears[0] == 2 && !schedule.actionPending());
            }
            check(first.enter(0));
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** The edit was first in line. A new click must see changes made during its clear. */
    private static void expireDuringClear(boolean click) throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        int[] clears = {0};
        schedule.committed(() -> clears[0] == 0);
        try (A11yBudget.Read edit = budget.new Read(true)) {
            boolean entered = edit.enter(0, cache, () -> {
                if (++clears[0] == 1 && click) {
                    schedule.clicked(10);
                }
                return true;
            }, schedule::takeClick, 0, schedule);
            check(entered == click && edit.cancelled() == !click);
            check(edit.admittedAction() == click && !schedule.actionPending());
            check(clears[0] == (click ? 2 : 1) && !schedule.takeClick());
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** The keyboard keeps the same input across lock and unlock. */
    private void commitAcrossLock(boolean unlock) throws Exception {
        A11ySession.stop = () -> {
            switch (++polls) {
                case 1 -> { return false; }
                case 2 -> {
                    check(frames.toString(StandardCharsets.UTF_8).contains("Name"));
                    edit = A11yWatch.committing(A11yEditor.current(), 7);
                    check(edit != null && !schedule().actionPending());
                    GuestApplication.locked = true;
                    return false;
                }
                case 3 -> {
                    check(frames.toString(StandardCharsets.UTF_8).contains("\"event\":\"locked\""));
                    if (unlock) {
                        frames.reset();
                        GuestApplication.locked = false;
                        SystemClock.now = 100;
                        return false;
                    }
                }
                case 4 -> check(frames.toString(StandardCharsets.UTF_8).contains("Name"));
            }
            edit.confirmed();
            check(!schedule().actionPending());
            return true;
        };
        watchField();
        check(polls == (unlock ? 4 : 3));
    }

    private void lostAccessDuringClear(Action action, boolean lock) throws Exception {
        bridge.onClear = () -> {
            if (lock) {
                GuestApplication.locked = true;
            } else {
                A11ySession.active = "new";
            }
            bridge.onWindows = () -> {
                throw new AssertionError("read windows after " + (lock ? "lock" : "revocation"));
            };
        };
        A11ySession.stop = () -> {
            if (++polls == 2) {
                SystemClock.now = 100;
                if (action == Action.FOCUS) {
                    name.focused = false;
                    act("focus", null);
                } else {
                    A11yWatch.committing(A11yEditor.current(), 7).confirmed();
                }
                check(schedule().actionPending());
            }
            return polls > 2;
        };
        watchField();
        check(bridge.clears == 1);
    }

    /** An identical snapshot after restart sends no frame, but the watch still saw focus. */
    private void restartedEditor(boolean keepFocus) throws Exception {
        name.onRead = () -> reads.add(name.text);
        A11ySession.stop = () -> {
            switch (++polls) {
                case 2 -> {
                    int id = bridge.ids.of(new A11yNode.Key(42, 81));
                    check(frames.toString(StandardCharsets.UTF_8).contains("\"focus\":" + id));
                    frames.reset();
                    A11yEditor.start(7, 1).connected(7);
                    schedule().request(SystemClock.now = 100);
                }
                case 3 -> {
                    check(reads.size() == 2 && frames.size() == 0);
                    edit = A11yWatch.committing(A11yEditor.current(), 7);
                    check(edit != null && !schedule().actionPending());
                    name.focused = keepFocus;
                    schedule().request(SystemClock.now = 200);
                }
                case 4 -> {
                    check(reads.size() == 3);
                    check(keepFocus ? frames.size() == 0
                            : frames.toString(StandardCharsets.UTF_8).contains("\"focus\":null"));
                    edit.confirmed();
                    check(schedule().actionPending() == keepFocus);
                    return true;
                }
            }
            return false;
        };
        watchField();
        check(polls == 4);
    }

    private enum Overlap { REPLACE, REBIND, OTHER_DISPLAY }

    private void overlap(Overlap overlap) throws Exception {
        bridge.onServiceConnected();
        A11yEditor editor = A11yEditor.start(7, 1);
        editor.connected(7);
        JSONObject request = new JSONObject(Map.of("display", 7, "grant", "test"));
        A11ySession.stop = () -> {
            A11yWatch.Commit old = A11yWatch.committing(editor, 7);
            A11yWatch original = bridge.watches.iterator().next();
            if (overlap == Overlap.REBIND) {
                bridge.onServiceConnected();
            }
            boolean other = overlap == Overlap.OTHER_DISPLAY;
            A11ySession.stop = () -> {
                old.confirmed();
                for (A11yWatch watch : bridge.watches) {
                    check(watch.schedule.actionPending() == (other && watch.display == 7));
                }
                A11yWatch.Commit again = A11yWatch.committing(editor, 7);
                check(again != null);
                // A replacement must be able to claim its own first edit. A second
                // confirmation on the surviving watch shares the outstanding read.
                again.confirmed();
                int claims = 0;
                for (A11yWatch watch : bridge.watches) {
                    if (watch.schedule.actionPending()) {
                        check(watch.display == 7 && (watch == original) == other);
                        claims++;
                        check(watch.schedule.takeAction() != null);
                        check(!watch.schedule.actionPending());
                        check(watch.schedule.take(SystemClock.elapsedRealtime()) == A11ySchedule.Work.READ);
                        check(watch.schedule.next() == Long.MAX_VALUE);
                    }
                }
                check(claims == 1);
                polls++;
                return true;
            };
            try {
                JSONObject second = new JSONObject(Map.of("display", other ? 12 : 7, "grant", "test"));
                A11yWatch.stream(bridge, displays, second, null, new ByteArrayOutputStream());
            } catch (RequestException e) {
                throw new AssertionError(e);
            }
            return true;
        };
        try {
            A11yWatch.stream(bridge, displays, request, null, new ByteArrayOutputStream());
            check(polls == 1);
        } finally {
            editor.finish();
            bridge.onDestroy();
        }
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
                check(!schedule().actionPending());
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
                    check(schedule().actionPending());
                    SystemClock.now = 200;
                }
                case 4 -> {
                    check(bridge.clears == 2 && schedule().next() == 600);
                    check(!schedule().actionPending());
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

    /** A click can arrive either side of take(). Two clicked displays cannot keep passing first. */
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
        A11ySchedule other = new A11ySchedule(0);
        try (A11yBudget.Read first = budget.new Read();
                A11yBudget.Read last = budget.new Read()) {
            try (A11yBudget.Read next = budget.new Read()) {
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0));
                    check(!first.enter(0));
                    check(!next.enter(0, cache, () -> false, claim, 0, schedule));
                    if (!fresh) {
                        schedule.clicked(10);
                        schedule.clicked(20);
                    }
                    other.clicked(30);
                    check(!last.enter(0, cache, () -> false, other::takeClick, 0, other));
                }
                check(!last.enter(0, cache, () -> false, other::takeClick, 0, other));
                check(!first.enter(0) && schedule.actionPending());
                if (fresh) {
                    schedule.clicked(40); // One clear covers both clicks.
                }
                check(schedule.next() == (fresh ? 40 : 10));
                check(next.enter(0, cache, () -> ++clears[0] == 1, claim, 0, schedule));
                check(next.reread() && next.fresh() && clears[0] == 1);
                check(schedule.next() == (fresh ? 540 : 520));
                schedule.changed(300);
            }
            check(!last.enter(0, cache, () -> false, other::takeClick, 0, other));
            check(first.enter(0) && other.actionPending());
            // A long queue outlasted the click timer. The settled read must still run.
            schedule.finished(600, 0);
            check(schedule.take(700) == A11ySchedule.Work.REREAD);
            check(!schedule.actionPending() && schedule.next() == 800);
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** An action cancelled in the clear never displaced anyone. */
    private static void cancelledAction() throws Exception {
        A11yBudget budget = new A11yBudget(2 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        try (A11yBudget.Read first = budget.new Read(); A11yBudget.Read next = budget.new Read()) {
            try (A11yBudget.Read busy = budget.new Read()) {
                check(busy.enter(0) && !first.enter(0));
            }
            for (int i = 0; i < 15; i++) {
                schedule.clicked(i);
                try (A11yBudget.Read cancelled = budget.new Read()) {
                    check(!cancelled.enter(0, cache, () -> {
                        cancelled.cancel();
                        return true;
                    }, schedule::takeClick, 0, schedule));
                    check(!schedule.actionPending());
                }
            }
            schedule.clicked(20);
            check(next.enter(0, cache, () -> true, schedule::takeClick, 0, schedule));
        }
        check(budget.available() == A11yBudget.READ);
    }

    /** A full retry cannot displace a smaller read until the writer releases its frame. */
    private static void mixedSizes() throws Exception {
        A11yBudget budget = new A11yBudget(4 * A11yBudget.READ);
        A11yBudget.Cache cache = budget.new Cache();
        A11ySchedule schedule = new A11ySchedule(0);
        try (A11yBudget.Read large = budget.new Read(); A11yBudget.Read small = budget.new Read()) {
            try (A11yBudget.Read writer = budget.new Read()) {
                check(writer.enter(0) && writer.frame(1_000_000));
                writer.sending(true);
                try (A11yBudget.Read busy = budget.new Read()) {
                    check(busy.enter(0) && !small.enter(0));
                    schedule.clicked(10);
                    check(!large.enter(0, cache, () -> false, schedule::takeClick,
                            Long.MAX_VALUE, schedule));
                }
                check(small.enter(0) && schedule.actionPending());
                small.sending(false);
            }
            check(large.enter(0, cache, () -> true, schedule::takeClick, Long.MAX_VALUE, schedule));
        }
        check(budget.available() == 2 * A11yBudget.READ);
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
                    check(!read.enter(0, cache, () -> false, schedule::takeClick, 0, schedule));
                    for (int t = start; t < start + 100; t++) {
                        schedule.changed(t);
                    }
                }
                check(!schedule.actionPending());
                check(read.enter(0, cache, () -> false, schedule::takeClick, 0, schedule));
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
