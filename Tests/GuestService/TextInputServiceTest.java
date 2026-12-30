package org.local.emulatte.guest;

import android.os.Looper;
import android.os.SystemClock;
import android.system.Os;
import android.util.Log;
import android.view.KeyEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;

import org.json.JSONArray;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;

/** Change the editor or its owner between commitText and the app's answer. */
final class TextInputServiceTest {
    private enum Change {
        LOST_WITH_SUFFIX, SUFFIX_SWITCH, SUFFIX_WAITING, SUFFIX_LATE, SUFFIX_REPOSITION,
        SUFFIX_RESTART, PLAIN_SWITCH, DISCARDED_COMPOSITION, DIRECT_COMMIT,
        QUEUED, QUEUED_PASSWORD, BEFORE_SUBMIT, SAME_EDITOR, TAB, SETTLE, ACTION, KEY,
        AFTER_ACTION, REFUSED_ACTION, AFTER_KEY,
        NONE, DISPLAY, MOVED, CLOSED, NO_CARET, REFUSED, PASSWORD, CONNECTION, RESTART,
        FINISH, UNBIND, DETACH, REMOVE, TWO_FIELDS, EMBEDDED, WINDOW_MOVED,
        RESTART_SAME, RESTART_WINDOW_MOVED, RESTART_TWO_FIELDS,
        STALE_EDITOR, STOPPED_UPDATES, AFTER_SNAPSHOT, DURING_CLEAR, AFTER_CLEAR, DURING_WALK, BURST;

        boolean quietApp() {
            return switch (this) {
                case STALE_EDITOR, STOPPED_UPDATES, AFTER_SNAPSHOT, DURING_CLEAR, AFTER_CLEAR,
                        DURING_WALK, BURST -> true;
                default -> false;
            };
        }

        boolean endsInput() { return this == FINISH || this == UNBIND; }
        boolean restartFirst() {
            return this == RESTART_SAME || this == RESTART_WINDOW_MOVED || this == RESTART_TWO_FIELDS;
        }
        boolean rereadsFocus() {
            return restartFirst() || this == TWO_FIELDS || this == EMBEDDED || this == WINDOW_MOVED;
        }
    }

    private enum Refusal { NONE, COMMIT, RESTORE, INTERRUPT }

    private static final class Editor implements InputConnection {
        String text = "";
        String marked = "";
        boolean renew = true;
        boolean refuse;
        boolean batch;
        Refusal refusal = Refusal.NONE;
        int selection;
        int action;
        int keys;

        public boolean performEditorAction(int code) { action = code; return !refuse; }
        public boolean sendKeyEvent(KeyEvent key) { keys++; return true; }

        public boolean beginBatchEdit() { batch = true; return true; }
        public boolean endBatchEdit() { batch = false; return false; }
        public boolean commitText(CharSequence value, int cursor) {
            check(batch && cursor == 1);
            if (refuse || refusal == Refusal.COMMIT) return false;
            marked = "";
            text += value;
            return true;
        }
        public boolean setComposingText(CharSequence value, int cursor) {
            check(batch && cursor == 1);
            if (refusal == Refusal.RESTORE) return false;
            if (refusal == Refusal.INTERRUPT) throw new IllegalStateException(value.toString());
            marked = value.toString();
            return true;
        }
        public boolean deleteSurroundingText(int before, int after) {
            check(batch && after == 0 && marked.isEmpty());
            text = text.substring(0, text.length() - before);
            return true;
        }
        public boolean setSelection(int start, int end) {
            check(start == end && end <= text.length() + marked.length());
            selection = end;
            return true;
        }
        public boolean finishComposingText() {
            text += marked;
            marked = "";
            return true;
        }
        public int getCursorCapsMode(int modes) { return 0; }
        public boolean requestCursorUpdates(int mode) { return renew; }
    }

    private final TextInputService ime = new TextInputService();
    private final A11yBridge bridge = new A11yBridge();
    private final FakeMac.Pipe requests = new FakeMac.Pipe();
    private final FakeMac.Pipe events = new FakeMac.Pipe();
    private final Editor first = new Editor();
    private final Editor next = new Editor();
    private final AccessibilityNodeInfo city = new AccessibilityNodeInfo(42, 82, "City");
    private int polls;
    private int walks;
    private Runnable answer;

    private static void check(boolean condition) {
        if (!condition) throw new AssertionError();
    }

    private JSONObject event(String name) throws Exception {
        JSONObject frame = (JSONObject) new JSONTokener(Wire.readRequest(events)).nextValue();
        check(name.equals(frame.opt("event")));
        return frame;
    }

    private void start(Editor editor, boolean restart, boolean password) throws Exception {
        EditorInfo info = new EditorInfo();
        info.inputType = password ? 0x81 : 1; // Text password or plain text.
        info.initialSelStart = info.initialSelEnd = restart ? 1 : 0;
        ime.connection = editor;
        ime.onStartInput(info, restart);
        Looper.drain();
        JSONObject frame = event("editor");
        check(frame.opt("display").equals(7L) && frame.opt("restart").equals(restart));
        check(frame.opt("password").equals(password));
    }

    private Runnable read(int seq, Map<String, ?> fields) throws Exception {
        JSONObject frame = new JSONObject(fields).put("v", 1).put("seq", seq);
        Wire.writeReply(requests.output, frame.toString());
        return Looper.take();
    }

    // Lose the editor with the composition awaiting confirmation and its suffix still queued.
    private void loseWord() throws Exception {
        String tail = "e\u0301👩🏽‍💻";
        String word = "猫" + tail;
        commit(1, word);
        read(2, Map.of("op", "compose", "text", "猫", "replace", word.length())).run();
        check(first.marked.equals("猫"));
        first.finishComposingText();
        start(first, true, false);
        read(3, Map.of("op", "finish", "suffix", true)).run();
        read(4, Map.of("op", "commit", "text", tail)).run();
        ime.onFinishInput();
        Looper.drain();
        event("idle");
        for (long i = 1; i <= 4; i++) check(event("applied").opt("seq").equals(i));
        confirm(); // The old editor's reply can no longer acknowledge anything.
        start(next, false, false);
        Looper.take().run();
        Looper.drain();
        sendAndConfirm(5, Map.of("op", "commit", "text", "新"));
        check(first.text.equals("猫") && next.text.equals("新"));
    }

    private void sendAndConfirm(int seq, Map<String, ?> fields) throws Exception {
        read(seq, fields).run();
        Looper.take().run();
        Looper.drain();
        check(event("applied").opt("seq").equals((long) seq));
    }

    private void discardedComposition() throws Exception {
        ime.onFinishInput();
        Looper.drain();
        event("idle");
        // The raw key allows a focus change, but the composition has already been dropped.
        read(1, Map.of("op", "compose", "text", "猫", "keys", new JSONArray().put(15))).run();
        check(event("applied").opt("seq").equals(1L));
        start(next, false, false);
        Looper.take().run();
        Looper.drain();
        sendAndConfirm(2, Map.of("op", "finish", "suffix", true));
        sendAndConfirm(3, Map.of("op", "commit", "text", "tail"));
        sendAndConfirm(4, Map.of("op", "commit", "text", "new"));
        check(next.text.equals("new"));
    }

    private void directCommit() throws Exception {
        sendAndConfirm(1, Map.of("op", "compose", "text", "ねこ"));
        first.finishComposingText();
        ime.onFinishInput();
        start(next, false, false);
        Looper.take().run();
        Looper.drain();
        sendAndConfirm(2, Map.of("op", "commit", "text", "猫"));
        sendAndConfirm(3, Map.of("op", "commit", "text", "新"));
        check(first.text.equals("ねこ") && next.text.equals("新"));
    }

    // The Mac sends the end of a reopened word separately from the finish.
    private void splitWord(Change change) throws Exception {
        String mark = "猫";
        String tail = "e\u0301👩🏽‍💻";
        boolean restart = change == Change.SUFFIX_RESTART;
        boolean suffix = change != Change.PLAIN_SWITCH;
        String word = suffix ? mark + tail : mark;
        sendAndConfirm(1, Map.of("op", "commit", "text", word));
        sendAndConfirm(2, Map.of("op", "compose", "replace", word.length(), "text", mark));
        check(first.text.isEmpty() && first.marked.equals(mark));
        Map<String, ?> finish = Map.of("op", "finish", "suffix", suffix);
        boolean reposition = change == Change.SUFFIX_REPOSITION;
        boolean late = change == Change.SUFFIX_LATE || reposition;
        Runnable waiting = change == Change.SUFFIX_WAITING ? read(3, finish) : null;
        if (!late && waiting == null) sendAndConfirm(3, finish);
        if (!restart) {
            first.finishComposingText(); // Android does this on leaving the field.
            ime.onFinishInput();
        }
        start(restart ? first : next, restart, false);
        Runnable probe = Looper.take();
        if (waiting != null) waiting.run();
        int seq = 3;
        if (reposition) read(seq++, Map.of("op", "compose", "text", mark)).run();
        if (late) read(seq, finish).run();
        read(++seq, Map.of("op", "commit", "text", tail)).run();
        read(++seq, Map.of("op", "commit", "text", "新")).run();
        probe.run();
        Looper.drain();
        Looper.take().run();
        Looper.drain();
        long from = late || waiting != null ? 3 : 4;
        for (long i = from; i <= seq; i++) check(event("applied").opt("seq").equals(i));
        if (restart) {
            check(first.text.equals(word + "新"));
        } else {
            check(first.text.equals(mark) && next.text.equals(suffix ? "新" : tail + "新"));
        }
    }

    // Hold a restart probe while Android moves input without sending idle to the Mac.
    private void queued(Change change) throws Exception {
        start(first, true, change == Change.QUEUED_PASSWORD);
        Runnable probe = Looper.take();
        boolean tab = change == Change.TAB;
        boolean settle = change == Change.SETTLE;
        boolean restart = change == Change.SAME_EDITOR;
        int seq = 0;
        if (tab) {
            ime.onKeyDown(61, new KeyEvent(0, 0, KeyEvent.ACTION_DOWN, 61, 0, 0, 1, 15, 0, 0));
            read(++seq, Map.of("op", "commit", "text", "tab-",
                    "keys", new JSONArray().put(15))).run();
        } else if (settle) {
            read(++seq, Map.of("op", "finish", "settle", true)).run();
        } else if (change == Change.ACTION) {
            read(++seq, Map.of("op", "action", "id", 5)).run();
        } else if (change == Change.KEY) {
            read(++seq, Map.of("op", "key", "code", 66)).run();
        }
        Runnable submit = read(++seq, Map.of("op", "commit", "text", "old"));
        if (change != Change.BEFORE_SUBMIT) submit.run();
        if (!restart) ime.onFinishInput();
        start(next, restart, false);
        if (change == Change.BEFORE_SUBMIT) submit.run();
        read(++seq, Map.of("op", "commit", "text", "new")).run();
        probe.run();
        Looper.drain();
        int probes = tab || settle ? TextInputOrder.SETTLES : 1;
        for (int i = 0; i < probes; i++) {
            check(first.text.isEmpty() && next.text.isEmpty());
            Looper.take().run();
            Looper.drain();
        }
        Looper.take().run(); // One confirmation covers the whole queue, including dropped edits.
        Looper.drain();
        for (long i = 1; i <= seq; i++) check(event("applied").opt("seq").equals(i));
        String kept = switch (change) {
            case TAB -> "tab-old";
            case SAME_EDITOR, SETTLE -> "old";
            default -> "";
        };
        check(next.action == 0 && next.keys == 0);
        check(first.text.isEmpty() && next.text.equals(kept + "new"));
    }

    // An action or virtual key can move focus only after it reaches the editor.
    private void afterCommand(Change change) throws Exception {
        boolean key = change == Change.AFTER_KEY;
        first.refuse = change == Change.REFUSED_ACTION;
        read(1, key ? Map.of("op", "key", "code", 66)
                : Map.of("op", "action", "id", 5)).run();
        check(key ? first.keys == 2 : first.action == 5);
        Runnable answer = Looper.take();
        Runnable submit = read(2, Map.of("op", "commit", "text", "old"));
        ime.onFinishInput();
        start(next, false, false);
        submit.run();
        read(3, Map.of("op", "commit", "text", "new")).run();
        answer.run();
        Looper.drain();
        check(event("applied").opt("seq").equals(1L));
        Looper.take().run();
        Looper.drain();
        Looper.take().run();
        Looper.drain();
        check(event("applied").opt("seq").equals(2L));
        check(event("applied").opt("seq").equals(3L));
        check(first.text.isEmpty() && next.text.equals(first.refuse ? "new" : "oldnew"));
    }

    private void commit(int seq, String text) throws Exception {
        read(seq, Map.of("op", "commit", "text", text)).run();
        answer = Looper.take(); // The editor has replied. The IME has yet to hear it.
    }

    private void confirm() {
        answer.run();
        Looper.drain();
    }

    private void type(int seq, String text, boolean stale) {
        try {
            commit(seq, text);
            if (stale) start(next, false, false);
            confirm();
            check(event("applied").opt("seq").equals((long) seq));
            if (stale) {
                Looper.take().run(); // The replacement's initial probe.
                Looper.drain();
            }
        } catch (Exception e) {
            throw new AssertionError(e);
        }
    }

    private boolean poll(Change change, AccessibilityNodeInfo form, AccessibilityNodeInfo name) throws Exception {
        if (++polls == 1) return false; // Observe one focused field first.
        A11ySchedule schedule = bridge.watches.iterator().next().schedule;
        if (change.quietApp()) {
            check(polls <= 4);
            if (polls == 2) {
                // The app sends no events. Its cached field changes only on a fresh read.
                bridge.onClear = () -> {
                    name.text = first.text;
                    if (bridge.clears != 1) return;
                    if (change == Change.DURING_CLEAR) type(12, "猫", false);
                    if (change == Change.AFTER_CLEAR) {
                        // Access is checked after the cache clear but before the first node.
                        GuestApplication.onCheck = () -> {
                            GuestApplication.onCheck = () -> {};
                            type(12, "猫", false);
                        };
                    }
                };
                type(11, "é", false);
                if (change == Change.DURING_WALK) {
                    // City follows Name, so the walk already copied the first value.
                    city.onRead = () -> {
                        if (walks == 2) type(12, "猫", false);
                    };
                }
            } else if (polls == 3) {
                check(walks == 2 && name.text.equals("é"));
                if (change == Change.STOPPED_UPDATES) first.renew = false;
                if (change != Change.DURING_WALK && change != Change.AFTER_CLEAR
                        && change != Change.DURING_CLEAR) {
                    type(12, "猫", change == Change.STALE_EDITOR);
                }
                check(first.text.equals("é猫"));
                if (change == Change.BURST) type(13, "!", false);
            }
            long due = schedule.next();
            if (due == Long.MAX_VALUE) return true;
            SystemClock.asleep += Math.max(0, due - SystemClock.elapsedRealtime());
            return false;
        }
        if (polls == 2) {
            // A late refusal must disconnect only the editor that refused.
            first.renew = change != Change.CLOSED && change != Change.RESTART;
            first.refuse = change == Change.REFUSED;
            if (change == Change.DISPLAY) ime.display = ime.displays.getDisplay(12);
            if (change.restartFirst()) {
                // Commit before the watch has seen the replacement.
                start(next, true, false);
                Looper.take().run(); // The replacement's initial probe.
                Looper.drain();
            }
            commit(11, "é");
            if (change.restartFirst()) check(first.text.isEmpty() && next.text.equals("é"));
            else check(first.text.equals(change == Change.DISPLAY || first.refuse ? "" : "é"));
            check(!first.batch && !next.batch && !schedule.actionPending());
            switch (change) {
                case MOVED -> ime.display = ime.displays.getDisplay(12);
                case CONNECTION -> ime.connection = next;
                case RESTART -> start(next, true, false);
                case FINISH, UNBIND -> {
                    if (change == Change.FINISH) ime.onFinishInput();
                    else ime.onUnbindInput();
                    check(A11yEditor.current().input(7) == null);
                    Looper.drain();
                    event("idle");
                    check(event("applied").opt("seq").equals(11L));
                    start(next, false, false);
                }
                case DETACH -> {
                    requests.output.close();
                    Looper.take().run();
                }
                case REMOVE -> ime.displays.listener.onDisplayRemoved(7);
                case TWO_FIELDS, RESTART_TWO_FIELDS -> city.focused = true;
                case EMBEDDED -> name.window = 44;
                case WINDOW_MOVED, RESTART_WINDOW_MOVED ->
                        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 8, form)));
                case NONE, DISPLAY, CLOSED, NO_CARET, REFUSED, PASSWORD, RESTART_SAME -> {}
            }
            if (change.rereadsFocus()) {
                schedule.request(SystemClock.asleep = A11ySchedule.INTERVAL_MS);
                return false;
            }
        }
        check(walks == (change.rereadsFocus() ? 2 : 1));
        confirm();
        boolean noInput = change == Change.CLOSED || change == Change.PASSWORD;
        check((A11yEditor.current().input(7) == null) == noInput);
        check(schedule.actionPending() == (change == Change.NONE || change == Change.RESTART_SAME));
        if (change == Change.REMOVE) {
            check(events.read() == -1); // The session closed instead of writing to a lost display.
        } else if (!change.endsInput() && change != Change.DETACH) {
            check(event("applied").opt("seq").equals(11L));
        }
        if (change == Change.RESTART || change.endsInput()) {
            Looper.take().run(); // The replacement's initial probe.
            Looper.drain();
            commit(12, "猫");
            check(next.text.equals("猫") && first.text.equals("é") && !schedule.actionPending());
            confirm();
            check(event("applied").opt("seq").equals(12L) && schedule.actionPending());
        }
        return true;
    }

    private void run(Change change) throws Exception {
        SystemClock.asleep = 0;
        ime.display = ime.displays.getDisplay(7);
        ime.onCreate();
        bridge.onServiceConnected();
        AccessibilityNodeInfo form = new AccessibilityNodeInfo(42, 80, "Form");
        form.onRead = () -> walks++;
        // Password marks survive bridge restarts. Give the password its own view.
        boolean password = change == Change.PASSWORD || change == Change.QUEUED_PASSWORD;
        AccessibilityNodeInfo name = new AccessibilityNodeInfo(42, password ? 83 : 81, "Name");
        name.focused = name.editable = city.editable = true;
        if (change == Change.EMBEDDED) {
            name.parent = form.id;
            name.window = 43;
        }
        form.children.addAll(List.of(name, city));
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, form)));
        GuestAccess window = GuestAccess.read(GuestAccess.WINDOW_PORT,
                new ByteArrayInputStream(new byte[] {3}));
        try (Displays lease = new Displays(ime).forAccess(window);
                FakeMac.Input input = new FakeMac.Input(requests)) {
            // Keep the Mac attached during removal to exercise the session's own lease checks.
            lease.monitor(Runnable::run, () -> {});
            Os.onShutdown = events::end;
            FutureTask<Void> session = new FutureTask<>(() -> {
                TextInputSession.attach(ime, lease, new JSONObject(Map.of("port", 3)),
                        input, events.output);
                return null;
            });
            new Thread(session).start();
            try {
                Looper.take().run(); // Attach the window.
                event("ready");
                event("idle");
                // A field that never supported cursor updates cannot positively confirm a commit.
                first.renew = change != Change.NO_CARET;
                start(first, false, password);
                Looper.take().run(); // The initial probe.
                Looper.drain();
                switch (change) {
                    case DISCARDED_COMPOSITION -> {
                        discardedComposition();
                        return;
                    }
                    case DIRECT_COMMIT -> {
                        directCommit();
                        return;
                    }
                    case LOST_WITH_SUFFIX -> {
                        loseWord();
                        return;
                    }
                    case SUFFIX_SWITCH, SUFFIX_WAITING, SUFFIX_LATE, SUFFIX_REPOSITION,
                            SUFFIX_RESTART, PLAIN_SWITCH -> {
                        splitWord(change);
                        return;
                    }
                    case QUEUED, QUEUED_PASSWORD, BEFORE_SUBMIT, SAME_EDITOR,
                            TAB, SETTLE, ACTION, KEY -> {
                        queued(change);
                        return;
                    }
                    case AFTER_ACTION, REFUSED_ACTION, AFTER_KEY -> {
                        afterCommand(change);
                        return;
                    }
                    default -> {}
                }
                A11ySession.stop = () -> {
                    try {
                        return poll(change, form, name);
                    } catch (Exception e) {
                        throw new AssertionError(change.name(), e);
                    }
                };
                ByteArrayOutputStream frames = new ByteArrayOutputStream();
                A11yWatch.stream(bridge, new Displays(bridge),
                        new JSONObject(Map.of("display", 7, "grant", "test")), null, frames);
                String wire = frames.toString(StandardCharsets.UTF_8);
                if (change.quietApp()) {
                    boolean fresh = change != Change.STALE_EDITOR && change != Change.STOPPED_UPDATES;
                    check(wire.contains("\"value\":\"é\""));
                    check(wire.contains("\"value\":\"é猫\"") == (fresh && change != Change.BURST));
                    check(wire.contains("\"value\":\"é猫!\"") == (change == Change.BURST));
                    check(walks == (fresh ? 3 : 2));
                    check(bridge.clears == (fresh ? 2 : 1));
                } else {
                    check(polls == (change.rereadsFocus() ? 3 : 2));
                }
                check(wire.contains("snapshot") && wire.contains("Name") == !password);
                check(wire.contains("\"password\":true") == password);
            } finally {
                requests.output.close();
                session.get(5, TimeUnit.SECONDS);
                if (change != Change.DETACH) Looper.take().run();
            }
        } finally {
            GuestApplication.onCheck = () -> {};
            Os.onShutdown = null;
            ime.onDestroy();
            Looper.drain();
            bridge.onDestroy();
        }
    }

    private enum Finish { NONE, PLAIN, AFTER_KEY, SETTLE, BEFORE_CLOSE, LATE, THEN_TYPE, ORDINARY }

    private void typeAndClose(String mark, String commit) throws Exception {
        typeAndClose(mark, Finish.NONE, commit);
    }

    private void typeAndClose(String mark, Finish finish, String commit, String... updates)
            throws Exception {
        FakeMac.Pipe keys = new FakeMac.Pipe();
        int seq = 0;
        if (finish == Finish.LATE) {
            // Reopen the word with its caret inside. Unmark repeats it with the caret at the end.
            String word = mark + commit;
            Wire.writeReply(keys.output, new JSONObject(Map.of("v", 1, "op", "commit",
                    "seq", ++seq, "text", word)).toString());
            Wire.writeReply(keys.output, new JSONObject(Map.of("v", 1, "op", "compose",
                    "seq", ++seq, "text", mark, "replace", word.length(),
                    "selection", new JSONArray().put(1).put(1))).toString());
        }
        if (mark != null) {
            Wire.writeReply(keys.output, new JSONObject(Map.of("v", 1, "op", "compose",
                    "seq", ++seq, "text", mark)).toString());
        }
        for (String update : updates) {
            Wire.writeReply(keys.output, new JSONObject(Map.of("v", 1, "op", "compose",
                    "seq", ++seq, "text", update)).toString());
        }
        if (finish != Finish.NONE) {
            JSONObject end = new JSONObject(Map.of("v", 1, "op", "finish", "seq", ++seq));
            if (finish == Finish.AFTER_KEY) end.put("keys", new JSONArray().put(30));
            if (finish == Finish.SETTLE) end.put("settle", true);
            if (finish == Finish.ORDINARY) end.put("suffix", false);
            if (finish == Finish.THEN_TYPE || finish == Finish.LATE) end.put("suffix", true);
            Wire.writeReply(keys.output, end.toString());
        }
        if (commit != null) {
            Wire.writeReply(keys.output, new JSONObject(Map.of("v", 1, "op", "commit",
                    "seq", ++seq, "text", commit)).toString());
        }
        if (finish == Finish.THEN_TYPE) {
            Wire.writeReply(keys.output, new JSONObject(Map.of("v", 1, "op", "commit",
                    "seq", ++seq, "text", "!")).toString());
        }
        keys.end();
        try (FakeMac.Input input = new FakeMac.Input(keys)) {
            TextInputSession.attach(ime, new Displays(ime), new JSONObject(Map.of("port", 0)),
                    input, new ByteArrayOutputStream());
        }
    }

    private void reopen(String commit) throws Exception {
        // The primary display keeps its editor when the Mac window closes.
        ime.display = ime.displays.getDisplay(0);
        ime.onCreate();
        try {
            EditorInfo info = new EditorInfo();
            info.inputType = 1;
            ime.connection = first;
            ime.onStartInput(info, false);
            String mark = "e\u0301🇯🇵";
            typeAndClose(mark, commit);
            Looper.drain();
            check(first.text.isEmpty() && first.marked.isEmpty());
            String emoji = "👩🏽‍💻";
            typeAndClose(null, emoji);
            Looper.drain();
            Looper.take().run(); // The initial probe lets both windows' edits through.
            Looper.drain();
            Looper.take().run(); // The editor confirms them together.
            Looper.drain();
            check(first.text.equals((commit == null ? mark : commit) + emoji));
        } finally {
            ime.onDestroy();
            Looper.drain();
        }
    }

    private void overlap(boolean composing, Finish finish, String replacement) throws Exception {
        overlap(composing, finish, replacement, Refusal.NONE);
    }

    private void overlap(boolean composing, Finish finish, String replacement, Refusal refusal)
            throws Exception {
        ime.display = ime.displays.getDisplay(0);
        ime.onCreate();
        try {
            EditorInfo info = new EditorInfo();
            info.inputType = 1;
            ime.connection = first;
            ime.onStartInput(info, false);
            Runnable probe = Looper.take();
            // Post from a worker so the two sockets' messages can interleave.
            FutureTask<Void> windows = new FutureTask<>(() -> {
                typeAndClose("draft", finish, replacement);
                if (composing) typeAndClose("ねこ", Finish.NONE, null, "猫");
                else typeAndClose(null, "猫");
                return null;
            });
            new Thread(windows).start();
            windows.get(5, TimeUnit.SECONDS);
            Looper.take().run(); // Attach the first window.
            if (finish == Finish.LATE) Looper.take().run(); // Type the original word.
            Looper.take().run(); // Compose the draft.
            Runnable reposition = finish == Finish.LATE ? Looper.take() : null;
            Runnable unmark = finish != Finish.NONE ? Looper.take() : null;
            Runnable commit = replacement == null ? null : Looper.take();
            Runnable more = finish == Finish.THEN_TYPE ? Looper.take() : null;
            Runnable close = Looper.take();
            Looper.take().run(); // Attach the second window.
            Looper.take().run(); // Type before the first window finishes.
            if (composing) Looper.take().run(); // Replace the first mark with a candidate.
            Runnable closeSecond = Looper.take();
            if (finish == Finish.LATE) {
                // The second window has already typed when the first socket sends FINISH.
                probe.run();
                Looper.drain();
                check(first.selection == "draft".length());
                first.refusal = refusal;
                reposition.run();
            }
            if (unmark != null) unmark.run();
            if (refusal == Refusal.INTERRUPT) {
                Log.expected = true;
                try {
                    commit.run();
                    check(Log.warnings.equals(List.of("text input failed: IllegalStateException")));
                } finally {
                    Log.expected = false;
                    Log.warnings.clear();
                }
            } else if (commit != null) {
                commit.run();
            }
            if (more != null) more.run();
            if (finish != Finish.BEFORE_CLOSE) close.run();
            if (finish == Finish.LATE) Looper.take().run(); // Confirm the earlier edits.
            else probe.run();
            Looper.drain();
            if (finish == Finish.BEFORE_CLOSE) close.run();
            boolean lost = refusal == Refusal.RESTORE || refusal == Refusal.INTERRUPT;
            check(!first.batch && first.marked.equals(composing && !lost ? "猫" : ""));
            boolean waits = finish == Finish.SETTLE || finish == Finish.AFTER_KEY;
            String before = composing ? "draft" : "draft猫";
            if (finish == Finish.AFTER_KEY) {
                check(first.text.equals(before)); // The suffix must still wait.
                ime.onKeyDown(29, new KeyEvent(0, 0, KeyEvent.ACTION_DOWN, 29, 0,
                        0, 1, 30, 0, 0));
                Looper.drain();
            }
            if (!waits || !composing) closeSecond.run();
            if (waits) {
                // A raw key starts its wait after the confirmation already in flight.
                int replies = TextInputOrder.SETTLES + (finish == Finish.AFTER_KEY ? 1 : 0);
                for (int i = 0; i < replies; i++) {
                    check(first.text.equals(before));
                    Looper.take().run();
                    Looper.drain();
                }
            }
            Looper.take().run(); // The editor confirms the edits.
            Looper.drain();
            if (waits && composing) {
                check(first.marked.equals("猫"));
                closeSecond.run();
            }
            String kept = (finish == Finish.NONE ? "" : "draft")
                    + (replacement == null ? "" : replacement);
            boolean typedFirst = (waits || finish == Finish.LATE) && !composing;
            String expected = typedFirst ? "draft猫ing" : kept + "猫";
            if (finish == Finish.ORDINARY) expected = "draft猫!";
            if (refusal == Refusal.COMMIT) expected = "draft猫";
            if (lost) expected = "drafting";
            check(first.text.equals(expected + (more == null ? "" : "!")) && first.marked.isEmpty());
        } finally {
            ime.onDestroy();
            Looper.drain();
        }
    }

    public static void main(String[] args) throws Exception {
        for (boolean composing : new boolean[] {false, true}) {
            new TextInputServiceTest().overlap(composing, Finish.NONE, "");
            new TextInputServiceTest().overlap(composing, Finish.NONE, "é");
            new TextInputServiceTest().overlap(composing, Finish.PLAIN, null);
            // Unmarking in the middle of a word sends finish, then restores its suffix.
            new TextInputServiceTest().overlap(composing, Finish.PLAIN, "ing");
            new TextInputServiceTest().overlap(composing, Finish.BEFORE_CLOSE, "ing");
            new TextInputServiceTest().overlap(composing, Finish.LATE, "ing");
            new TextInputServiceTest().overlap(composing, Finish.AFTER_KEY, "ing");
            new TextInputServiceTest().overlap(composing, Finish.SETTLE, "ing");
        }
        // A later commit is ordinary typing. It must stay after the second window's commit.
        new TextInputServiceTest().overlap(false, Finish.THEN_TYPE, "ing");
        new TextInputServiceTest().overlap(false, Finish.ORDINARY, "!");
        for (Refusal refusal : List.of(Refusal.COMMIT, Refusal.RESTORE, Refusal.INTERRUPT)) {
            new TextInputServiceTest().overlap(true, Finish.LATE, "ing", refusal);
        }
        new TextInputServiceTest().reopen("é");
        new TextInputServiceTest().reopen("");
        new TextInputServiceTest().reopen(null);
        for (Change change : Change.values()) {
            try {
                new TextInputServiceTest().run(change);
            } catch (AssertionError e) {
                throw new AssertionError(change.name(), e);
            }
        }
        System.out.println("pass: Mac commits, editor replies and window ownership");
    }
}
