package org.local.emulatte.guest;

import java.lang.reflect.InvocationTargetException;
import java.nio.ByteBuffer;
import java.util.function.Consumer;

/** Development startup evidence only. Never sample the source image or log session tokens. */
final class CaptureTrace {
    private final Consumer<String> mSink;
    private String mLast = "none";
    private String mReason;
    private int mFrames;

    CaptureTrace(Consumer<String> sink) {
        mSink = sink;
    }

    void step(String name) {
        step(name, "");
    }

    void step(String name, String detail) {
        if (mSink == null) return;
        mLast = name;
        emit("step=" + name + (detail.isEmpty() ? "" : " " + detail));
    }

    void probeFrame(ByteBuffer pixels, int size, long imageTime, CaptureSession.Probe stage) {
        if (mSink == null) return;
        emit("sample=" + ++mFrames + " image_ns=" + imageTime + " stage=" + stage
                + " left=" + colour(pixels, size, 2, 3) + " edge=" + colour(pixels, size, 4, 5)
                + " centre=" + colour(pixels, size, 5, 11) + " right=" + colour(pixels, size, 13, 14));
    }

    private static String colour(ByteBuffer pixels, int size, int left, int right) {
        int rgb = CaptureSession.region(pixels, size, left, right);
        return rgb < 0 ? "mixed" : Integer.toHexString(0x1000000 | rgb).substring(1);
    }

    RequestException unavailable(String reason) {
        mReason = reason;
        return CaptureSession.unavailable();
    }

    void failed(Throwable error) {
        if (mSink == null || mLast.equals("first_frame_sent")) return;
        Throwable cause = error instanceof InvocationTargetException && error.getCause() != null
                ? error.getCause() : error;
        String reason = mReason;
        if (reason == null) {
            reason = error instanceof RequestException e ? e.getCode() : "exception";
        }
        String site = guestFrame(cause);
        if (site == null && cause != error) site = guestFrame(error);
        emit("failed after=" + mLast + " reason=" + reason + " samples=" + mFrames
                + " type=" + cause.getClass().getSimpleName() + " at=" + (site == null ? "unknown" : site)
                + " message=" + message(cause.getMessage()));
    }

    private static String guestFrame(Throwable error) {
        for (StackTraceElement frame : error.getStackTrace()) {
            if (frame.getClassName().startsWith("org.local.emulatte.guest.")) {
                return frame.getClassName() + "." + frame.getMethodName() + ":" + frame.getLineNumber();
            }
        }
        return null;
    }

    // Logcat and the lab reader both treat newlines as record boundaries.
    private static String message(String text) {
        if (text == null) return "null";
        return "\"" + text.replace("\\", "\\\\").replace("\"", "\\\"")
                .replace("\r", "\\r").replace("\n", "\\n").replace("\0", "\\0") + "\"";
    }

    private void emit(String fields) {
        mSink.accept("ns=" + System.nanoTime() + " source=guest " + fields);
    }
}
