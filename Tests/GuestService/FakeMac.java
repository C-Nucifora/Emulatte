package org.local.emulatte.guest;

import android.content.Context;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.PipedInputStream;
import java.io.PipedOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import java.util.TreeMap;
import java.util.TreeSet;

/**
 * The Mac's end of a real MacFolderSession. It treats a file that Android replaces as
 * FolderAccess.swift does: the original stays until the handle that emptied it last closes, a
 * refused write spoils the new contents for good, and every other handle sees them too.
 */
final class FakeMac {
    /** FileInputStream is what the session takes. Only its reads matter here. */
    private static final class Input extends FileInputStream {
        final PipedInputStream pipe = new PipedInputStream(4 << 20);

        Input() throws IOException {
            super("/dev/null");
        }

        @Override
        public int read() throws IOException {
            return pipe.read();
        }

        @Override
        public int read(byte[] bytes, int offset, int length) throws IOException {
            return pipe.read(bytes, offset, length);
        }
    }

    private static final class Draft {
        String owner;
        boolean failed;
        byte[] contents = {};
    }

    private record Open(String id, boolean pending) {}

    private final Map<String, byte[]> mFiles = new TreeMap<>();
    private final Map<String, Open> mHandles = new HashMap<>();
    private final Map<String, Draft> mDrafts = new HashMap<>();
    private final PipedOutputStream mReplies = new PipedOutputStream();
    private final Thread mGuest;
    /** Fails every open. */
    volatile boolean refuses;
    /** Takes a write at any offset, as no real Mac does. */
    volatile boolean acceptsAnything;
    private int mNext;

    /** Shares a folder with {@code document} in it and returns once Android has it. */
    FakeMac(Context context, String document) throws Exception {
        mFiles.put("file", document.getBytes(StandardCharsets.UTF_8));
        Input input = new Input();
        input.pipe.connect(mReplies);
        PipedInputStream requests = new PipedInputStream(4 << 20);
        PipedOutputStream output = new PipedOutputStream(requests);
        JSONObject root = new JSONObject(Map.of("id", "root", "name", "Lab", "directory", true,
                "size", 0, "modified", 0, "writable", true));
        mGuest = new Thread(() -> {
            try {
                MacFolderSession.attach(context, new JSONObject(Map.of("root", root)), input, output);
            } catch (Exception e) {
                throw new AssertionError(e);
            }
        });
        mGuest.setDaemon(true);
        mGuest.start();
        DataInputStream in = new DataInputStream(requests);
        receive(in);
        for (int i = 0; MacFolderSession.current() == null; i++) {
            if (i == 1_000) {
                throw new AssertionError("Android did not take the folder");
            }
            Thread.sleep(1);
        }
        Thread serve = new Thread(() -> {
            try {
                while (true) {
                    serve(in);
                }
            } catch (IOException | JSONException ended) {
                // The share has ended.
            }
        });
        serve.setDaemon(true);
        serve.start();
    }

    /** Ends the share. Unsaved contents go with it. */
    void disconnect() throws Exception {
        mReplies.close();
        mGuest.join(10_000);
        if (mGuest.isAlive() || MacFolderSession.current() != null) {
            throw new AssertionError("Android kept the folder");
        }
        synchronized (this) {
            mHandles.clear();
            mDrafts.clear();
        }
    }

    /** What a Mac app would read. */
    synchronized String saved() {
        return new String(mFiles.get("file"), StandardCharsets.UTF_8);
    }

    synchronized TreeSet<String> handles() {
        return new TreeSet<>(mHandles.keySet());
    }

    synchronized boolean hasUnsaved() {
        return !mDrafts.isEmpty();
    }

    private static JSONObject receive(DataInputStream in) throws IOException, JSONException {
        byte[] body = new byte[in.readInt()];
        in.readFully(body);
        return (JSONObject) new JSONTokener(new String(body, StandardCharsets.UTF_8)).nextValue();
    }

    private void serve(DataInputStream in) throws IOException, JSONException {
        JSONObject request = receive(in);
        byte[] payload = {};
        if (request.opt("op").equals("write")) {
            payload = new byte[(int) number(request, "size")];
            in.readFully(payload);
        }
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        JSONObject reply = new JSONObject().put("v", 1);
        try {
            answer(request, payload, reply, bytes);
            reply.put("ok", true);
        } catch (IOException refused) {
            reply = new JSONObject().put("v", 1).put("ok", false).put("error", "Refused");
        }
        mReplies.write(Wire.frame(reply.toString()));
        mReplies.write(bytes.toByteArray());
        mReplies.flush();
    }

    private static long number(JSONObject request, String key) {
        return ((Number) request.opt(key)).longValue();
    }

    private static void require(boolean condition) throws IOException {
        if (!condition) {
            throw new IOException();
        }
    }

    private synchronized void answer(JSONObject request, byte[] payload, JSONObject reply,
            ByteArrayOutputStream bytes) throws IOException, JSONException {
        String op = (String) request.opt("op");
        if (op.equals("open") || op.equals("prepare")) {
            require(!refuses);
            String handle = "handle" + mNext++;
            mHandles.put(handle, new Open((String) request.opt("id"), op.equals("prepare")));
            reply.put("handle", handle);
            return;
        }
        String handle = (String) request.opt("handle");
        Open open = mHandles.get(handle);
        require(open != null);
        Draft draft = mDrafts.get(open.id());
        byte[] contents = draft == null ? mFiles.get(open.id()) : draft.contents;
        switch (op) {
            case "truncate" -> {
                require(open.pending());
                if (draft == null) {
                    mDrafts.put(open.id(), draft = new Draft());
                }
                draft.contents = new byte[0];
                draft.failed = false;
                draft.owner = handle;
                mHandles.put(handle, new Open(open.id(), false));
            }
            case "size" -> reply.put("size", open.pending() ? 0 : contents.length);
            case "read" -> {
                require(!open.pending());
                int start = (int) Math.min(contents.length, number(request, "offset"));
                int count = (int) Math.min(contents.length - start, number(request, "size"));
                reply.put("size", count);
                bytes.write(contents, start, count);
            }
            case "write" -> {
                require(!open.pending() && (draft == null || !draft.failed));
                long offset = number(request, "offset");
                if (offset > 1 << 30 && !acceptsAnything) {
                    if (draft != null) {
                        draft.failed = true;
                    }
                    throw new IOException();
                }
                if (offset <= 1 << 30) {
                    byte[] next = Arrays.copyOf(contents,
                            Math.max(contents.length, (int) offset + payload.length));
                    System.arraycopy(payload, 0, next, (int) offset, payload.length);
                    if (draft == null) {
                        mFiles.put(open.id(), next);
                    } else {
                        draft.contents = next;
                    }
                }
                reply.put("size", payload.length);
            }
            case "sync" -> {
                require(draft == null || draft.owner.equals(handle));
                publish(open.id(), draft);
            }
            case "close" -> {
                mHandles.remove(handle);
                if (draft != null && draft.owner.equals(handle)) {
                    publish(open.id(), draft);
                }
            }
            default -> throw new AssertionError(op);
        }
    }

    private void publish(String id, Draft draft) throws IOException {
        if (draft != null) {
            mDrafts.remove(id);
            require(!draft.failed);
            mFiles.put(id, draft.contents);
        }
    }
}
