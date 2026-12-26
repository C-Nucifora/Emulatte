package org.local.emulatte.guest;

import android.app.Presentation;
import android.content.Context;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.Image;
import android.media.ImageReader;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.PopupWindow;

import java.nio.ByteBuffer;

/** Exercise Android's global sensitive-window block on a private display with no app pixels. */
final class CaptureProbe {
    private static final int SIZE = 128;
    private final CaptureSession mSession;
    private final Wire.AccessCheck mCheck;
    private final Wire.AccessCheck mCreateMirror;
    private RequestException mFailure;
    private CaptureSession.Probe mStage = CaptureSession.Probe.INITIAL;

    CaptureProbe(CaptureSession session, Wire.AccessCheck check, Wire.AccessCheck createMirror) {
        mSession = session;
        mCheck = check;
        mCreateMirror = createMirror;
    }

    void verify(Context context, DisplayManager manager) throws RequestException {
        // This connection has its own thread. Never wait for a display on the app's main thread.
        Looper.prepare();
        Handler handler = new Handler(Looper.myLooper());
        try (ImageReader reader = ImageReader.newInstance(SIZE, SIZE, PixelFormat.RGBA_8888, 2)) {
            mSession.trace.step("probe_reader_created");
            VirtualDisplay test = manager.createVirtualDisplay("Emulatte redaction check",
                    SIZE, SIZE, 160, reader.getSurface(),
                    DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY);
            if (test == null) throw mSession.trace.unavailable("private_display_null");
            try {
                Display display = test.getDisplay();
                mSession.trace.step("private_display_created", "id=" + display.getDisplayId()
                        + " flags=" + display.getFlags() + " state=" + display.getState());
                if ((display.getFlags() & (Display.FLAG_PRIVATE | Display.FLAG_SECURE))
                        != Display.FLAG_PRIVATE) {
                    throw mSession.trace.unavailable("private_flags");
                }
                show(context, display, reader, handler);
            } finally {
                test.release();
            }
        } finally {
            handler.getLooper().quit();
        }
        if (mFailure != null) throw mFailure;
        if (mStage != CaptureSession.Probe.VERIFIED) throw mSession.trace.unavailable("probe_ended");
    }

    private void show(Context context, Display display, ImageReader reader, Handler handler) {
        Presentation background = new Presentation(context, display,
                android.R.style.Theme_Material_NoActionBar_Fullscreen);
        background.getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE);
        background.getWindow().setWindowAnimations(0);
        View green = new View(background.getContext());
        green.setBackgroundColor(Color.GREEN);
        background.setContentView(green);
        FrameLayout yellow = new FrameLayout(background.getContext());
        yellow.setBackgroundColor(Color.YELLOW);
        View marker = new View(yellow.getContext());
        marker.setBackgroundColor(Color.BLUE);
        yellow.addView(marker, new FrameLayout.LayoutParams(SIZE / 16, SIZE / 2, Gravity.LEFT));
        // A separate window token lets Android hide the panel and leave both strips visible.
        PopupWindow panel = new PopupWindow(yellow, SIZE / 2, SIZE / 2);
        panel.setAnimationStyle(0);
        panel.setTouchable(false);
        try {
            background.show();
            mSession.trace.step("background_shown");
            green.post(() -> {
                panel.showAtLocation(green, Gravity.CENTER, 0, 0);
                mSession.trace.step("panel_shown", "showing=" + panel.isShowing());
            });
            reader.setOnImageAvailableListener(r -> observe(r, yellow, marker), handler);
            handler.post(new Runnable() {
                @Override
                public void run() {
                    try {
                        mCheck.check();
                        handler.postDelayed(this, CaptureSession.CHECK_MS);
                    } catch (RequestException e) {
                        mFailure = e;
                        handler.getLooper().quit();
                    }
                }
            });
            Looper.loop();
        } finally {
            try {
                panel.dismiss();
            } finally {
                background.dismiss();
            }
        }
    }

    private void observe(ImageReader reader, View panel, View marker) {
        try (Image image = reader.acquireLatestImage()) {
            if (image == null) return;
            ByteBuffer pixels = CaptureMirror.pixels(mSession, image, SIZE, SIZE);
            mSession.trace.probeFrame(pixels, SIZE, image.getTimestamp(), mStage);
            CaptureSession.Probe stage = mSession.observe(pixels, SIZE);
            if (stage == mStage) return;
            mStage = stage;
            switch (stage) {
                case SENSITIVE -> {
                    mSession.trace.step("marked_yellow", "width=" + panel.getWidth()
                            + " height=" + panel.getHeight() + " shown=" + panel.isShown());
                    panel.setContentSensitivity(View.CONTENT_SENSITIVITY_SENSITIVE);
                    mSession.trace.step("sensitivity_set");
                    marker.setVisibility(View.INVISIBLE);
                    mSession.trace.step("marker_hidden");
                }
                case MIRROR -> mCreateMirror.check();
                case VERIFIED -> {
                    mSession.trace.step("panel_black");
                    Looper.myLooper().quit();
                }
                default -> throw CaptureSession.unavailable();
            }
        } catch (RequestException e) {
            mFailure = e;
            Looper.myLooper().quit();
        }
    }
}
