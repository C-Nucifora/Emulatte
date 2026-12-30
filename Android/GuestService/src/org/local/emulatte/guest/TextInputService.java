package org.local.emulatte.guest;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.graphics.Rect;
import android.graphics.RectF;
import android.inputmethodservice.InputMethodService;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.InputType;
import android.text.SpannableString;
import android.text.Spanned;
import android.text.style.BackgroundColorSpan;
import android.text.style.UnderlineSpan;
import android.util.Log;
import android.view.Display;
import android.view.DisplayAddress;
import android.view.InputDevice;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.WindowManager;
import android.view.inputmethod.CursorAnchorInfo;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputBinding;
import android.view.inputmethod.InputConnection;

import org.json.JSONArray;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Emulatte Keyboard, the input method. It has no keyboard to show. It types what the Mac sends
 * over a {@link TextInputSession} and tells the Mac which editor has input and where its caret
 * is. It never reads an editor's text.
 *
 * Android creates one instance at a time, on the display of the editor that has input.
 * The socket reader can check {@link #focus()}. Calls that wait for the editor's answer run on
 * a worker so a busy app cannot hold up the main thread. Everything else runs on the main thread.
 */
public final class TextInputService extends InputMethodService {
    private static final String TAG = "EmulatteGuestService";
    private static final int NONE = -1;
    /** Behind the part of the composing text that the Mac's input method has selected. */
    private static final int SELECTED_CLAUSE_COLOR = 0x553B82F6;

    private static final ArrayList<TextInputSession> sSessions = new ArrayList<>();
    private static TextInputService sService;
    /** A restart can replace the connection without changing the focused editor. */
    private static volatile Object sFocus = new Object();
    /** Whether the lock screen is showing and wants a password, PIN or pattern. */
    private static boolean sLockScreenAsks;
    private static BroadcastReceiver sLockScreen;

    /** A null target follows a raw key or a request to wait for focus to settle. */
    private record Pending(TextInputSession session, TextInputSession.Operation operation,
            long since, TextInputSession.Target target, A11yWatch.Commit commit) {}

    /** An inconclusive probe lets typing proceed but cannot confirm an accessibility refresh. */
    private enum Confirmation { OPEN, CLOSED, UNKNOWN }

    /**
     * An editor's connection, and what the thread that waits on it knows about it. Only that
     * thread calls the two methods.
     */
    private static final class EditorLink {
        final InputConnection connection;
        /** The editor took the request for caret updates, so a later refusal means it is closed. */
        private boolean mMonitors;

        EditorLink(InputConnection connection) {
            this.connection = connection;
        }

        /**
         * Not every editor can report its caret. The Mac then places its panels by the last
         * click. The form that also takes a filter would ask for less, but an editor that only
         * implements this one refuses it. Android answers only if the editor is on the input
         * method's display. The call waits for the app, for up to two seconds.
         */
        void watchCaret() {
            try {
                mMonitors = connection.requestCursorUpdates(InputConnection.CURSOR_UPDATE_IMMEDIATE
                        | InputConnection.CURSOR_UPDATE_MONITOR);
            } catch (RuntimeException e) {
                mMonitors = false;
            }
        }

        /**
         * The first call orders earlier edits but returns zero even for a closed connection.
         * Only a renewed caret subscription gives us a positive answer from the editor.
         */
        Confirmation confirm() {
            try {
                connection.getCursorCapsMode(0);
                if (!mMonitors) {
                    return Confirmation.UNKNOWN;
                }
                return connection.requestCursorUpdates(InputConnection.CURSOR_UPDATE_MONITOR)
                        ? Confirmation.OPEN : Confirmation.CLOSED;
            } catch (RuntimeException e) {
                return Confirmation.UNKNOWN;
            }
        }
    }

    // Operations wait here until the raw keys the Mac sent before them have passed.
    // See TextInputOrder. All of it belongs to the main thread.
    private static final Handler sMain = new Handler(Looper.getMainLooper());
    private static final TextInputOrder sOrder = new TextInputOrder();
    private static final ArrayDeque<Pending> sPending = new ArrayDeque<>();
    /** Operations that went to the editor and that the app has yet to confirm. */
    private static final ArrayDeque<Pending> sUnconfirmed = new ArrayDeque<>();
    private static final Runnable sPump = TextInputService::pump;
    private static final Runnable sTimer = TextInputService::pump;
    private static final Runnable sBusy = TextInputService::reportBusy;
    /** Goes up when the queue is emptied. A confirm from before that is ignored. */
    private static int sRound;
    private static final ExecutorService sConfirms = Executors.newSingleThreadExecutor(work -> {
        Thread thread = new Thread(work, "text-input-confirm");
        thread.setDaemon(true);
        return thread;
    });

    private final Handler mMain = new Handler(Looper.getMainLooper());
    private final Runnable mSendIdle = this::sendIdle;
    private final TextInputTracker mTracker = new TextInputTracker();
    /** The port of the display whose editor has input, or NONE. */
    private int mPort = NONE;
    private int mEditorDisplay = Display.INVALID_DISPLAY;
    /** A port whose sessions have yet to hear that its editor lost input, or NONE. */
    private int mIdlePort = NONE;
    /** The port of a screen lock password field, which takes raw keys only, or NONE. */
    private int mCredentialPort = NONE;
    private int mReportedCredentialPort = NONE;
    private final Runnable mSendCredential = this::sendCredential;
    /** What a session that attaches now needs to hear about the editor and its caret. */
    private String mEditor;
    private String mCaret;
    private A11yEditor mAccessibilityEditor;
    /** The session whose composing text the editor holds, or null. */
    private TextInputSession mComposer;
    /** The editor's connection, or null while no editor has input. */
    private EditorLink mLink;

    /**
     * The editor under the lock screen can start input before Android counts as unlocked. It
     * does not start again afterwards, so look at it once more.
     */
    private final BroadcastReceiver mUnlocked = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            if (mPort != NONE || !getCurrentInputStarted()) {
                return;
            }
            try {
                enter(getCurrentInputEditorInfo(), false);
            } catch (RuntimeException e) {
                Log.w(TAG, "text input could not start: " + e.getClass().getSimpleName());
            }
        }
    };

    static void attached(Context context, TextInputSession session) {
        if (!session.active()) {
            return;
        }
        sSessions.add(session);
        watchLockScreen(context.getApplicationContext());
        TextInputService service = sService;
        if (service == null || service.mPort != session.port()
                || !session.accepts(service.mEditorDisplay)) {
            session.send(idle(session.port()));
            return;
        }
        session.send(service.mEditor);
        if (service.mCaret != null) {
            session.send(service.mCaret);
        }
    }

    /** What a session hears while no editor on its port takes text from the Mac. */
    private static String idle(int port) {
        TextInputService service = sService;
        boolean password = TextInputRules.takesRawPassword(port,
                service == null ? NONE : service.mCredentialPort, sLockScreenAsks);
        return password ? TextInputSession.frame("idle", "password", true)
                : TextInputSession.frame("idle");
    }

    /**
     * The lock screen appears without a word to the input method where it has only a PIN pad.
     * The Mac learns that a password is asked for and nothing else about the lock screen.
     */
    private static void watchLockScreen(Context context) {
        if (sLockScreen == null) {
            sLockScreen = new BroadcastReceiver() {
                @Override
                public void onReceive(Context unused, Intent intent) {
                    lockScreenChanged(context);
                }
            };
            IntentFilter transitions = new IntentFilter(Intent.ACTION_SCREEN_OFF);
            transitions.addAction(Intent.ACTION_SCREEN_ON);
            transitions.addAction(Intent.ACTION_USER_PRESENT);
            context.registerReceiver(sLockScreen, transitions, Context.RECEIVER_NOT_EXPORTED);
        }
        lockScreenChanged(context);
    }

    private static void lockScreenChanged(Context context) {
        boolean asks = GuestApplication.lockScreenAsksForCredential(context);
        if (asks == sLockScreenAsks) {
            return;
        }
        sLockScreenAsks = asks;
        TextInputService service = sService;
        if (service == null || service.mPort != TextInputRules.LOCK_SCREEN_PORT) {
            send(TextInputRules.LOCK_SCREEN_PORT, idle(TextInputRules.LOCK_SCREEN_PORT));
        }
    }

    static void detached(TextInputSession session) {
        sSessions.remove(session);
        finishIfDetached(session);
    }

    // A socket can close with edits still waiting for a key or an editor.
    private static void finishIfDetached(TextInputSession session) {
        TextInputService service = sService;
        if (service != null && service.mComposer == session && !sSessions.contains(session)
                && session.accepts(service.mEditorDisplay)) {
            finishWordFirst(session);
            if (!deferFinish(session)) {
                service.settle();
            }
        }
    }

    // The Mac may unmark a word with FINISH followed by a commit of its suffix.
    // Complete the closed window's word before another window types over the mark.
    // Only plain edits on this port have interchangeable slots in TextInputOrder.
    private static void finishWordFirst(TextInputSession owner) {
        if (sPending.size() < 2) {
            return;
        }
        ArrayDeque<Pending> word = new ArrayDeque<>();
        for (var it = sPending.iterator(); it.hasNext();) {
            Pending next = it.next();
            TextInputSession.Operation edit = next.operation();
            if (next.session().port() != owner.port() || edit.keys().length != 0
                    || edit.skipped() != 0 || edit.settle()
                    || (edit.kind() != TextInputSession.Kind.FINISH && !replacesMark(edit))) {
                break;
            }
            if (next.session() == owner) {
                word.addLast(next);
                it.remove();
            }
        }
        while (!word.isEmpty()) {
            sPending.addFirst(word.removeLast());
        }
    }

    // A replacement or cancellation can be behind another window's edit. A finish
    // or deletion can settle the mark itself only if it is next in line.
    private static boolean deferFinish(TextInputSession session) {
        for (Pending next : sPending) {
            if (next.session() == session) {
                TextInputSession.Operation edit = next.operation();
                return replacesMark(edit) || (next == sPending.getFirst()
                        && (edit.kind() == TextInputSession.Kind.FINISH || edit.replace() > 0));
            }
        }
        return false;
    }

    private static boolean replacesMark(TextInputSession.Operation edit) {
        return edit.replace() == 0 && (edit.kind() == TextInputSession.Kind.COMPOSE
                || edit.kind() == TextInputSession.Kind.COMMIT);
    }

    static Object focus() {
        return sFocus;
    }

    /**
     * Takes an operation from the Mac. It reaches the editor once the raw keys that the Mac
     * sent before it have passed. The Mac hears "applied" once the app has run it.
     */
    static void submit(TextInputSession session, TextInputSession.Operation operation,
            TextInputSession.Target target) {
        TextInputService service = sService;
        int port = session.port();
        if (!session.active() || service == null
                || (service.mPort != port && service.mIdlePort != port)) {
            // No editor on this display, so there is nothing to put in order.
            session.taken(operation);
            session.applied(operation);
            return;
        }
        long now = SystemClock.uptimeMillis();
        if (sPending.isEmpty() && sUnconfirmed.isEmpty()) {
            sMain.removeCallbacks(sBusy);
            sMain.postDelayed(sBusy, TextInputRules.BUSY_REPORT_MILLIS);
        }
        sPending.addLast(new Pending(session, operation, now, target, null));
        sOrder.add(operation.keys(), operation.skipped(), operation.settle(), now);
        pump();
    }

    /**
     * Tells the Mac that this service is well and waits for an app. Without that the Mac takes
     * a long silence for a dead session, and then types raw keys in Android's own layout.
     */
    private static void reportBusy() {
        if (sPending.isEmpty() && sUnconfirmed.isEmpty()) {
            return;
        }
        long now = SystemClock.uptimeMillis();
        for (TextInputSession session : sSessions) {
            if (waitsSince(session, sPending, now) || waitsSince(session, sUnconfirmed, now)) {
                session.send(TextInputSession.BUSY);
            }
        }
        sMain.postDelayed(sBusy, TextInputRules.BUSY_REPORT_MILLIS);
    }

    /** The oldest of a session's operations comes first. */
    private static boolean waitsSince(TextInputSession session, ArrayDeque<Pending> queue,
            long now) {
        for (Pending waiting : queue) {
            if (waiting.session() == session) {
                return now - waiting.since() >= TextInputRules.BUSY_REPORT_MILLIS;
            }
        }
        return false;
    }

    private static void pump() {
        long now = SystemClock.uptimeMillis();
        while (true) {
            switch (sOrder.next(now)) {
                case APPLY -> {
                    Pending next = sPending.removeFirst();
                    next.session().taken(next.operation());
                    A11yWatch.Commit commit = apply(next);
                    finishIfDetached(next.session());
                    sUnconfirmed.addLast(commit == null ? next
                            : new Pending(next.session(), next.operation(), next.since(),
                                    next.target(), commit));
                }
                case CONFIRM -> confirm();
                case WAIT -> {
                    long wake = sOrder.wake(now);
                    sMain.removeCallbacks(sTimer);
                    if (wake != TextInputOrder.NEVER) {
                        sMain.postAtTime(sTimer, wake);
                    }
                    return;
                }
            }
        }
    }

    /** Asks the editor to confirm, on the other thread. */
    private static void confirm() {
        TextInputService service = sService;
        EditorLink link = service == null ? null : service.mLink;
        int round = sRound;
        if (link == null) {
            // No editor to ask, and so nothing that could be out of order.
            sMain.post(() -> confirmed(round, null, Confirmation.UNKNOWN));
            return;
        }
        sConfirms.execute(() -> {
            Confirmation answer = link.confirm();
            sMain.post(() -> confirmed(round, link, answer));
        });
    }

    private static void confirmed(int round, EditorLink link, Confirmation answer) {
        if (round != sRound) {
            return;
        }
        TextInputService service = sService;
        // An answer from a connection that has been replaced says nothing about the new one.
        boolean current = (service == null ? null : service.mLink) == link;
        boolean open = answer != Confirmation.CLOSED;
        if (current && !open && link != null && service.mAccessibilityEditor != null) {
            // The app can close the connection before Android calls onFinishInput.
            service.mAccessibilityEditor.disconnected();
        }
        long now = SystemClock.uptimeMillis();
        for (int ran = sOrder.confirmed(open || !current, now); ran > 0; ran--) {
            Pending done = sUnconfirmed.removeFirst();
            done.session().applied(done.operation());
            A11yWatch.Commit commit = done.commit();
            if (commit != null && current && answer == Confirmation.OPEN
                    && sSessions.contains(done.session()) && done.session().owns(commit.display())
                    && service.stillEditing(link)) {
                commit.confirmed();
            }
        }
        if (current && link != null && sUnconfirmed.isEmpty()) {
            service.mTracker.seen(now);
        }
        // In a later message. A key that the app handed over before it answered is seen first.
        sMain.post(sPump);
    }

    private boolean stillEditing(EditorLink link) {
        try {
            return getCurrentInputStarted() && editorConnection() == link.connection
                    && getDisplayId() == mEditorDisplay && mLink == link;
        } catch (RuntimeException e) {
            return false;
        }
    }

    /** Lets go of everything that waits. The editor it was meant for is gone. */
    private static void flush() {
        sRound++;
        sMain.removeCallbacks(sTimer);
        sMain.removeCallbacks(sBusy);
        for (Pending waiting : sPending) {
            waiting.session().taken(waiting.operation());
            waiting.session().applied(waiting.operation());
        }
        for (Pending done : sUnconfirmed) {
            done.session().applied(done.operation());
        }
        sPending.clear();
        sUnconfirmed.clear();
        sOrder.reset();
    }

    /** Does nothing unless the session's display has the editor and Android is unlocked. */
    private static A11yWatch.Commit apply(Pending next) {
        TextInputSession session = next.session();
        TextInputSession.Operation operation = next.operation();
        TextInputService service = sService;
        if (service == null || service.mPort != session.port()
                || !session.accepts(service.mEditorDisplay)) {
            return null;
        }
        // A late finish or cancellation can belong to the window that closed or
        // the one taking over. Neither should end the other window's mark.
        if (service.mComposer != null && service.mComposer != session && operation.text().isEmpty()
                && (operation.kind() == TextInputSession.Kind.FINISH || replacesMark(operation))
                && (!sSessions.contains(session) || !sSessions.contains(service.mComposer))) {
            return null;
        }
        try {
            EditorLink link = service.mLink;
            if (link != null && GuestApplication.sharingAllowed(service)
                    && service.stillEditing(link) && session.accepts(service.getDisplayId())
                    && service.mLink == link && session.targets(next.target(), sFocus)) {
                A11yWatch.Commit commit = service.perform(link.connection, next);
                if (service.mLink == link) {
                    service.mComposer = service.mTracker.composing() ? session : null;
                }
                return commit;
            }
        } catch (RuntimeException e) {
            // The exception can hold what the Mac typed.
            Log.w(TAG, "text input failed: " + e.getClass().getSimpleName());
        }
        return null;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        sService = this;
        registerReceiver(mUnlocked, new IntentFilter(Intent.ACTION_USER_PRESENT),
                Context.RECEIVER_NOT_EXPORTED);
    }

    @Override
    public void onDestroy() {
        finishAccessibilityEditor();
        unregisterReceiver(mUnlocked);
        leave();
        credential(NONE);
        mMain.removeCallbacks(mSendIdle);
        mMain.removeCallbacks(mSendCredential);
        sendIdle();
        sendCredential();
        if (sService == this) {
            sService = null;
        }
        super.onDestroy();
    }

    /** The Mac has the keyboard, so there is never one to show here. */
    @Override
    public boolean onEvaluateInputViewShown() {
        return false;
    }

    @Override
    public boolean onEvaluateFullscreenMode() {
        return false;
    }

    /**
     * Android shows the input method every key from the engine's keyboard before the app's
     * views get it, and waits for the answer. The answer goes out when this returns.
     */
    @Override
    public boolean onKeyDown(int keyCode, KeyEvent event) {
        keyPassed(event, true);
        return super.onKeyDown(keyCode, event);
    }

    @Override
    public boolean onKeyUp(int keyCode, KeyEvent event) {
        keyPassed(event, false);
        return super.onKeyUp(keyCode, event);
    }

    /** Android repeats a held key itself. The Mac names a key once, when it is pressed. */
    private void keyPassed(KeyEvent event, boolean down) {
        int code = event.getScanCode();
        if (mPort == NONE || event.getRepeatCount() != 0 || !TextInputRules.isOrderedKey(code)
                || !serves(mPort)) {
            return;
        }
        sOrder.keySeen(down ? code : -code, SystemClock.uptimeMillis());
        // Only after the answer may anything follow the key.
        sMain.post(sPump);
    }

    private static boolean serves(int port) {
        for (TextInputSession session : sSessions) {
            if (session.port() == port) {
                return true;
            }
        }
        return false;
    }

    @Override
    public void onStartInput(EditorInfo info, boolean restarting) {
        int display;
        try {
            display = getDisplayId();
        } catch (RuntimeException e) {
            display = Display.INVALID_DISPLAY;
        }
        A11yEditor previous = A11yEditor.current();
        mAccessibilityEditor = A11yEditor.start(display,
                info == null ? InputType.TYPE_NULL : info.inputType);
        A11yBridge.editorChanged(previous);
        super.onStartInput(info, restarting);
        try {
            enter(info, restarting);
        } catch (RuntimeException e) {
            Log.w(TAG, "text input could not start: " + e.getClass().getSimpleName());
            credential(NONE);
            leave();
        }
    }

    @Override
    public void onFinishInput() {
        finishAccessibilityEditor();
        // Turns the composing text into ordinary text.
        super.onFinishInput();
        credential(NONE);
        leave();
    }

    @Override
    public void onUnbindInput() {
        finishAccessibilityEditor();
        super.onUnbindInput();
        credential(NONE);
        leave();
    }

    private void finishAccessibilityEditor() {
        A11yEditor ending = mAccessibilityEditor;
        mAccessibilityEditor = null;
        if (ending != null) {
            // Typing stops immediately even while the password classification stays in force.
            ending.disconnected();
            // Android can finish one editor and start the next in the same main-thread call.
            mMain.post(() -> {
                if (ending.finish()) {
                    A11yBridge.editorChanged(ending);
                }
            });
        }
    }

    @Override
    public void onUpdateSelection(int oldSelStart, int oldSelEnd, int newSelStart, int newSelEnd,
            int candidatesStart, int candidatesEnd) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd,
                candidatesStart, candidatesEnd);
        if (mPort != NONE
                && mTracker.reported(newSelStart, newSelEnd, SystemClock.uptimeMillis())) {
            moved(candidatesStart >= 0);
        }
    }

    @Override
    public void onUpdateCursorAnchorInfo(CursorAnchorInfo info) {
        if (mPort == NONE) {
            return;
        }
        try {
            String caret = caret(info);
            if (!caret.equals(mCaret)) {
                mCaret = caret;
                send(mPort, caret);
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "caret update failed: " + e.getClass().getSimpleName());
        }
    }

    /**
     * The editor's own connection, or null if the focused view gave none. For such a view Android
     * hands out the window's fallback connection instead, which turns text into key events and
     * drops what the key map cannot type.
     */
    private InputConnection editorConnection() {
        InputConnection connection = getCurrentInputConnection();
        InputBinding binding = getCurrentInputBinding();
        return binding != null && connection == binding.getConnection() ? null : connection;
    }

    private void enter(EditorInfo info, boolean restarting) {
        InputConnection connection = editorConnection();
        int port = connection == null || info == null || !typable(info) ? NONE : port();
        credential(connection != null && info != null
                && TextInputRules.isLockCredential(info.packageName, info.inputType)
                        ? port() : NONE);
        if (port == NONE) {
            leave();
            return;
        }
        // Moving from one editor to the next finishes the first and starts the second in one
        // call. The Mac hears of the new editor only, so its input method stays switched on.
        mMain.removeCallbacks(mSendIdle);
        if (mIdlePort != port) {
            sendIdle();
        }
        mIdlePort = NONE;
        if (mPort != NONE && mPort != port) {
            send(mPort, idle(mPort));
            flush();
        }
        int display = getDisplayId();
        boolean same = restarting && mPort == port && mEditorDisplay == display;
        boolean moved = same && mTracker.restart(info.initialSelStart, info.initialSelEnd);
        if (!same) {
            sFocus = new Object();
            mTracker.start(info.initialSelStart, info.initialSelEnd);
        }
        // A new editor has no composing text, and one that started over kept it as ordinary text.
        mComposer = null;
        mPort = port;
        mEditorDisplay = display;
        mCaret = null;
        mEditor = editor(info, false);
        send(port, same ? editor(info, true) : mEditor);
        if (moved) {
            moved(false);
        }
        EditorLink link = new EditorLink(connection);
        mLink = link;
        if (mAccessibilityEditor != null) {
            mAccessibilityEditor.connected(display);
        }
        sConfirms.execute(link::watchCaret);
        // What waited for this editor can go to it now.
        sOrder.editorChanged();
        pump();
    }

    /** Waits a turn of the main thread before telling the Mac, in case another editor starts. */
    private void leave() {
        if (mAccessibilityEditor != null) {
            mAccessibilityEditor.disconnected();
        }
        if (mPort == NONE) {
            return;
        }
        mIdlePort = mPort;
        mPort = NONE;
        mEditor = null;
        mCaret = null;
        mLink = null;
        // Finishing input already turned the composing text into ordinary text.
        mComposer = null;
        mMain.post(mSendIdle);
    }

    private void sendIdle() {
        if (mIdlePort != NONE) {
            send(mIdlePort, idle(mIdlePort));
            mIdlePort = NONE;
            // No other editor took over, so what still waits has nowhere to go.
            flush();
        }
    }

    /** Waits a turn too, so that going from one such field to the next says nothing. */
    private void credential(int port) {
        mCredentialPort = port;
        mMain.removeCallbacks(mSendCredential);
        mMain.post(mSendCredential);
    }

    private void sendCredential() {
        int before = mReportedCredentialPort;
        if (mCredentialPort == before) {
            return;
        }
        mReportedCredentialPort = mCredentialPort;
        for (int port : new int[] {before, mCredentialPort}) {
            if (port != NONE && port != mPort) {
                send(port, idle(port));
            }
        }
    }

    /**
     * An editor of type NULL wants raw keys, as games and terminals do, and gets them from the
     * engine's keyboard. While Android is locked the Mac learns nothing about editors.
     */
    private boolean typable(EditorInfo info) {
        return info.inputType != InputType.TYPE_NULL
                && !TextInputRules.isLockCredential(info.packageName, info.inputType)
                && GuestApplication.sharingAllowed(this);
    }

    /**
     * The port of the display this instance is on. Android puts the input method on the editor's
     * own display only where that display's IME policy is local, which the image sets for every
     * port. Elsewhere this is port 0 and app windows on the Mac keep using raw keys.
     */
    private int port() {
        DisplayAddress address = getDisplay().getAddress();
        int port = address == null ? DisplayAddress.INVALID_PORT : address.getPort();
        return port >= 0 && port < TextInputRules.PORTS ? port : NONE;
    }

    private String editor(EditorInfo info, boolean restart) {
        ArrayList<Object> fields = new ArrayList<>();
        fields.add("display");
        fields.add(mEditorDisplay);
        fields.add("package");
        fields.add(info.packageName == null ? "" : info.packageName);
        fields.add("inputType");
        fields.add(info.inputType);
        fields.add("imeOptions");
        fields.add(info.imeOptions);
        fields.add("password");
        fields.add(TextInputRules.isPassword(info.inputType));
        fields.add("restart");
        fields.add(restart);
        if (info.actionLabel != null) {
            // The editor names its own action for the Return key.
            fields.add("action");
            fields.add(info.actionId);
        }
        return TextInputSession.frame("editor", fields.toArray());
    }

    /** The caret in pixels of the unrotated display, with that display's size. */
    private String caret(CursorAnchorInfo info) {
        float x = info.getInsertionMarkerHorizontal();
        float top = info.getInsertionMarkerTop();
        float bottom = info.getInsertionMarkerBottom();
        if (Float.isNaN(x) || Float.isNaN(top) || Float.isNaN(bottom)) {
            return TextInputSession.frame("caret");
        }
        RectF marker = new RectF(x, top, x, bottom);
        info.getMatrix().mapRect(marker);
        Rect display = getSystemService(WindowManager.class).getMaximumWindowMetrics().getBounds();
        marker.offset(-display.left, -display.top);
        int[] panel = TextInputRules.panelRect(marker.left, marker.top, marker.right,
                marker.bottom, display.width(), display.height(), getDisplay().getRotation());
        return TextInputSession.frame("caret",
                "rect", new JSONArray().put(panel[0]).put(panel[1]).put(panel[2]).put(panel[3]),
                "size", new JSONArray().put(panel[4]).put(panel[5]));
    }

    /** Only a successfully dispatched Mac commit can ask for a refresh on confirmation. */
    private A11yWatch.Commit perform(InputConnection connection, Pending next) {
        TextInputSession.Operation operation = next.operation();
        long now = SystemClock.uptimeMillis();
        switch (operation.kind()) {
            case COMMIT -> {
                A11yWatch.Commit commit = A11yWatch.committing(mAccessibilityEditor, mEditorDisplay);
                connection.beginBatchEdit();
                boolean replaced = replace(connection, operation.replace(), now);
                boolean committed = connection.commitText(operation.text(), 1);
                mTracker.committed(operation.text().length(), now);
                connection.endBatchEdit();
                return replaced && committed ? commit : null;
            }
            case COMPOSE -> {
                connection.beginBatchEdit();
                replace(connection, operation.replace(), now);
                compose(connection, operation, now);
                connection.endBatchEdit();
            }
            case FINISH -> {
                connection.finishComposingText();
                mTracker.finished();
            }
            case DELETE -> replace(connection, operation.replace(), now);
            case ACTION -> {
                if (connection.performEditorAction(operation.code())) {
                    next.session().dispatched(operation);
                }
                mTracker.disturbed();
            }
            case KEY -> {
                for (int action : new int[] {KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP}) {
                    if (connection.sendKeyEvent(new KeyEvent(now, now, action, operation.code(), 0,
                            operation.meta(), KeyCharacterMap.VIRTUAL_KEYBOARD, 0,
                            KeyEvent.FLAG_SOFT_KEYBOARD | KeyEvent.FLAG_KEEP_TOUCH_MODE,
                            InputDevice.SOURCE_KEYBOARD))) {
                        next.session().dispatched(operation);
                    }
                }
                mTracker.disturbed();
            }
        }
        return null;
    }

    /**
     * Deletes text before the caret, but only text that the Mac typed and that is still there as
     * far as the editor has said. Otherwise it deletes nothing and tells the Mac.
     */
    private boolean replace(InputConnection connection, int units, long now) {
        if (units == 0) {
            return true;
        }
        // Only ordinary text can be deleted this way.
        boolean finished = connection.finishComposingText();
        mTracker.finished();
        if (mTracker.canDelete(units, now)) {
            boolean deleted = connection.deleteSurroundingText(units, 0);
            mTracker.deleted(units, now);
            return finished && deleted;
        }
        moved(false);
        return false;
    }

    private void compose(InputConnection connection, TextInputSession.Operation operation,
            long now) {
        String text = operation.text();
        if (text.isEmpty()) {
            // Removes the composing text and ends the composition.
            connection.commitText("", 1);
            mTracker.committed(0, now);
            return;
        }
        int start = operation.selectionStart();
        int end = operation.selectionEnd();
        CharSequence marked = text;
        if (start < end && end - start < text.length()) {
            // The Mac's input method is working on one clause. Editors draw the spans, and add
            // their own underline only to text that has none.
            SpannableString spans = new SpannableString(text);
            int flags = Spanned.SPAN_EXCLUSIVE_EXCLUSIVE | Spanned.SPAN_COMPOSING;
            spans.setSpan(new UnderlineSpan(), 0, text.length(), flags);
            spans.setSpan(new BackgroundColorSpan(SELECTED_CLAUSE_COLOR), start, end, flags);
            marked = spans;
        }
        connection.setComposingText(marked, 1);
        mTracker.composed(text.length(), now);
        int origin = mTracker.composingStart();
        if (start == end && end < text.length() && origin >= 0) {
            // The caret sits inside the composing text. Only absolute offsets can put it there.
            connection.setSelection(origin + end, origin + end);
            mTracker.selected(origin + end, origin + end, now);
        }
    }

    /**
     * The session that had composing text open has gone, so nothing will finish that text. Left
     * open, it would be replaced by whatever any session commits next. This makes it ordinary
     * text, as the Mac does when its window stops being key.
     */
    private void settle() {
        mComposer = null;
        if (mPort == NONE || !mTracker.composing()) {
            return;
        }
        try {
            InputConnection connection = editorConnection();
            if (connection != null) {
                connection.finishComposingText();
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "text input could not settle: " + e.getClass().getSimpleName());
        }
        mTracker.finished();
    }

    private void moved(boolean composing) {
        for (TextInputSession session : sSessions) {
            if (session.port() == mPort && session.accepts(mEditorDisplay)) {
                session.moved(composing);
            }
        }
    }

    private static void send(int port, String frame) {
        TextInputService service = sService;
        for (TextInputSession session : sSessions) {
            if (session.port() == port && (service == null || service.mPort != port
                    || session.accepts(service.mEditorDisplay))) {
                session.send(frame);
            }
        }
    }
}
