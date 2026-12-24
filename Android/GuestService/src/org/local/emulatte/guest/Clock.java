package org.local.emulatte.guest;

import android.app.time.TimeConfiguration;
import android.app.time.TimeManager;
import android.app.time.TimeZoneConfiguration;
import android.app.time.UnixEpochTime;
import android.content.Context;
import android.os.SystemClock;

import org.json.JSONObject;

/**
 * Sets the wall clock and time zone from the Mac.
 *
 * <p>Automatic detection has to be off. It keeps its last network time relative to elapsed realtime,
 * which stops while the VM is paused, so replaying that time would put the clock back again. Android
 * also refuses a manual time while detection is on.
 */
final class Clock {
    private final TimeManager mTime;

    Clock(Context context) {
        mTime = context.getSystemService(TimeManager.class);
    }

    void set(JSONObject request) throws RequestException {
        // Android adds the time that passes between this reading and the clock change.
        long elapsed = SystemClock.elapsedRealtime();
        long millis = Arguments.clockMillis(RequestHandler.requireInteger(request, "millis"));
        String timeZone = request.has("timezone")
                ? Arguments.timeZone(RequestHandler.requireString(request, "timezone")) : null;

        // The setters below report a refusal, including one caused by detection staying on.
        mTime.updateTimeConfiguration(
                new TimeConfiguration.Builder().setAutoDetectionEnabled(false).build());
        if (!mTime.setManualTime(new UnixEpochTime(elapsed, millis))) {
            throw new RequestException("Android refused the time");
        }
        if (timeZone != null) {
            mTime.updateTimeZoneConfiguration(
                    new TimeZoneConfiguration.Builder().setAutoDetectionEnabled(false).build());
            if (!mTime.setManualTimeZone(timeZone)) {
                throw new RequestException("Android set the time but refused the time zone");
            }
        }
    }
}
