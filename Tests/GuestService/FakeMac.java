package org.local.emulatte.guest;

import android.content.Context;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;

/**
 * The Mac's end of a real MacFolderSession. It treats a file that Android replaces as
 * FolderAccess.swift does: the original stays until the handle that emptied it closes, no other
 * handle can write meanwhile, a failed write or sync is final for its handle, and readers see the new
 * contents. FolderAccessTests.swift checks the real rules.
 */
final class FakeMac {
    @FunctionalInterface
    interface Write {
        void run() throws IOException;
    }

    /**
     * One direction of the socket. Java's own pipes break once the last thread that wrote to them
     * has ended, and here apps come and go.
     */
    static final class Pipe extends InputStream {
        private final ArrayDeque<Byte> mBytes = new ArrayDeque<>();
        private boolean mClosed;
        volatile Write beforeWrite;
        /** Longer than any wait in the tests. */
        private static final int IDLE_SECONDS = 90;

        final OutputStream output = new OutputStream() {
            @Override
            public void write(int value) throws IOException {
                write(new byte[] {(byte) value}, 0, 1);
            }

            @Override
            public void write(byte[] bytes, int offset, int length) throws IOException {
                add(bytes, offset, length);
            }

            @Override
            public void close() {
                end();
            }
        };

        private synchronized void add(byte[] bytes, int offset, int length) throws IOException {
            Write action = beforeWrite;
            if (action != null) {
                beforeWrite = null;
                action.run();
            }
            if (mClosed) {
                throw new IOException("closed");
            }
            for (int i = 0; i < length; i++) {
                mBytes.add(bytes[offset + i]);
            }
            notifyAll();
        }

        synchronized void end() {
            mClosed = true;
            notifyAll();
        }

        @Override
        public int read() throws IOException {
            byte[] one = new byte[1];
            return read(one, 0, 1) < 0 ? -1 : one[0] & 0xff;
        }

        @Override
        public synchronized int read(byte[] bytes, int offset, int length) throws IOException {
            for (int i = 0; mBytes.isEmpty() && !mClosed; i++) {
                if (i == IDLE_SECONDS) {
                    // The test is stuck. This ends the share, so it fails instead of hanging.
                    throw new IOException("the other end went quiet");
                }
                try {
                    wait(1_000);
                } catch (InterruptedException e) {
                    throw new IOException(e);
                }
            }
            int count = Math.min(length, mBytes.size());
            for (int i = 0; i < count; i++) {
                bytes[offset + i] = mBytes.remove();
            }
            return count == 0 && length > 0 ? -1 : count;
        }
    }

    /** FileInputStream is what the session takes. Only its reads matter here. */
    static final class Input extends FileInputStream {
        final Pipe pipe;

        Input(Pipe pipe) throws IOException {
            super("/dev/null");
            this.pipe = pipe;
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

    private static final class Busy extends IOException {
        private static final long serialVersionUID = 1L;
    }

    private static final class SwapRefused extends IOException {
        private static final long serialVersionUID = 1L;

        SwapRefused(String code) {
            super(code);
        }
    }

    /** New contents that are not saved yet. */
    private static final class Draft {
        final String owner;
        final byte[] original;
        byte[] contents = {};

        Draft(String owner, byte[] original) {
            this.owner = owner;
            this.original = original;
        }
    }

    private static final class Open {
        final String id;
        final String mode;
        boolean pending;
        boolean failed;
        /** Its contents were dropped. The Mac refuses it from then on. */
        boolean stale;

        Open(String id, String mode, boolean pending) {
            this.id = id;
            this.mode = mode;
            this.pending = pending;
        }
    }

    private final Map<String, byte[]> mFiles = new TreeMap<>();
    private final Map<String, Open> mHandles = new HashMap<>();
    private final Map<String, Draft> mDrafts = new HashMap<>();
    private final List<String> mOperations = new ArrayList<>();
    private final OutputStream mReplies;
    private final Thread mGuest;
    private final CompletableFuture<Void> mServed = new CompletableFuture<>();
    /** A Mac app from before {@code abandon}. */
    volatile boolean old;
    /** Runs while the guest waits for the answer to an open. */
    volatile Runnable onOpen = () -> {};
    /** Runs on Android's thread as it writes the receipt. */
    volatile Write onReceipt;
    /** Put a malformed or unsolicited receipt in the next reply. */
    volatile Object nextReceipt;
    /** Refuse the next replacement at truncate or, if already open, at publication. */
    volatile String swapError;
    private int mNext;
    private int mRefusals;

    /** Shares a folder with {@code document} in it and returns once Android has it. */
    FakeMac(Context context, String document) throws Exception {
        mFiles.put("file", document.getBytes(StandardCharsets.UTF_8));
        mFiles.put("other", document.getBytes(StandardCharsets.UTF_8));
        mFiles.put("third", document.getBytes(StandardCharsets.UTF_8));
        Pipe replies = new Pipe();
        Pipe requests = new Pipe();
        Input input = new Input(replies);
        mReplies = replies.output;
        JSONObject root = new JSONObject(Map.of("id", "root", "name", "Lab", "directory", true,
                "size", 0, "modified", 0, "writable", true));
        mGuest = new Thread(() -> {
            try (input) {
                MacFolderSession.attach(context, new JSONObject(Map.of("root", root)), input,
                        requests.output);
            } catch (Exception e) {
                throw new AssertionError(e);
            } finally {
                requests.end();
            }
        });
        mGuest.setDaemon(true);
        mGuest.start();
        DataInputStream in = new DataInputStream(requests);
        receive(in);
        // attach holds this lock from its acknowledgement until the session is current.
        synchronized (MacFolderSession.class) {
            if (MacFolderSession.current() == null) {
                throw new AssertionError("Android did not take the folder");
            }
        }
        Thread serve = new Thread(() -> {
            try {
                while (true) {
                    serve(in, requests);
                }
            } catch (IOException ended) {
                // The share has ended.
            } catch (JSONException | RuntimeException | AssertionError e) {
                mServed.completeExceptionally(e);
            } finally {
                // Whatever went wrong here, the guest must not wait for an answer.
                replies.end();
                mServed.complete(null);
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
        mServed.join();
        synchronized (this) {
            mHandles.clear();
            mDrafts.clear();
        }
    }

    /** What a Mac app would read. */
    synchronized String saved() {
        return new String(mFiles.get("file"), StandardCharsets.UTF_8);
    }

    /** An edit on the Mac, which a save by Android must not undo. */
    synchronized void edit(String contents) {
        mFiles.put("file", contents.getBytes(StandardCharsets.UTF_8));
    }

    /** Returns once the Mac has called a file busy. */
    synchronized void awaitBusy() throws InterruptedException {
        for (int i = 0; mRefusals == 0; i++) {
            check(i < 30, "the Mac refused nothing");
            wait(1_000);
        }
        mRefusals = 0;
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }

    synchronized int openFiles() {
        return mHandles.size();
    }

    synchronized boolean hasUnsaved() {
        return !mDrafts.isEmpty();
    }

    /** The requests since the last call. */
    synchronized List<String> operations() {
        List<String> operations = List.copyOf(mOperations);
        mOperations.clear();
        return operations;
    }

    private static JSONObject receive(DataInputStream in) throws IOException, JSONException {
        byte[] body = new byte[in.readInt()];
        in.readFully(body);
        return (JSONObject) new JSONTokener(new String(body, StandardCharsets.UTF_8)).nextValue();
    }

    private void serve(DataInputStream in, Pipe requests) throws IOException, JSONException {
        JSONObject request = receive(in);
        boolean save = "sync".equals(request.opt("op")) || "close".equals(request.opt("op"));
        check(save ? Boolean.TRUE.equals(request.opt("confirm")) : !request.has("confirm"),
                "unexpected confirmation request: " + request);
        if (old && request.opt("op").equals("abandon")) {
            // It cannot decode the request and ends the share.
            mReplies.close();
            throw new IOException();
        }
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
            if (refused instanceof SwapRefused) {
                reply.put("error", "Could not replace /Private/notes.txt");
                if (!refused.getMessage().isEmpty()) {
                    reply.put("code", refused.getMessage());
                }
            } else if (refused instanceof Busy) {
                reply.put("code", "busy");
                synchronized (this) {
                    mRefusals++;
                    notifyAll();
                }
            }
        }
        Object receipt = reply.opt("receipt");
        if (nextReceipt != null) {
            reply.put("receipt", nextReceipt);
            nextReceipt = null;
        }
        if (receipt != null) {
            requests.beforeWrite = onReceipt;
        }
        mReplies.write(Wire.frame(reply.toString()));
        mReplies.write(bytes.toByteArray());
        mReplies.flush();
        if (receipt != null) {
            JSONObject confirmation = receive(in);
            check(number(confirmation, "v") == 1 && receipt.equals(confirmation.opt("receipt"))
                            && !confirmation.has("op"),
                    "wrong confirmation: " + confirmation);
            synchronized (this) {
                mOperations.add("receipt");
            }
        }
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
        mOperations.add(op);
        if (op.equals("stat")) {
            String id = (String) request.opt("id");
            Draft draft = mDrafts.get(id);
            byte[] contents = draft == null ? mFiles.get(id) : draft.contents;
            require(contents != null);
            reply.put("entry", new JSONObject(Map.of("id", id, "name", id, "directory", false,
                    "size", contents.length, "modified", 0, "writable", true)));
            return;
        }
        if (op.equals("open") || op.equals("prepare")) {
            String id = (String) request.opt("id");
            String mode = (String) request.opt("mode");
            require(mFiles.containsKey(id));
            if (!mode.equals("r") && mDrafts.containsKey(id)) {
                throw new Busy();
            }
            onOpen.run();
            String handle = "handle" + mNext++;
            mHandles.put(handle, new Open(id, mode, op.equals("prepare")));
            reply.put("handle", handle);
            return;
        }
        String handle = (String) request.opt("handle");
        Open open = mHandles.get(handle);
        require(open != null);
        Draft draft = mDrafts.get(open.id);
        boolean owns = draft != null && draft.owner.equals(handle);
        byte[] contents = draft == null ? mFiles.get(open.id) : draft.contents;
        switch (op) {
            case "truncate" -> {
                require(open.pending);
                if (draft != null) {
                    throw new Busy();
                }
                if (contents.length != 0) {
                    checkSwap();
                    mDrafts.put(open.id, new Draft(handle, contents));
                }
                open.pending = false;
            }
            case "size" -> reply.put("size", open.pending ? 0 : contents.length);
            case "read" -> {
                require(!open.pending && !open.stale);
                int start = (int) Math.min(contents.length, number(request, "offset"));
                int count = (int) Math.min(contents.length - start, number(request, "size"));
                reply.put("size", count);
                bytes.write(contents, start, count);
            }
            case "write" -> {
                boolean failed = open.failed || open.pending || open.stale || open.mode.equals("r");
                open.failed = true;
                require(!failed);
                if (draft != null && !owns) {
                    throw new Busy();
                }
                long offset = open.mode.equals("wa") ? contents.length : number(request, "offset");
                // Further than this disk reaches.
                require(offset < 1 << 20);
                byte[] next = Arrays.copyOf(contents,
                        Math.max(contents.length, (int) offset + payload.length));
                System.arraycopy(payload, 0, next, (int) offset, payload.length);
                if (owns) {
                    draft.contents = next;
                } else {
                    mFiles.put(open.id, next);
                }
                open.failed = false;
                reply.put("size", payload.length);
            }
            case "sync" -> {
                boolean failed = open.failed || open.stale;
                open.failed = true;
                require(!failed);
                if (draft != null && !owns) {
                    throw new Busy();
                }
                if (owns) {
                    publish(open.id, draft);
                }
                open.failed = false;
            }
            case "close", "abandon" -> {
                mHandles.remove(handle);
                if (owns && (op.equals("abandon") || open.failed)) {
                    drop(open.id);
                    require(op.equals("abandon"));
                } else if (owns) {
                    publish(open.id, draft);
                }
            }
            default -> throw new AssertionError(op);
        }
        if (!old && owns && (op.equals("sync") || op.equals("close"))) {
            reply.put("receipt", UUID.randomUUID().toString());
        }
    }

    private void drop(String id) {
        mDrafts.remove(id);
        mHandles.values().forEach(other -> other.stale |= other.id.equals(id));
    }

    private void checkSwap() throws SwapRefused {
        String code = swapError;
        if (code != null) {
            swapError = null;
            throw new SwapRefused(code);
        }
    }

    private void publish(String id, Draft draft) throws IOException {
        if (swapError != null || mFiles.get(id) != draft.original) {
            drop(id);
            checkSwap();
            throw new IOException();
        }
        mFiles.put(id, draft.contents);
        mDrafts.remove(id);
    }
}
