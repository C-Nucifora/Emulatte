package org.local.emulatte.lab;

import android.app.Activity;
import android.graphics.Rect;
import android.os.Bundle;
import android.util.Log;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewTreeObserver;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class ControlsActivity extends Activity {
    private static final String TAG = "EmulatteControls";
    // SDK 35 hides MotionEvent.getDisplayId(). AOSP includes it in the event text.
    private static final Pattern DISPLAY_ID = Pattern.compile("\\bdisplayId=(-?[0-9]+)\\b");
    private final ViewTreeObserver.OnGlobalLayoutListener layout = this::reportReady;
    private View target;
    private String session;
    private boolean ready;
    private long sequence;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        session = getIntent().getStringExtra("session");
        if (session == null || !session.matches("[0-9a-f]{32}")) {
            finish();
            return;
        }
        target = new View(this);
        target.setKeepScreenOn(true);
        setContentView(target);
        target.getViewTreeObserver().addOnGlobalLayoutListener(layout);
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused) {
            reportReady();
        }
    }

    private void reportReady() {
        if (ready || target == null || !target.isLaidOut() || !target.hasWindowFocus()) {
            return;
        }
        target.getViewTreeObserver().removeOnGlobalLayoutListener(layout);
        Rect bounds = getWindowManager().getMaximumWindowMetrics().getBounds();
        Log.i(TAG, session + " ready " + target.getDisplay().getDisplayId()
                + " " + bounds.width() + " " + bounds.height());
        ready = true;
    }

    @Override
    public boolean onTouchEvent(MotionEvent event) {
        if (!ready) {
            return false;
        }
        Matcher display = DISPLAY_ID.matcher(event.toString());
        if (!display.find()) {
            finish();
            return false;
        }
        int count = event.getPointerCount();
        StringBuilder line = new StringBuilder(session).append(" touch ").append(++sequence)
                .append(' ').append(display.group(1)).append(' ').append(event.getEventTime())
                .append(' ').append(event.getActionMasked()).append(' ').append(event.getActionIndex())
                .append(' ').append(count);
        for (int i = 0; i < count; i++) {
            line.append(' ').append(event.getPointerId(i))
                    .append(' ').append(event.getRawX(i)).append(' ').append(event.getRawY(i));
        }
        Log.i(TAG, line.toString());
        return true;
    }
}
