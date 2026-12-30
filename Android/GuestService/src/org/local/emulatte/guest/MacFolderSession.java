package org.local.emulatte.guest;

import android.content.Context;
import android.os.CancellationSignal;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.DataInputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.BooleanSupplier;

/**
 * The Mac opens the connection. Android then sends one file operation at a time. Replies carry no
 * ID, so overlapping operations could hand one app's data to another.
 */
final class MacFolderSession {
    record Entry(String id, String name, boolean directory, long size, long modified,
            boolean writable) {}

    private static volatile MacFolderSession sCurrent;

    private final Context mContext;
    private final Entry mRoot;
    private final FileInputStream mIn;
    private final OutputStream mOut;
    private final MacFolderUsage mUsage = new MacFolderUsage();

    /** New contents that the Mac keeps in temporary storage until this handle ends the save. */
    private static final class Save {
        final String handle;
        final int uid;
        final CompletableFuture<Boolean> ended = new CompletableFuture<>();
        // A timeout can arrive after this save has already left mSaves.
        volatile boolean timedOut;

        Save(String handle, int uid) {
            this.handle = handle;
            this.uid = uid;
        }
    }

    /** By document. The Mac allows one for each. Changed only under the session monitor. */
    private final Map<String, Save> mSaves = new ConcurrentHashMap<>();
    private final MacFolderWaits mWaits = new MacFolderWaits();

    // Provider callers hold the session monitor across an operation. The connection thread
    // must always be able to finish that operation, even when the Mac disconnects mid-write.
    // Only the class monitor protects publication, revocation and the pending reply.
    private Pending<?> mPending;
    /** Only recognised codes get a specific error. Keep Mac paths out of app messages. */
    private IOException mRefusal;

    /** Another handle has emptied this file and has not saved the new contents yet. */
    static final class BusyException extends IOException {
        private static final long serialVersionUID = 1L;

        BusyException() {
            super("The Mac file is being replaced.");
        }
    }

    static final class SwapUnavailableException extends IOException {
        private static final long serialVersionUID = 1L;

        SwapUnavailableException() {
            super("This Mac file can’t be replaced. Save under a new name.");
        }
    }

    private interface Decoder<T> {
        T read(JSONObject reply) throws IOException, RequestException, JSONException;
    }

    private record Pending<T>(Decoder<T> decoder, CompletableFuture<T> result) {}

    private MacFolderSession(Context context, Entry root, FileInputStream in, OutputStream out) {
        mContext = context;
        mRoot = root;
        mIn = in;
        mOut = out;
    }

    static void attach(Context context, JSONObject request, FileInputStream in, OutputStream out)
            throws IOException, RequestException, JSONException {
        Entry root = entry(request, "root");
        if (!root.directory()) {
            throw new RequestException("The shared folder must be a directory.");
        }
        MacFolderSession session = new MacFolderSession(context, root, in, out);
        GuestApplication.sharingState(context).require("Unlock Android to share a folder.");
        String ready = new JSONObject().put("v", RequestHandler.VERSION).put("ok", true).toString();
        synchronized (MacFolderSession.class) {
            if (sCurrent != null) {
                throw new RequestException("A Mac folder is already shared.");
            }
            try {
                Wire.writeReply(out, ready);
            } catch (IOException | RuntimeException ignored) {
                // Even a partial acknowledgement rules out the server's normal error reply.
                return;
            }
            sCurrent = session;
        }
        try {
            MacFolderProvider.changed(context);
            session.receive();
        } catch (IOException | RequestException | JSONException | RuntimeException
                | StackOverflowError ignored) {
            // A malformed or interrupted frame ends the stream. Never log host data.
        } finally {
            session.disconnect();
            try {
                MacFolderProvider.changed(context);
            } catch (RuntimeException ignored) {
                // The session is already revoked even if Android cannot refresh the picker.
            }
        }
    }

    static MacFolderSession current() {
        // The provider checks user access separately from the lifetime of the connection.
        return sCurrent;
    }

    private boolean unlocked() {
        return GuestApplication.sharingAllowed(mContext);
    }

    private void disconnect() {
        synchronized (MacFolderSession.class) {
            if (sCurrent != this) {
                return;
            }
            sCurrent = null;
            if (mPending != null) {
                mPending.result().complete(null);
                mPending = null;
            }
            try {
                // Wake the other direction. VsockServer owns and closes the descriptor.
                Os.shutdown(mIn.getFD(), OsConstants.SHUT_RDWR);
            } catch (IOException | ErrnoException | RuntimeException ignored) {
                // Already disconnected.
            }
        }
        mSaves.values().forEach(save -> save.ended.complete(false));
    }

    /** Keep reading even when idle so a disconnect immediately removes the root. */
    private void receive() throws IOException, RequestException, JSONException {
        while (sCurrent == this) {
            JSONObject reply = readReply();
            Pending<?> pending;
            synchronized (MacFolderSession.class) {
                pending = mPending;
            }
            if (pending == null) {
                return;
            }
            finish(pending, reply);
        }
    }

    private <T> void finish(Pending<T> pending, JSONObject reply)
            throws IOException, RequestException, JSONException {
        T value = reply == null ? null : pending.decoder().read(reply);
        synchronized (MacFolderSession.class) {
            mPending = null;
            pending.result().complete(value);
        }
    }

    /** A well-formed error ends just this operation, including a partially received listing. */
    private JSONObject readReply() throws IOException, RequestException, JSONException {
        String text = Wire.readRequest(mIn);
        JSONTokener tokens = new JSONTokener(text);
        // JSONTokener also returns zero for a literal NUL before the end of the frame.
        if (text.indexOf('\0') >= 0 || !(tokens.nextValue() instanceof JSONObject reply)
                || tokens.nextClean() != 0
                || RequestHandler.requireInteger(reply, "v") != RequestHandler.VERSION) {
            throw new IOException("Invalid Mac folder reply.");
        }
        if (!bool(reply, "ok")) {
            RequestHandler.requireString(reply, "error");
            // The caller reads this once its pending result completes.
            Object code = reply.opt("code");
            if ("busy".equals(code)) {
                mRefusal = new BusyException();
            } else if ("swapUnavailable".equals(code)) {
                mRefusal = new SwapUnavailableException();
            }
            return null;
        }
        return reply;
    }

    private <T> T call(String op, Map<String, ?> fields, Decoder<T> decoder) throws IOException {
        return call(op, fields, decoder, null, 0, 0, null);
    }

    private <T> T call(String op, Map<String, ?> fields, Decoder<T> decoder,
            byte[] data, int start, int count, BooleanSupplier cancelled) throws IOException {
        String request;
        try {
            request = new JSONObject(fields).put("v", RequestHandler.VERSION).put("op", op)
                    .toString();
        } catch (JSONException e) {
            throw new IOException("Invalid Mac folder request.");
        }
        if (request == null
                || request.getBytes(StandardCharsets.UTF_8).length > Wire.MAX_REQUEST_BYTES) {
            throw new IOException("Invalid Mac folder request size.");
        }
        // The user may have locked Android while this request waited behind another caller.
        // Releasing a proxy still needs to free its handle on the Mac.
        if (!op.equals("close") && !op.equals("abandon") && !unlocked()) {
            throw new IOException("Unlock Android to use the Mac folder.");
        }
        Pending<T> pending = new Pending<>(decoder, new CompletableFuture<>());
        synchronized (MacFolderSession.class) {
            if (sCurrent != this) {
                throw new IOException("The Mac folder is disconnected.");
            }
            // The proxy can be released or cancelled during the lock-state query above.
            if (cancelled != null && cancelled.getAsBoolean()) {
                throw new IOException("The Mac file open was cancelled.");
            }
            mRefusal = null;
            mPending = pending;
        }
        try {
            Wire.writeReply(mOut, request);
            if (data != null) {
                mOut.write(data, start, count);
                mOut.flush();
            }
        } catch (IOException | RuntimeException e) {
            disconnect();
            throw new IOException("Could not send the Mac folder request.");
        }
        T result = pending.result().join();
        if (result == null) {
            throw mRefusal != null ? mRefusal : new IOException("Mac folder operation failed.");
        }
        return result;
    }

    Entry root() {
        return mRoot;
    }

    private static String required(String value) throws IOException {
        // Avoid silently replacing an unpaired surrogate in a requested file name.
        if (value == null || value.isEmpty()
                || !StandardCharsets.UTF_8.newEncoder().canEncode(value)) {
            throw new IOException("Invalid Mac folder request field.");
        }
        return value;
    }

    synchronized Entry stat(String id) throws IOException {
        return call("stat", Map.of("id", required(id)), reply -> {
            Entry result = entry(reply, "entry");
            if (!result.id().equals(id)) {
                throw new IOException("Unexpected Mac document ID.");
            }
            return result;
        });
    }

    synchronized List<Entry> list(String id) throws IOException {
        return call("list", Map.of("id", required(id)), reply -> {
            List<Entry> entries = new ArrayList<>();
            while (reply != null) {
                if (reply.has("done") && bool(reply, "done")) {
                    if (reply.has("entry")) {
                        throw new IOException("Invalid directory listing.");
                    }
                    return entries;
                }
                entries.add(entry(reply, "entry"));
                reply = readReply();
            }
            return null;
        });
    }

    synchronized boolean child(String parent, String id) throws IOException {
        return call("child", Map.of("parent", required(parent), "id", required(id)),
                reply -> bool(reply, "child"));
    }

    /** uid is the app that asked. One app cannot use up what all of them share. */
    synchronized Entry create(String parent, String name, boolean directory, int uid)
            throws IOException {
        if (!mUsage.mayCreate(uid)) {
            throw new IOException("This app created too many Mac files.");
        }
        Entry created = call("create", Map.of("parent", required(parent), "name", required(name),
                "directory", directory), reply -> {
            Entry result = entry(reply, "entry");
            if (result.directory() != directory) {
                throw new IOException("Unexpected Mac document type.");
            }
            return result;
        });
        mUsage.created(uid);
        return created;
    }

    synchronized String open(String id, String mode, boolean truncate) throws IOException {
        // A separate op keeps older Macs from truncating during proxy setup.
        String handle = call(truncate ? "prepare" : "open",
                Map.of("id", required(id), "mode", required(mode)),
                reply -> RequestHandler.requireString(reply, "handle"));
        if (!mUsage.opened(handle)) {
            disconnect();
            throw new IOException("Duplicate Mac file handle.");
        }
        return handle;
    }

    /** Starts a save of the document by the app that opened this handle for it. */
    synchronized void truncate(String handle, String id, int uid, BooleanSupplier cancelled)
            throws IOException {
        requireHandle(handle);
        call("truncate", Map.of("handle", handle), reply -> true, null, 0, 0, cancelled);
        Save previous = mSaves.put(id, new Save(handle, uid));
        if (previous != null) {
            // The Mac can drop a draft on a refused sync before Android closes its handle.
            // A new truncate proves the previous save no longer owns the file.
            previous.ended.complete(false);
        }
        if (sCurrent != this) {
            endSave(handle, false);
        }
    }

    /**
     * Completes with true only when the Mac saved the replacement. Null if this app has
     * no save of this document worth waiting for.
     */
    synchronized CompletableFuture<Boolean> saveBy(int uid, String id) {
        Save save = mSaves.get(id);
        return save == null || save.uid != uid || save.timedOut ? null : save.ended;
    }

    /**
     * Waits for a save by this app that has just made the Mac refuse an open. Returns whether to
     * try again. A cancelled open stops waiting at once, so this never takes the session monitor.
     */
    boolean awaitSave(CompletableFuture<Boolean> ended, int uid, long nanos,
            CancellationSignal signal) {
        if (!mWaits.start(uid)) {
            return false;
        }
        List<Save> own = mSaves.values().stream().filter(save -> save.uid == uid).toList();
        CompletableFuture<Void> cancelled = new CompletableFuture<>();
        try {
            if (signal != null) {
                signal.setOnCancelListener(() -> cancelled.complete(null));
            }
            CompletableFuture.anyOf(ended, cancelled).get(nanos, TimeUnit.NANOSECONDS);
            return true;
        } catch (TimeoutException e) {
            // The app holds this file open itself. If none of its saves has ended, it may hold
            // them all. Its next open of any of them then fails at once, or a few in a row would
            // make Android call it unresponsive. If one has ended, the Mac is only slow.
            boolean closing = own.stream().anyMatch(save -> save.ended.isDone());
            own.stream().filter(save -> !closing || save.ended == ended)
                    .forEach(save -> save.timedOut = true);
            return false;
        } catch (ExecutionException e) {
            return false;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        } finally {
            if (signal != null) {
                signal.setOnCancelListener(null);
            }
            mWaits.end(uid);
        }
    }

    /** Whether closing this handle would put new contents in the original's place. */
    synchronized boolean isSaving(String handle) {
        return mSaves.values().stream().anyMatch(save -> save.handle.equals(handle));
    }

    private void endSave(String handle, boolean saved) {
        mSaves.values().removeIf(save -> {
            boolean ends = save.handle.equals(handle);
            if (ends) {
                save.ended.complete(saved);
            }
            return ends;
        });
    }

    synchronized long size(String handle) throws IOException {
        requireHandle(handle);
        return call("size", Map.of("handle", handle), MacFolderSession::fileSize);
    }

    synchronized int read(String handle, long offset, int size, byte[] data) throws IOException {
        return transfer(handle, offset, size, data, false);
    }

    synchronized int write(String handle, long offset, int size, byte[] data) throws IOException {
        return transfer(handle, offset, size, data, true);
    }

    private int transfer(String handle, long offset, int size, byte[] data, boolean write)
            throws IOException {
        requireHandle(handle);
        if (offset < 0 || size < 0 || offset > Long.MAX_VALUE - size || data == null
                || size > data.length) {
            throw new IOException("Invalid Mac file range.");
        }
        if (size == 0 && !unlocked()) {
            throw new IOException("Unlock Android to use the Mac folder.");
        }
        int total = 0;
        while (total < size) {
            int count = Math.min(size - total, Wire.MAX_REQUEST_BYTES);
            Map<String, ?> fields = Map.of(
                    "handle", handle, "offset", offset + total, "size", count);
            int actual;
            if (write) {
                actual = call("write", fields, reply -> chunkSize(reply, count),
                        data, total, count, null);
            } else {
                // A failed send can release the caller while the reader unwinds. Only the caller
                // may touch Android's reusable proxy buffer.
                byte[] chunk = call("read", fields, reply -> {
                    byte[] bytes = new byte[chunkSize(reply, count)];
                    new DataInputStream(mIn).readFully(bytes);
                    return bytes;
                });
                actual = chunk.length;
                System.arraycopy(chunk, 0, data, total, actual);
            }
            total += actual;
            // The proxy treats a short read as end of file. Only an empty host read proves that.
            if (actual == 0 || write && actual < count) {
                break;
            }
        }
        return total;
    }

    private static int chunkSize(JSONObject reply, int requested) throws RequestException {
        long length = fileSize(reply);
        if (length > requested) {
            throw new RequestException("Invalid Mac file chunk size.");
        }
        return (int) length;
    }

    /** Keep both writes on the caller's thread, before endSave wakes a queued open. */
    private void save(String op, String handle) throws IOException {
        String receipt = call(op, Map.of("handle", handle, "confirm", true), reply ->
                reply.has("receipt")
                        ? required(RequestHandler.requireString(reply, "receipt")) : "");
        if (!receipt.isEmpty() && sCurrent == this) {
            try {
                Wire.writeReply(mOut, new JSONObject().put("v", RequestHandler.VERSION)
                        .put("receipt", receipt).toString());
            } catch (IOException | JSONException | RuntimeException e) {
                disconnect();
                throw new IOException("Could not confirm the Mac file save.");
            }
        }
        if (sCurrent != this) {
            throw new IOException("The Mac folder is disconnected.");
        }
    }

    synchronized void sync(String handle) throws IOException {
        requireHandle(handle);
        save("sync", handle);
        endSave(handle, true);
    }

    /** Also saves the new contents of a file that this handle was replacing. */
    synchronized void close(String handle) throws IOException {
        requireHandle(handle);
        mUsage.closed(handle);
        boolean saved = false;
        try {
            save("close", handle);
            saved = true;
        } finally {
            endSave(handle, saved);
        }
    }

    /** Closes without saving. The Mac keeps the original of a file that was being replaced. */
    synchronized void abandon(String handle) throws IOException {
        requireHandle(handle);
        mUsage.closed(handle);
        try {
            call("abandon", Map.of("handle", handle), reply -> true);
        } finally {
            endSave(handle, false);
        }
    }

    private void requireHandle(String handle) throws IOException {
        if (sCurrent != this || !mUsage.isOpen(handle)) {
            throw new IOException("The Mac file is closed.");
        }
    }

    private static Entry entry(JSONObject reply, String key) throws RequestException {
        if (!(reply.opt(key) instanceof JSONObject object)) {
            throw new RequestException("Missing Mac folder entry.");
        }
        return new Entry(RequestHandler.requireString(object, "id"),
                RequestHandler.requireString(object, "name"), bool(object, "directory"),
                fileSize(object), RequestHandler.requireInteger(object, "modified"),
                bool(object, "writable"));
    }

    private static long fileSize(JSONObject object) throws RequestException {
        long size = RequestHandler.requireInteger(object, "size");
        if (size < 0) {
            throw new RequestException("Invalid Mac file size.");
        }
        return size;
    }

    private static boolean bool(JSONObject object, String key) throws RequestException {
        if (object.opt(key) instanceof Boolean value) {
            return value;
        }
        throw new RequestException(key + " must be a boolean");
    }
}
