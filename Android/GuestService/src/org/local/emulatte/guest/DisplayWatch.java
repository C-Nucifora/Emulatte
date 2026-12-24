package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.os.Handler;
import android.os.Looper;
import android.os.MessageQueue;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;

/** Run display callbacks and disconnect handling on this connection's thread. */
final class DisplayWatch implements DisplayManager.DisplayListener {
    private final Displays mDisplays;
    private final OutputStream mOut;
    private String mPrevious;

    private DisplayWatch(Displays displays, OutputStream out) {
        mDisplays = displays;
        mOut = out;
    }

    static void stream(Context context, Displays displays, FileInputStream in, OutputStream out)
            throws IOException, RequestException {
        FileDescriptor fd = in.getFD();
        try {
            int flags = Os.fcntlInt(fd, OsConstants.F_GETFL, 0);
            Os.fcntlInt(fd, OsConstants.F_SETFL, flags | OsConstants.O_NONBLOCK);
        } catch (ErrnoException e) {
            throw new RequestException("Could not prepare the display connection.");
        }

        DisplayManager manager = context.getSystemService(DisplayManager.class);
        DisplayWatch watch = new DisplayWatch(displays, out);
        Looper.prepare();
        Looper loop = Looper.myLooper();
        MessageQueue queue = Looper.myQueue();
        queue.addOnFileDescriptorEventListener(fd,
                MessageQueue.OnFileDescriptorEventListener.EVENT_INPUT, (socket, events) -> {
                    // EOF, an error or any further input ends the watch.
                    loop.quit();
                    return 0;
                });
        try {
            manager.registerDisplayListener(watch, new Handler(loop));
            watch.send();
            Looper.loop();
        } finally {
            manager.unregisterDisplayListener(watch);
            loop.quit();
        }
    }

    private void send() {
        try {
            JSONObject reply = new JSONObject().put("v", RequestHandler.VERSION)
                    .put("ok", true).put("event", "displays");
            mDisplays.list(reply);
            String snapshot = reply.toString();
            if (!snapshot.equals(mPrevious)) {
                Wire.writeReply(mOut, snapshot);
                mPrevious = snapshot;
            }
        } catch (IOException | JSONException e) {
            // A partial frame cannot be followed by an error reply.
            Looper.myLooper().quit();
        }
    }

    @Override
    public void onDisplayAdded(int id) { send(); }

    @Override
    public void onDisplayChanged(int id) { send(); }

    @Override
    public void onDisplayRemoved(int id) { send(); }
}
