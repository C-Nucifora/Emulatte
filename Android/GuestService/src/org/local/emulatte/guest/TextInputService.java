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

import java.util.ArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Emulatte Keyboard, the input method. It has no keyboard to show. It types what the Mac sends
 * over a {@link TextInputSession} and tells the Mac which editor has input and where its caret
 * is. It never reads an editor's text.
 *
 * Android creates one instance at a time, on the display of the editor that has input. Every
 * method here runs on the main thread. Calls that wait for the editor's answer run on one other
 * thread, so that an app with a busy main thread cannot hold this one up.
 */
public final class TextInputService extends InputMethodService {
    private static final String TAG = "EmulatteGuestService";
    private static final int NONE = -1;
    /** Behind the part of the composing text that the Mac's input method has selected. */
    private static final int SELECTED_CLAUSE_COLOR = 0x553B82F6;

    private static final ArrayList<TextInputSession> sSessions = new ArrayList<>();
    private static TextInputService sService;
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
    /** A port whose sessions have yet to hear that its editor lost input, or NONE. */
    private int mIdlePort = NONE;
    /** What a session that attaches now needs to hear about the editor and its caret. */
    private String mEditor;
    private String mCaret;
    /** The session whose composing text the editor holds, or null. */
    private TextInputSession mComposer;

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

    static void attached(TextInputSession session) {
        sSessions.add(session);
        TextInputService service = sService;
        if (service == null || service.mPort != session.port()) {
            session.send(TextInputSession.IDLE);
            return;
        }
        session.send(service.mEditor);
        if (service.mCaret != null) {
            session.send(service.mCaret);
        }
    }

    static void detached(TextInputSession session) {
        sSessions.remove(session);
        TextInputService service = sService;
        if (service != null && service.mComposer == session) {
            service.settle();
        }
    }

    /** Does nothing unless the session's display has the editor and Android is unlocked. */
    static void apply(TextInputSession session, TextInputSession.Operation operation) {
        TextInputService service = sService;
        if (service == null || service.mPort != session.port()) {
            return;
        }
        try {
            InputConnection connection = service.editorConnection();
            if (connection != null && GuestApplication.sharingAllowed(service)) {
                service.perform(connection, operation);
                service.mComposer = service.mTracker.composing() ? session : null;
            }
        } catch (RuntimeException e) {
            // The exception can hold what the Mac typed.
            Log.w(TAG, "text input failed: " + e.getClass().getSimpleName());
        }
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
        unregisterReceiver(mUnlocked);
        leave();
        mMain.removeCallbacks(mSendIdle);
        sendIdle();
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

    @Override
    public void onStartInput(EditorInfo info, boolean restarting) {
        super.onStartInput(info, restarting);
        try {
            enter(info, restarting);
        } catch (RuntimeException e) {
            Log.w(TAG, "text input could not start: " + e.getClass().getSimpleName());
            leave();
        }
    }

    @Override
    public void onFinishInput() {
        // Turns the composing text into ordinary text.
        super.onFinishInput();
        leave();
    }

    @Override
    public void onUnbindInput() {
        super.onUnbindInput();
        leave();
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
            send(mPort, TextInputSession.IDLE);
        }
        boolean same = restarting && mPort == port;
        boolean moved = same && mTracker.restart(info.initialSelStart, info.initialSelEnd);
        if (!same) {
            mTracker.start(info.initialSelStart, info.initialSelEnd);
        }
        // A new editor has no composing text, and one that started over kept it as ordinary text.
        mComposer = null;
        mPort = port;
        mCaret = null;
        mEditor = editor(info, false);
        send(port, same ? editor(info, true) : mEditor);
        if (moved) {
            moved(false);
        }
        // Not every editor can report its caret. The Mac then places its panels by the last
        // click. The form that also takes a filter would ask for less, but an editor that only
        // implements this one refuses it. Android answers only if the editor is on this
        // instance's display. The call waits for the app, for up to two seconds.
        sConfirms.execute(() -> {
            try {
                connection.requestCursorUpdates(InputConnection.CURSOR_UPDATE_IMMEDIATE
                        | InputConnection.CURSOR_UPDATE_MONITOR);
            } catch (RuntimeException e) {
                // The editor went away meanwhile.
            }
        });
    }

    /** Waits a turn of the main thread before telling the Mac, in case another editor starts. */
    private void leave() {
        if (mPort == NONE) {
            return;
        }
        mIdlePort = mPort;
        mPort = NONE;
        mEditor = null;
        mCaret = null;
        // Finishing input already turned the composing text into ordinary text.
        mComposer = null;
        mMain.post(mSendIdle);
    }

    private void sendIdle() {
        if (mIdlePort != NONE) {
            send(mIdlePort, TextInputSession.IDLE);
            mIdlePort = NONE;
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
        fields.add(getDisplay().getDisplayId());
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

    private void perform(InputConnection connection, TextInputSession.Operation operation) {
        long now = SystemClock.uptimeMillis();
        switch (operation.kind()) {
            case COMMIT -> {
                connection.beginBatchEdit();
                replace(connection, operation.replace(), now);
                connection.commitText(operation.text(), 1);
                mTracker.committed(operation.text().length(), now);
                connection.endBatchEdit();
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
                connection.performEditorAction(operation.code());
                mTracker.disturbed();
            }
            case KEY -> {
                for (int action : new int[] {KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP}) {
                    connection.sendKeyEvent(new KeyEvent(now, now, action, operation.code(), 0,
                            operation.meta(), KeyCharacterMap.VIRTUAL_KEYBOARD, 0,
                            KeyEvent.FLAG_SOFT_KEYBOARD | KeyEvent.FLAG_KEEP_TOUCH_MODE,
                            InputDevice.SOURCE_KEYBOARD));
                }
                mTracker.disturbed();
            }
        }
    }

    /**
     * Deletes text before the caret, but only text that the Mac typed and that is still there as
     * far as the editor has said. Otherwise it deletes nothing and tells the Mac.
     */
    private void replace(InputConnection connection, int units, long now) {
        if (units == 0) {
            return;
        }
        // Only ordinary text can be deleted this way.
        connection.finishComposingText();
        mTracker.finished();
        if (mTracker.canDelete(units, now)) {
            connection.deleteSurroundingText(units, 0);
            mTracker.deleted(units, now);
        } else {
            moved(false);
        }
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
            if (session.port() == mPort) {
                session.moved(composing);
            }
        }
    }

    private static void send(int port, String frame) {
        for (TextInputSession session : sSessions) {
            if (session.port() == port) {
                session.send(frame);
            }
        }
    }
}
