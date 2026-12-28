package org.local.emulatte.lab;

import android.app.Activity;
import android.content.pm.ApplicationInfo;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Rect;
import android.hardware.display.DisplayManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.SystemClock;
import android.util.Log;
import android.view.Choreographer;
import android.view.Display;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;

// Both APKs draw the same work once per callback. Only the game declares a category.
public final class PacingActivity extends Activity implements Choreographer.FrameCallback {
    private final Handler timer = new Handler(android.os.Looper.getMainLooper());
    private final Runnable report = this::report;
    private SurfaceHolder holder;
    private SurfaceView view;
    private TapMarker taps;
    private Paint ink;
    private int[] origin;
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
        if (getIntent().hasExtra("tapToken")) {
            int token = getIntent().getIntExtra("tapToken", 0);
            Rect bounds = getWindowManager().getMaximumWindowMetrics().getBounds();
            if (token < 1 || token > 0xffffff || bounds.width() != 720 || bounds.height() != 1280) {
                finish();
                return;
            }
            taps = new TapMarker(token);
            ink = new Paint();
            ink.setAntiAlias(false);
            origin = new int[2];
        }
        view = new SurfaceView(this);
        view.setKeepScreenOn(true);
        holder = view.getHolder();
        setContentView(view);
    }

    @Override
    public boolean dispatchTouchEvent(MotionEvent event) {
        if (taps == null) {
            return super.dispatchTouchEvent(event);
        }
        if (event.getPointerCount() != 1 || (event.getFlags() & MotionEvent.FLAG_CANCELED) != 0) {
            taps.reject();
            return true;
        }
        int id = event.getPointerId(0);
        float x = event.getRawX();
        float y = event.getRawY();
        // Batched samples have only window coordinates. Check the whole path on screen.
        for (int i = 0; i < event.getHistorySize(); i++) {
            taps.move(id, event.getHistoricalX(i) + (x - event.getX()),
                    event.getHistoricalY(i) + (y - event.getY()));
        }
        switch (event.getAction()) {
            case MotionEvent.ACTION_DOWN:
                taps.down(id, x, y);
                break;
            case MotionEvent.ACTION_MOVE:
                taps.move(id, x, y);
                break;
            case MotionEvent.ACTION_UP:
                taps.up(id, x, y);
                break;
            default:
                taps.reject();
        }
        return true;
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
                    if (taps != null) {
                        drawMarker(canvas);
                    }
                } finally {
                    holder.unlockCanvasAndPost(canvas);
                }
                posts++;
            }
        }
        Choreographer.getInstance().postFrameCallback(this);
    }

    private void drawMarker(Canvas canvas) {
        view.getLocationOnScreen(origin);
        int left = 280 - origin[0];
        int top = 480 - origin[1];
        if (canvas.getWidth() != view.getWidth() || canvas.getHeight() != view.getHeight()
                || left < 0 || top < 0 || left + 160 > canvas.getWidth()
                || top + 4 > canvas.getHeight()) {
            return;
        }
        long bits = taps.word();
        for (int i = 0; i < 40; i++) {
            ink.setColor((bits & (1L << (39 - i))) == 0 ? Color.BLACK : Color.WHITE);
            int x = left + 4 * i;
            canvas.drawRect(x, top, x + 4, top + 4, ink);
        }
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
