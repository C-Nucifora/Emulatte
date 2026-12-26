package org.local.emulatte.sensitive;

import android.app.Activity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.IBinder;
import android.provider.Telephony;
import android.text.InputType;
import android.view.Display;
import android.view.Gravity;
import android.view.WindowManager.LayoutParams;
import android.widget.EditText;
import android.widget.FrameLayout;

/** A separate package keeps the green background visible under package-wide OTP protection. */
public final class Panel extends Activity {
    public static class Discard extends BroadcastReceiver {
        @Override
        public void onReceive(Context context, Intent intent) {}
    }

    public static final class DiscardMms extends Discard {}

    public static final class IgnoreReply extends Service {
        @Override
        public IBinder onBind(Intent intent) {
            return null;
        }

        @Override
        public int onStartCommand(Intent intent, int flags, int startId) {
            stopSelf(startId);
            return START_NOT_STICKY;
        }
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        String scene = getIntent().getStringExtra("scene");
        if (getDisplay().getDisplayId() == Display.DEFAULT_DISPLAY
                || !("password".equals(scene) || "otp".equals(scene))) {
            finish();
            return;
        }
        Rect bounds = getWindowManager().getMaximumWindowMetrics().getBounds();
        getWindow().clearFlags(LayoutParams.FLAG_DIM_BEHIND);
        getWindow().setGravity(Gravity.CENTER);
        getWindow().setLayout(bounds.width() / 2, bounds.height() / 2);
        FrameLayout panel = new FrameLayout(this);
        panel.setBackgroundColor(Color.YELLOW);
        setContentView(panel);
        if ("password".equals(scene)) {
            EditText password = new EditText(this);
            password.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
            password.setShowSoftInputOnFocus(false);
            password.setTextColor(Color.BLACK);
            password.setGravity(Gravity.CENTER);
            password.setText("sample");
            panel.addView(password, new FrameLayout.LayoutParams(
                    LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT, Gravity.CENTER));
        } else {
            panel.post(this::postCode);
        }
    }

    private void postCode() {
        if (!getPackageName().equals(Telephony.Sms.getDefaultSmsPackage(this))) {
            throw new IllegalStateException("Fixture is not the default SMS app");
        }
        NotificationManager notifications = getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(
                "codes", "Lab codes", NotificationManager.IMPORTANCE_LOW));
        notifications.notify(37, new Notification.Builder(this, "codes")
                .setSmallIcon(android.R.drawable.ic_dialog_email)
                .setCategory(Notification.CATEGORY_MESSAGE)
                .setContentTitle("Emulatte lab")
                .setContentText("Your verification code is 482619. Do not share this code.")
                .build());
    }
}
