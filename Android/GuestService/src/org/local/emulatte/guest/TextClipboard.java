package org.local.emulatte.guest;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.os.PersistableBundle;
import android.system.ErrnoException;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.text.TextUtils;

import java.io.FileDescriptor;
import java.util.UUID;

/** A single transfer initiated by the user. Never listens for clipboard changes. */
final class TextClipboard {
    private static final String TOKEN = "org.local.emulatte.guest.transfer";
    private final ClipboardManager mClipboard;
    private final Context mContext;
    private long mLastSubmittedOrder;

    TextClipboard(Context context) {
        mClipboard = context.getSystemService(ClipboardManager.class);
        mContext = context;
    }

    private void requireUnlocked() throws RequestException {
        GuestApplication.sharingState(mContext).require("Unlock Android to transfer text.");
    }

    String read() throws RequestException {
        try {
            requireUnlocked();
            ClipData clip = mClipboard.getPrimaryClip();
            if (clip != null && clip.getItemCount() == 1) {
                ClipDescription description = clip.getDescription();
                PersistableBundle extras = description.getExtras();
                ClipData.Item item = clip.getItemAt(0);
                // Do not coerce URIs or intents to text. That could open a content provider.
                if (description.getMimeTypeCount() == 1
                        && ClipDescription.MIMETYPE_TEXT_PLAIN.equals(description.getMimeType(0))
                        && (extras == null || !extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE))
                        && item.getUri() == null && item.getIntent() == null
                        && item.getIntentSender() == null && item.getHtmlText() == null
                        && !TextUtils.isEmpty(item.getText())) {
                    String text = item.getText().toString();
                    requireUnlocked();
                    return text;
                }
            }
        } catch (RuntimeException ignored) {
            // Clipboard and Binder failures must not expose the content in logs or replies.
        }
        throw new RequestException("Copy a single plain text item in Android first. "
                + "Sensitive items cannot be exported.");
    }

    // The manager and launchers share this clipboard. A second Mac write
    // must not replace the first token before Android confirms it.
    synchronized void write(String text, FileDescriptor connection, long order)
            throws RequestException {
        try {
            requireUnlocked();
            if (order <= mLastSubmittedOrder) {
                throw new RequestException("The clipboard transfer is out of date.");
            }
            String token = UUID.randomUUID().toString();
            ClipData clip = ClipData.newPlainText("Mac", text);
            PersistableBundle extras = new PersistableBundle();
            extras.putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true);
            extras.putString(TOKEN, token);
            clip.getDescription().setExtras(extras);
            // The caller may have timed out while waiting for this lock. No bytes follow the text.
            StructPollfd socket = new StructPollfd();
            socket.fd = connection;
            socket.events = (short) OsConstants.POLLIN;
            if (!connection.valid()
                    || VsockServer.pollDisconnected(new StructPollfd[] {socket})) {
                throw new RequestException("The clipboard connection ended unexpectedly.");
            }
            // Android can apply the clip even if the call or the confirmation fails.
            // In either case an earlier worker must not put the old clip back.
            mLastSubmittedOrder = order;
            mClipboard.setPrimaryClip(clip);
            // AppOps may silently reject a write. Do not read the text back to check it.
            ClipDescription current = mClipboard.getPrimaryClipDescription();
            if (current != null && current.getExtras() != null
                    && token.equals(current.getExtras().getString(TOKEN))) {
                return;
            }
        } catch (ErrnoException | RuntimeException ignored) {
            // Keep potentially sensitive content out of the error path.
        }
        throw new RequestException("Android could not confirm the clipboard transfer.");
    }
}
