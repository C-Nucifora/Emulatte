package org.local.emulatte.guest;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.view.KeyEvent;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.Semaphore;

/**
 * One Mac window's connection to the input method. It serves the display on one port: the Mac
 * sends what to type there and hears about that display's editor.
 */
final class TextInputSession {
    enum Kind { COMMIT, COMPOSE, FINISH, DELETE, ACTION, KEY }

    /**
     * One thing for the input method to do. {@code replace} counts the UTF-16 units before the
     * caret to delete first. The selection lies within {@code text}. Fields a kind does not use
     * are empty or zero. {@code keys} are the raw keys the Mac sent before this operation and
     * after its last one, as the engine's key codes, negative for a release. {@code skipped}
     * counts older ones that it left out. {@code settle} asks to be told once input has settled.
     */
    record Operation(Kind kind, long seq, String text, int replace,
            int selectionStart, int selectionEnd, int code, int meta, int[] keys, int skipped,
            boolean settle) {}

    static final String BUSY = frame("busy");

    /** Events waiting for the Mac to read them. A Mac that falls this far behind is cut off. */
    private static final int MAX_EVENTS = 256;
    /** Operations read but not yet applied. Reading stops here until the main thread catches up. */
    private static final int MAX_OPERATIONS = 64;

    private static final Handler sMain = new Handler(Looper.getMainLooper());

    private final int mPort;
    private final Displays mDisplays;
    private final FileInputStream mIn;
    private final OutputStream mOut;
    private final ArrayBlockingQueue<String> mEvents = new ArrayBlockingQueue<>(MAX_EVENTS);
    private final Semaphore mRoom = new Semaphore(MAX_OPERATIONS);
    /** The last operation that went to the editor or was dropped. Main thread only. */
    private long mApplied;

    private TextInputSession(int port, Displays displays, FileInputStream in, OutputStream out) {
        mPort = port;
        mDisplays = displays;
        mIn = in;
        mOut = out;
    }

    static void attach(Context context, Displays displays, JSONObject request, FileInputStream in,
            OutputStream out) throws IOException, RequestException {
        int port = TextInputRules.port(RequestHandler.requireInteger(request, "port"));
        TextInputSession session = new TextInputSession(port, displays, in, out);
        try {
            Wire.writeReply(out, frame("ready"));
        } catch (IOException | RuntimeException ignored) {
            // Even a partial frame rules out the server's normal error reply.
            return;
        }
        Thread writer = new Thread(session::write, "text-input-events");
        writer.start();
        sMain.post(() -> TextInputService.attached(context, session));
        try {
            session.read();
        } catch (IOException | RequestException | JSONException | RuntimeException
                | StackOverflowError ignored) {
            // A malformed or interrupted frame ends the session. Never log what the Mac typed.
        } finally {
            sMain.post(() -> TextInputService.detached(session));
            session.close();
            writer.interrupt();
            try {
                // VsockServer closes the descriptor once this returns.
                writer.join(1_000);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    int port() {
        return mPort;
    }

    boolean active() {
        return mDisplays.active();
    }

    /** Recheck a lease after dispatch without another display lookup on the main thread. */
    boolean owns(int display) {
        return mDisplays.owns(display);
    }

    boolean accepts(int display) {
        return owns(display) && active();
    }

    /** Queues an event for the Mac. Never blocks, so the main thread can call it. */
    void send(String frame) {
        if (!mEvents.offer(frame)) {
            close();
        }
    }

    /**
     * Main thread. What the Mac typed up to the last applied operation may no longer sit before
     * the caret. {@code composing} says whether the editor still has composing text.
     */
    void moved(boolean composing) {
        send(frame("moved", "seq", mApplied, "composing", composing));
    }

    private void read() throws IOException, RequestException, JSONException {
        long last = 0;
        while (true) {
            Operation operation = parse(Wire.readRequest(mIn), last);
            last = operation.seq();
            mRoom.acquireUninterruptibly();
            sMain.post(() -> TextInputService.submit(this, operation));
        }
    }

    /** Main thread. The operation goes to the editor now, or is dropped. */
    void taken(Operation operation) {
        mApplied = operation.seq();
        mRoom.release();
    }

    /**
     * Main thread. The app has run the operation, or there was no editor for it. The Mac holds
     * keys back until it hears this, so it is sent for every operation.
     */
    void applied(Operation operation) {
        send(frame("applied", "seq", operation.seq()));
    }

    private void write() {
        try {
            while (true) {
                String frame = mEvents.take();
                if (!active()) {
                    close();
                    return;
                }
                Wire.writeReply(mOut, frame);
            }
        } catch (IOException | RuntimeException e) {
            close();
        } catch (InterruptedException e) {
            // The session ended.
        }
    }

    /** Wakes both directions. VsockServer owns the descriptor and closes it. */
    private void close() {
        try {
            Os.shutdown(mIn.getFD(), OsConstants.SHUT_RDWR);
        } catch (IOException | ErrnoException | RuntimeException ignored) {
            // Already disconnected.
        }
    }

    private static Operation parse(String text, long last)
            throws RequestException, JSONException {
        JSONTokener tokens = new JSONTokener(text);
        // JSONTokener also returns zero for a literal NUL before the end of the frame.
        if (text.indexOf('\0') >= 0 || !(tokens.nextValue() instanceof JSONObject frame)
                || tokens.nextClean() != 0) {
            throw new RequestException("frame must be a single JSON object");
        }
        if (RequestHandler.requireInteger(frame, "v") != RequestHandler.VERSION) {
            throw new RequestException("unsupported protocol version");
        }
        long seq = RequestHandler.requireInteger(frame, "seq");
        if (seq <= last) {
            throw new RequestException("seq must increase");
        }
        int[] keys = keys(frame);
        int skipped = frame.has("skipped")
                ? (int) count(frame.opt("skipped"), 0, Integer.MAX_VALUE, "skipped") : 0;
        return switch (RequestHandler.requireString(frame, "op")) {
            case "commit" -> new Operation(Kind.COMMIT, seq, text(frame), replace(frame),
                    0, 0, 0, 0, keys, skipped, false);
            case "compose" -> {
                String composing = text(frame);
                int start = composing.length();
                int end = start;
                if (frame.opt("selection") instanceof JSONArray selection) {
                    start = (int) count(selection.opt(0), 0, composing.length(), "selection");
                    end = (int) count(selection.opt(1), start, composing.length(), "selection");
                } else if (frame.has("selection")) {
                    throw new RequestException("selection must be an array");
                }
                yield new Operation(Kind.COMPOSE, seq, composing, replace(frame),
                        start, end, 0, 0, keys, skipped, false);
            }
            case "finish" -> new Operation(Kind.FINISH, seq, "", 0, 0, 0, 0, 0, keys, skipped,
                    settle(frame));
            case "delete" -> new Operation(Kind.DELETE, seq, "",
                    (int) count(frame.opt("before"), 1, TextInputRules.MAX_TEXT, "before"),
                    0, 0, 0, 0, keys, skipped, false);
            case "action" -> new Operation(Kind.ACTION, seq, "", 0, 0, 0,
                    (int) count(frame.opt("id"), Integer.MIN_VALUE, Integer.MAX_VALUE, "id"), 0,
                    keys, skipped, false);
            case "key" -> {
                long code = RequestHandler.requireInteger(frame, "code");
                long meta = frame.has("meta") ? RequestHandler.requireInteger(frame, "meta") : 0;
                if (!TextInputRules.isKey(code, meta, KeyEvent.getMaxKeyCode())) {
                    throw new RequestException("code or meta is not a key");
                }
                yield new Operation(Kind.KEY, seq, "", 0, 0, 0, (int) code, (int) meta,
                        keys, skipped, false);
            }
            default -> throw new RequestException("unknown operation");
        };
    }

    private static final int[] NO_KEYS = {};

    private static int[] keys(JSONObject frame) throws RequestException {
        if (!frame.has("keys")) {
            return NO_KEYS;
        }
        if (!(frame.opt("keys") instanceof JSONArray named)
                || named.length() > TextInputOrder.MAX_KEYS) {
            throw new RequestException("keys must be an array of at most "
                    + TextInputOrder.MAX_KEYS + " key codes");
        }
        int[] keys = new int[named.length()];
        for (int i = 0; i < keys.length; i++) {
            long key = count(named.opt(i), -TextInputRules.MAX_KEY_CODE,
                    TextInputRules.MAX_KEY_CODE, "keys");
            if (!TextInputRules.isOrderedKey((int) Math.abs(key))) {
                throw new RequestException("keys must name keys that are not modifiers");
            }
            keys[i] = (int) key;
        }
        return keys;
    }

    private static boolean settle(JSONObject frame) throws RequestException {
        if (!frame.has("settle")) {
            return false;
        }
        if (frame.opt("settle") instanceof Boolean settle) {
            return settle;
        }
        throw new RequestException("settle must be true or false");
    }

    /** Unlike other request strings, typed text may be empty. That clears the composing text. */
    private static String text(JSONObject frame) throws RequestException {
        if (frame.opt("text") instanceof String text && text.length() <= TextInputRules.MAX_TEXT) {
            return text;
        }
        throw new RequestException("text must be a string of at most "
                + TextInputRules.MAX_TEXT + " UTF-16 units");
    }

    private static int replace(JSONObject frame) throws RequestException {
        return frame.has("replace")
                ? (int) count(frame.opt("replace"), 0, TextInputRules.MAX_TEXT, "replace") : 0;
    }

    private static long count(Object value, long min, long max, String name)
            throws RequestException {
        if (value instanceof Integer || value instanceof Long) {
            long count = ((Number) value).longValue();
            if (count >= min && count <= max) {
                return count;
            }
        }
        throw new RequestException(name + " must be an integer in " + min + ".." + max);
    }

    /** An event frame. Takes the names and values of its fields in turn. */
    static String frame(String event, Object... fields) {
        try {
            JSONObject frame = new JSONObject().put("v", RequestHandler.VERSION).put("ok", true)
                    .put("event", event);
            for (int i = 0; i < fields.length; i += 2) {
                frame.put((String) fields[i], fields[i + 1]);
            }
            return frame.toString();
        } catch (JSONException e) {
            // Only a null name or a number that is not finite gets here.
            throw new IllegalArgumentException(e);
        }
    }
}
