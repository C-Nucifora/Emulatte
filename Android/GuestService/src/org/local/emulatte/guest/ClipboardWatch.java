package org.local.emulatte.guest;

import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.PersistableBundle;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.system.StructTimeval;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;

/**
 * Streams new non-sensitive plain-text clips while the host holds an open clipboard.watch.
 *
 * <p>Uses {@link ClipboardManager#addPrimaryClipChangedListener}, which ClipboardService delivers
 * in the background when the caller holds {@code android.permission.READ_CLIPBOARD_IN_BACKGROUND}.
 */
final class ClipboardWatch {
    private static final long IDLE_POLL_MS = 1_000;
    private static final long WRITE_TIMEOUT_MS = 5_000;

    private static final Object sLock = new Object();
    private static boolean sActive;

    private ClipboardWatch() {}

    static void watch(Context context, FileInputStream in, OutputStream out)
            throws IOException, RequestException, JSONException {
        ClipboardManager clipboard = context.getSystemService(ClipboardManager.class);
        if (clipboard == null) {
            throw new RequestException("Android clipboard service is unavailable.");
        }

        StructPollfd socket = new StructPollfd();
        socket.fd = in.getFD();
        socket.events = (short) OsConstants.POLLIN;
        try {
            // Bound stalled writes without O_NONBLOCK so frames up to MAX_TEXT_BYTES write whole.
            Os.setsockoptTimeval(socket.fd, OsConstants.SOL_SOCKET, OsConstants.SO_SNDTIMEO,
                    StructTimeval.fromMillis(WRITE_TIMEOUT_MS));
        } catch (ErrnoException e) {
            throw new RequestException("Could not prepare the clipboard connection.");
        }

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

            boolean active = GuestApplication.sharingAllowed(context);
            long initialTimestamp = active ? currentTimestamp(clipboard) : 0;
            if (active && !GuestApplication.sharingAllowed(context)) {
                active = false;
                initialTimestamp = 0;
            }
            filter.reset(active, initialTimestamp);

            readySent = true;
            Wire.writeReply(out, event("ready").toString());
            stream(context, clipboard, filter, new StructPollfd[] {socket}, out);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | ErrnoException ignored) {
            // A closed or timed-out socket may hold a partial frame. Never append an error reply.
        } catch (RuntimeException e) {
            if (!readySent) {
                throw new RequestException("Android could not start the clipboard watch.");
            }
            try {
                Wire.writeReply(out, event("disconnected").toString());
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
            ClipboardFilter filter, StructPollfd[] socket, OutputStream out)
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
                    long timestamp = currentTimestamp(clipboard);
                    if (GuestApplication.sharingAllowed(context)) {
                        filter.finishBaseline(poll.generation(), timestamp);
                    } else {
                        filter.setLocked();
                    }
                } else if (poll.dirty()) {
                    handleChange(context, clipboard, filter, poll, out);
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
            ClipboardFilter filter, ClipboardFilter.Poll poll, OutputStream out)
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
            Wire.writeReply(out, event("changed")
                    .put("seq", seq)
                    .put("text", text)
                    .toString());
        }
    }

    private static long currentTimestamp(ClipboardManager clipboard) {
        try {
            ClipDescription description = clipboard.getPrimaryClipDescription();
            return description == null ? 0 : description.getTimestamp();
        } catch (RuntimeException ignored) {
            return 0;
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
