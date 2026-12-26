package org.local.emulatte.lab;

import android.app.Activity;
import android.content.pm.ApplicationInfo;
import android.graphics.Canvas;
import android.hardware.display.DisplayManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.SystemClock;
import android.util.Log;
import android.view.Choreographer;
import android.view.Display;
import android.view.SurfaceHolder;
import android.view.SurfaceView;

// Both APKs draw the same work once per callback. Only the game declares a category.
public final class PacingActivity extends Activity implements Choreographer.FrameCallback {
    private final Handler timer = new Handler(android.os.Looper.getMainLooper());
    private final Runnable report = this::report;
    private SurfaceHolder holder;
    private String session;
    private int control;
    private int tick;
    private int callbacks;
    private int posts;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        session = getIntent().getStringExtra("session");
        control = getIntent().getIntExtra("control", -1);
        if (session == null || !session.matches("[0-9a-f]{32}") || control < 0) {
            finish();
            return;
        }
        SurfaceView view = new SurfaceView(this);
        view.setKeepScreenOn(true);
        holder = view.getHolder();
        setContentView(view);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (holder != null) {
            Choreographer.getInstance().postFrameCallback(this);
            timer.postDelayed(report, 1000);
        }
    }

    @Override
    protected void onPause() {
        timer.removeCallbacks(report);
        Choreographer.getInstance().removeFrameCallback(this);
        super.onPause();
    }

    @Override
    public void doFrame(long frameTimeNanos) {
        callbacks++;
        if (holder.getSurface().isValid()) {
            Canvas canvas = holder.lockCanvas();
            if (canvas != null) {
                try {
                    // Change every buffer so the engine doesn't elide identical pixels.
                    canvas.drawColor(0xff000000 | (posts * 0x010307 & 0xffffff));
                } finally {
                    holder.unlockCanvasAndPost(canvas);
                }
                posts++;
            }
        }
        Choreographer.getInstance().postFrameCallback(this);
    }

    private static float panelRate(Display display) {
        return display != null && display.getState() == Display.STATE_ON
                ? display.getMode().getRefreshRate() : 0;
    }

    private void report() {
        Display target = getDisplay();
        Display other = getSystemService(DisplayManager.class).getDisplay(control);
        boolean game = getApplicationInfo().category == ApplicationInfo.CATEGORY_GAME;
        // Cumulative counts and elapsed time allow for delayed main-thread ticks.
        Log.i("EmulattePacing", session + " " + (++tick) + " " + SystemClock.elapsedRealtimeNanos()
                + " " + callbacks + " " + posts + " " + target.getDisplayId() + " " + game
                + " " + panelRate(target) + " " + target.getRefreshRate() + " " + panelRate(other));
        timer.postDelayed(report, 1000);
    }
}
