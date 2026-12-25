package org.local.emulatte.guest.vdm;

import static org.local.emulatte.guest.vdm.Protocol.number;
import static org.local.emulatte.guest.vdm.Protocol.string;

import android.os.ParcelFileDescriptor;
import android.view.Surface;

import org.json.JSONException;
import org.json.JSONObject;
import org.local.emulatte.guest.VdmChannel;

import java.io.IOException;

final class FrameStream implements AutoCloseable {
    private final long mWindow;
    private final long mGeneration;
    private final Geometry mSize;
    private final boolean mCpu;
    private final FrameLease mLease;
    private final long mReader;
    final Surface surface;

    FrameStream(long window, long generation, Geometry size, boolean cpu) {
        System.loadLibrary("player_vdm_jni");
        mWindow = window;
        mGeneration = generation;
        mSize = size;
        mCpu = cpu;
        mLease = new FrameLease(window, generation);
        mReader = create(size.width(), size.height(), cpu);
        if (mReader == 0) {
            throw new IllegalStateException("could not create image reader");
        }
        try {
            surface = getSurface(mReader);
            if (surface == null) {
                throw new IllegalStateException("missing image reader surface");
            }
        } catch (Throwable failure) {
            destroy(mReader);
            throw failure;
        }
    }

    void serve(VdmChannel channel, long generation) throws IOException, JSONException {
        try {
            mLease.attach(generation);
        } catch (IllegalArgumentException e) {
            channel.send(new JSONObject().put("error", "stale or busy frame stream"));
            return;
        }
        try (ParcelFileDescriptor socket = ParcelFileDescriptor.dup(channel.socket())) {
            channel.send(header().put("event", "ready"));
            byte[] chunk = mCpu ? new byte[(int) Math.min(1 << 20, mSize.bytes())] : null;
            while (true) {
                long handle = acquire(mReader, socket.getFd());
                if (handle == -1) {
                    return;
                }
                if (handle < 0) {
                    channel.send(header().put("error", "frame acquisition failed")
                            .put("code", handle));
                    return;
                }
                try {
                    long sequence = mLease.publish();
                    if (sequence == 0) {
                        return;
                    }
                    channel.send(header().put("event", "FRAME").put("sequence", sequence)
                            .put("resource", handle).put("width", mSize.width())
                            .put("height", mSize.height()).put("format", "RGBA8888")
                            .put("bytes", mCpu ? mSize.bytes() : 0));
                    if (mCpu) {
                        for (long offset = 0; offset < mSize.bytes(); offset += chunk.length) {
                            int count = (int) Math.min(chunk.length, mSize.bytes() - offset);
                            copyPixels(mReader, offset, chunk, count);
                            channel.writePixels(chunk, count);
                        }
                    }
                    JSONObject ack;
                    do {
                        ack = channel.read();
                        if (!"vdm.release".equals(string(ack, "op"))) {
                            throw new IOException("expected vdm.release");
                        }
                    } while (!mLease.release(number(ack, "window"), number(ack, "generation"),
                            number(ack, "sequence")));
                } finally {
                    release(mReader);
                }
            }
        } finally {
            if (mLease.detach()) {
                destroy(mReader);
            }
        }
    }

    private JSONObject header() throws JSONException {
        return Protocol.window(mWindow, mGeneration);
    }

    @Override
    public void close() {
        surface.release();
        // Keep detach from destroying the reader until the native wake completes.
        synchronized (mLease) {
            switch (mLease.retire()) {
                case DESTROY -> destroy(mReader);
                case WAKE -> retire(mReader);
                case NONE -> { }
            }
        }
    }

    private static native long create(int width, int height, boolean cpu);
    private static native Surface getSurface(long reader);
    private static native long acquire(long reader, int socket);
    private static native void copyPixels(long reader, long offset, byte[] bytes, int length);
    private static native void release(long reader);
    private static native void retire(long reader);
    private static native void destroy(long reader);
}
