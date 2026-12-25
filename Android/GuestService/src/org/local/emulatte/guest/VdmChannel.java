package org.local.emulatte.guest;

import android.content.Context;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;

/** Keeps the experimental streams on the guest's existing framing and lock checks. */
public final class VdmChannel {
    private final Context mContext;
    private final FileInputStream mIn;
    private final OutputStream mOut;

    VdmChannel(Context context, FileInputStream in, OutputStream out) {
        mContext = context;
        mIn = in;
        mOut = out;
    }

    public boolean unlocked() {
        return GuestApplication.sharingAllowed(mContext);
    }

    public FileDescriptor socket() throws IOException {
        return mIn.getFD();
    }

    public void stop() {
        try {
            Os.shutdown(socket(), OsConstants.SHUT_RDWR);
        } catch (IOException | ErrnoException ignored) {
            // The connection thread owns the descriptor and may already have closed it.
        }
    }

    public JSONObject read() throws IOException {
        try {
            JSONTokener tokens = new JSONTokener(Wire.readRequest(mIn));
            if (tokens.nextValue() instanceof JSONObject message && tokens.nextClean() == 0
                    && RequestHandler.requireInteger(message, "v") == RequestHandler.VERSION) {
                return message;
            }
        } catch (RequestException | JSONException ignored) {
            // Never echo input events or JSON parser diagnostics.
        }
        throw new IOException("invalid VDM message");
    }

    public synchronized void send(JSONObject message) throws IOException, JSONException {
        if (!unlocked()) {
            throw new IOException("Android locked");
        }
        Wire.writeReply(mOut, message.put("v", RequestHandler.VERSION)
                .put("ok", !message.has("error")).toString());
    }

    /**
     * Tells the host why a stream cannot start. The reply carries no Android content, so it
     * is sent even while locked. A silent close would look like a crash.
     */
    public synchronized void refuse(String error) throws IOException, JSONException {
        Wire.writeReply(mOut, new JSONObject().put("v", RequestHandler.VERSION)
                .put("ok", false).put("error", error).toString());
    }

    public void writePixels(byte[] bytes, int length) throws IOException {
        if (!unlocked()) {
            throw new IOException("Android locked");
        }
        mOut.write(bytes, 0, length);
    }
}
