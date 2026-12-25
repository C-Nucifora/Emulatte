package org.local.emulatte.redaction;

import android.app.Activity;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.os.Bundle;
import android.view.Display;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager.LayoutParams;
import android.widget.FrameLayout;

/** Gate 2 advances one scene per A key release. Only the secure layers draw red or magenta. */
public final class Main extends Activity {
    private FrameLayout backdrop;
    private View panel;
    private int scene;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        backdrop = new FrameLayout(this);
        setContentView(backdrop);
    }

    @Override
    public void onAttachedToWindow() {
        super.onAttachedToWindow();
        Display display = getDisplay();
        if (display.getDisplayId() == Display.DEFAULT_DISPLAY
                || (display.getFlags() & Display.FLAG_SECURE) != 0) {
            finish();
            return;
        }
        drawScene();
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (event.getKeyCode() != KeyEvent.KEYCODE_A) return super.dispatchKeyEvent(event);
        if (event.getAction() == KeyEvent.ACTION_UP && scene < 5) {
            scene++;
            drawScene();
        }
        return true;
    }

    private void removePanel() {
        if (panel != null) {
            getWindowManager().removeView(panel);
            panel = null;
        }
    }

    @Override
    protected void onDestroy() {
        removePanel();
        super.onDestroy();
    }

    private void drawScene() {
        removePanel();
        backdrop.removeAllViews();
        Rect bounds = getWindowManager().getCurrentWindowMetrics().getBounds();
        int width = bounds.width() / 2;
        int height = bounds.height() / 2;
        boolean secure = scene == 1 || scene == 4;
        int ordinary = scene % 3 == 0 ? Color.BLUE : Color.YELLOW;
        if (scene < 3) {
            // The entire panel window is secure in scene 1. Its parent stays visible.
            backdrop.setBackgroundColor(Color.GREEN);
            panel = new View(this);
            panel.setBackgroundColor(secure ? Color.RED : ordinary);
            LayoutParams params = new LayoutParams(width, height, LayoutParams.TYPE_APPLICATION_PANEL,
                    LayoutParams.FLAG_NOT_FOCUSABLE | (secure ? LayoutParams.FLAG_SECURE : 0),
                    PixelFormat.OPAQUE);
            params.token = getWindow().getDecorView().getWindowToken();
            params.gravity = Gravity.CENTER;
            getWindowManager().addView(panel, params);
        } else {
            backdrop.setBackgroundColor(Color.CYAN);
            SurfaceView child = new SurfaceView(this);
            // Keep the backdrop intact under the child. A missing layer must show cyan.
            child.setCompositionOrder(1);
            if (secure) child.setSecure(true);
            child.getHolder().addCallback(new SurfaceHolder.Callback() {
                @Override
                public void surfaceCreated(SurfaceHolder holder) {}

                @Override
                public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
                    Canvas canvas = holder.lockCanvas();
                    try {
                        canvas.drawColor(secure ? Color.MAGENTA : ordinary);
                    } finally {
                        holder.unlockCanvasAndPost(canvas);
                    }
                }

                @Override
                public void surfaceDestroyed(SurfaceHolder holder) {}
            });
            backdrop.addView(child, new FrameLayout.LayoutParams(width, height, Gravity.CENTER));
        }
    }
}
