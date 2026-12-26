package org.local.emulatte.guest;

import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.PersistableBundle;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileInputStream;
import java.io.IOException;
import java.util.function.BooleanSupplier;

/**
 * Streams new non-sensitive plain-text clips while the host holds an open clipboard.watch.
 *
 * <p>Uses {@link ClipboardManager#addPrimaryClipChangedListener}, which ClipboardService delivers
 * in the background when the caller holds {@code android.permission.READ_CLIPBOARD_IN_BACKGROUND}.
 */
final class ClipboardWatch {
    private static final long IDLE_POLL_MS = 1_000;
    /** Ends a watch whose Mac has stopped reading, because only one can run. */
    private static final int WRITE_TIMEOUT_MS = 5_000;

    private static final Object sLock = new Object();
    private static boolean sActive;

    private ClipboardWatch() {}

    static void watch(Context context, FileInputStream in)
            throws IOException, RequestException, JSONException {
        ClipboardManager clipboard = context.getSystemService(ClipboardManager.class);
        if (clipboard == null) {
            throw new RequestException("Android clipboard service is unavailable.");
        }

        StructPollfd socket = new StructPollfd();
        socket.fd = in.getFD();
        socket.events = (short) OsConstants.POLLIN;

        synchronized (sLock) {
            if (sActive) {
                throw new RequestException("A clipboard watch is already active.", "busy");
            }
            sActive = true;
        }

        ClipboardFilter filter = new ClipboardFilter();
        BroadcastReceiver lockReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context receiverContext, Intent intent) {
                String action = intent.getAction();
                if (Intent.ACTION_USER_PRESENT.equals(action)
                        || Intent.ACTION_USER_FOREGROUND.equals(action)) {
                    filter.setUnlockedPendingBaseline();
                } else {
                    filter.setLocked();
                }
            }
        };
        ClipboardManager.OnPrimaryClipChangedListener listener = filter::clipChanged;

        boolean receiverRegistered = false;
        boolean listenerRegistered = false;
        boolean readySent = false;
        try {
            IntentFilter transitions = new IntentFilter(Intent.ACTION_SCREEN_OFF);
            transitions.addAction(Intent.ACTION_USER_PRESENT);
            transitions.addAction(Intent.ACTION_USER_BACKGROUND);
            transitions.addAction(Intent.ACTION_USER_FOREGROUND);
            context.registerReceiver(lockReceiver, transitions, Context.RECEIVER_NOT_EXPORTED);
            receiverRegistered = true;

            clipboard.addPrimaryClipChangedListener(listener);
            listenerRegistered = true;

            if (GuestApplication.sharingAllowed(context)) {
                filter.setUnlockedPendingBaseline();
                baseline(context, clipboard, filter, filter.beginPoll());
            }

            int flags = Os.fcntlInt(socket.fd, OsConstants.F_GETFL, 0);
            Os.fcntlInt(socket.fd, OsConstants.F_SETFL, flags | OsConstants.O_NONBLOCK);
            readySent = true;
            send(socket, event("ready"), () -> true);
            stream(context, clipboard, filter, new StructPollfd[] {socket});
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | ErrnoException ignored) {
            if (!readySent) {
                throw new RequestException("Could not prepare the clipboard connection.");
            }
            // A closed or timed-out socket may hold a partial frame. Never append an error reply.
        } catch (RuntimeException e) {
            if (!readySent) {
                throw new RequestException("Android could not start the clipboard watch.");
            }
            try {
                send(socket, event("disconnected"), () -> true);
            } catch (IOException | JSONException ignored) {
                // Best effort before closing.
            }
        } finally {
            filter.close();
            if (listenerRegistered) {
                try {
                    clipboard.removePrimaryClipChangedListener(listener);
                } catch (RuntimeException ignored) {
                    // Service cleanup must still release the active slot.
                }
            }
            if (receiverRegistered) {
                try {
                    context.unregisterReceiver(lockReceiver);
                } catch (RuntimeException ignored) {
                    // Receiver was already torn down.
                }
            }
            synchronized (sLock) {
                sActive = false;
            }
        }
    }

    private static void stream(Context context, ClipboardManager clipboard,
            ClipboardFilter filter, StructPollfd[] socket)
            throws IOException, ErrnoException, InterruptedException, JSONException {
        while (!filter.closed()) {
            // The protocol allows no more host input, including a half-close.
            if (pollDisconnected(socket)) {
                return;
            }
            boolean active = GuestApplication.sharingAllowed(context);
            if (!active) {
                filter.setLocked();
            } else {
                if (!filter.isUnlocked()) {
                    filter.setUnlockedPendingBaseline();
                }
                ClipboardFilter.Poll poll = filter.beginPoll();
                if (poll.needsBaseline()) {
                    baseline(context, clipboard, filter, poll);
                } else if (poll.dirty()) {
                    handleChange(context, clipboard, filter, poll, socket[0]);
                }
            }
            filter.awaitWork(IDLE_POLL_MS);
        }
    }

    private static boolean pollDisconnected(StructPollfd[] socket) throws ErrnoException {
        while (true) {
            try {
                return Os.poll(socket, 0) != 0;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) {
                    throw e;
                }
            }
        }
    }

    private static void handleChange(Context context, ClipboardManager clipboard,
            ClipboardFilter filter, ClipboardFilter.Poll poll, StructPollfd socket)
            throws IOException, JSONException {
        ClipDescription description;
        try {
            description = clipboard.getPrimaryClipDescription();
        } catch (RuntimeException ignored) {
            // Never log or echo clipboard exceptions, which could carry clip metadata.
            return;
        }
        if (description == null) {
            filter.recordSkipped(poll.generation(), 0);
            return;
        }
        long descriptionTimestamp = description.getTimestamp();
        if (ClipboardFilter.isDuplicateTimestamp(descriptionTimestamp, poll.lastTimestamp())) {
            return;
        }
        if (!descriptionAllowed(description)) {
            filter.recordSkipped(poll.generation(), descriptionTimestamp);
            return;
        }
        if (!GuestApplication.sharingAllowed(context)) {
            filter.setLocked();
            return;
        }

        ClipData clip;
        try {
            clip = clipboard.getPrimaryClip();
        } catch (RuntimeException ignored) {
            return;
        }
        if (clip == null) {
            filter.recordSkipped(poll.generation(), descriptionTimestamp);
            return;
        }
        ClipDescription clipDescription = clip.getDescription();
        long clipTimestamp = clipDescription != null
                ? clipDescription.getTimestamp() : descriptionTimestamp;
        String text = extractEligibleText(clip);
        if (text == null) {
            filter.recordSkipped(poll.generation(), clipTimestamp);
            return;
        }

        boolean stillAllowed = GuestApplication.sharingAllowed(context);
        long seq = filter.commit(poll.generation(), clipTimestamp, stillAllowed);
        if (seq > 0) {
            send(socket, event("changed").put("seq", seq).put("text", text),
                    () -> GuestApplication.sharingAllowed(context)
                            && filter.canSend(poll.generation()));
        }
    }

    private static void send(StructPollfd socket, JSONObject event, BooleanSupplier allowed)
            throws IOException {
        StructPollfd write = new StructPollfd();
        write.fd = socket.fd;
        write.events = (short) (OsConstants.POLLIN | OsConstants.POLLOUT);
        StructPollfd[] pending = {write};
        Wire.writeTimedReply(event.toString(), WRITE_TIMEOUT_MS, SystemClock::elapsedRealtime,
                (data, offset, remaining) -> {
                    try {
                        if (Os.poll(pending, remaining) == 0
                                || write.revents != OsConstants.POLLOUT
                                || !allowed.getAsBoolean()) {
                            throw new IOException("clipboard watch ended");
                        }
                        return Os.write(write.fd, data, offset, data.length - offset);
                    } catch (ErrnoException e) {
                        if (e.errno == OsConstants.EINTR || e.errno == OsConstants.EAGAIN) {
                            return 0;
                        }
                        throw new IOException(e);
                    }
                });
    }

    private static void baseline(Context context, ClipboardManager clipboard,
            ClipboardFilter filter, ClipboardFilter.Poll poll) {
        // A failed read must end the watch. Treating it as an empty clipboard would let
        // a delayed classification callback export the clip that was already there.
        ClipDescription description = clipboard.getPrimaryClipDescription();
        if (GuestApplication.sharingAllowed(context)) {
            filter.finishBaseline(poll.generation(),
                    description == null ? 0 : description.getTimestamp());
        } else {
            filter.setLocked();
        }
    }

    private static boolean descriptionAllowed(ClipDescription description) {
        int mimeCount = description.getMimeTypeCount();
        String firstMime = mimeCount > 0 ? description.getMimeType(0) : null;
        PersistableBundle extras = description.getExtras();
        boolean sensitive = extras != null
                && extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE);
        return ClipboardFilter.descriptionAllowed(mimeCount, firstMime, sensitive);
    }

    private static String extractEligibleText(ClipData clip) {
        ClipDescription description = clip.getDescription();
        if (description == null) {
            return null;
        }
        int itemCount = clip.getItemCount();
        if (itemCount != 1) {
            return null;
        }
        ClipData.Item item = clip.getItemAt(0);
        int mimeCount = description.getMimeTypeCount();
        String firstMime = mimeCount > 0 ? description.getMimeType(0) : null;
        PersistableBundle extras = description.getExtras();
        boolean sensitive = extras != null
                && extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE);
        // Never coerce URIs or intents to text; that can open a content provider.
        return ClipboardFilter.eligibleText(
                mimeCount, firstMime, sensitive, itemCount,
                item.getUri() != null, item.getIntent() != null,
                item.getIntentSender() != null, item.getHtmlText() != null,
                item.getText());
    }

    private static JSONObject event(String name) throws JSONException {
        return new JSONObject()
                .put("v", RequestHandler.VERSION)
                .put("ok", true)
                .put("event", name);
    }
}
