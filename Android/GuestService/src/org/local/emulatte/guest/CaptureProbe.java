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
import android.widget.PopupWindow;

/** Exercise Android's global sensitive-window block on a private display with no app pixels. */
final class CaptureProbe {
    private static final int SIZE = 128;
    private final CaptureSession mSession;
    private final Wire.AccessCheck mCheck;
    private RequestException mFailure;

    CaptureProbe(CaptureSession session, Wire.AccessCheck check) {
        mSession = session;
        mCheck = check;
    }

    void verify(Context context, DisplayManager manager) throws RequestException {
        // This connection has its own thread. Never wait for a display on the app's main thread.
        Looper.prepare();
        Handler handler = new Handler(Looper.myLooper());
        try (ImageReader reader = ImageReader.newInstance(SIZE, SIZE, PixelFormat.RGBA_8888, 2)) {
            VirtualDisplay test = manager.createVirtualDisplay("Emulatte redaction check",
                    SIZE, SIZE, 160, reader.getSurface(),
                    DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY);
            if (test == null) throw CaptureSession.unavailable();
            try {
                Display display = test.getDisplay();
                if ((display.getFlags() & (Display.FLAG_PRIVATE | Display.FLAG_SECURE))
                        != Display.FLAG_PRIVATE) {
                    throw CaptureSession.unavailable();
                }
                show(context, display, reader, handler);
            } finally {
                test.release();
            }
        } finally {
            handler.getLooper().quit();
        }
        if (mFailure != null) throw mFailure;
        if (!mSession.protectedContent()) throw CaptureSession.unavailable();
    }

    private void show(Context context, Display display, ImageReader reader, Handler handler) {
        Presentation background = new Presentation(context, display,
                android.R.style.Theme_Material_NoActionBar_Fullscreen);
        background.getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE);
        background.getWindow().setWindowAnimations(0);
        View green = new View(background.getContext());
        green.setBackgroundColor(Color.GREEN);
        background.setContentView(green);
        View yellow = new View(background.getContext());
        yellow.setBackgroundColor(Color.YELLOW);
        // A separate window token lets Android hide the panel and leave both strips visible.
        PopupWindow panel = new PopupWindow(yellow, SIZE / 2, SIZE / 2);
        panel.setAnimationStyle(0);
        panel.setTouchable(false);
        try {
            background.show();
            green.post(() -> panel.showAtLocation(green, Gravity.CENTER, 0, 0));
            reader.setOnImageAvailableListener(r -> observe(r, yellow), handler);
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

    private void observe(ImageReader reader, View panel) {
        try (Image image = reader.acquireLatestImage()) {
            if (image == null) return;
            if (mSession.observe(CaptureMirror.pixels(mSession, image, SIZE, SIZE), SIZE)) {
                panel.setContentSensitivity(View.CONTENT_SENSITIVITY_SENSITIVE);
                panel.invalidate();
            }
            if (mSession.protectedContent()) Looper.myLooper().quit();
        } catch (RequestException e) {
            mFailure = e;
            Looper.myLooper().quit();
        }
    }
}
