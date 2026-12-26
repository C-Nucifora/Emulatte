package org.local.emulatte.sensitive;

import android.app.Activity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.IBinder;
import android.text.InputType;
import android.view.Display;
import android.view.Gravity;
import android.view.WindowManager.LayoutParams;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.RemoteViews;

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
        if ("shade".equals(scene) && getDisplay().getDisplayId() == Display.DEFAULT_DISPLAY) {
            // Leave a drawn activity for am start -W until the runner closes the shade.
            setContentView(new FrameLayout(this));
            // The runner requests the post separately and reads the result before opening SystemUI.
            registerReceiver(mPost, new IntentFilter(getPackageName() + ".SHADE"),
                    "android.permission.DUMP", null, Context.RECEIVER_EXPORTED);
            mRegistered = true;
            return;
        }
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
        // The runner checks Telephony from another UID, as ExtServices does. A
        // self-query also checks exclusive SMS app-ops that can be missing here.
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

    private boolean mRegistered;
    private final BroadcastReceiver mPost = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            try {
                String result = postShade();
                setResult("queued".equals(result) ? RESULT_OK : RESULT_CANCELED, result, null);
            } catch (RuntimeException error) {
                setResult(RESULT_CANCELED, error.toString(), null);
            }
        }
    };

    @Override
    protected void onDestroy() {
        if (mRegistered) unregisterReceiver(mPost);
        super.onDestroy();
    }

    private String postShade() {
        if (checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED) return "POST_NOTIFICATIONS denied";
        NotificationManager notifications = getSystemService(NotificationManager.class);
        if (!notifications.areNotificationsEnabled()) return "app notifications disabled";
        notifications.createNotificationChannel(new NotificationChannel(
                "shade", "Lab shade", NotificationManager.IMPORTANCE_DEFAULT));
        NotificationChannel channel = notifications.getNotificationChannel("shade");
        if (channel == null) return "shade channel missing";
        if (channel.getImportance() == NotificationManager.IMPORTANCE_NONE) {
            return "shade channel blocked";
        }
        Notification replacement = shade("Lab public", R.layout.shade_public)
                .setVisibility(Notification.VISIBILITY_PUBLIC).build();
        notifications.notify(38, shade("Lab private", R.layout.shade)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(replacement).build());
        return "queued";
    }

    private Notification.Builder shade(String title, int layout) {
        return new Notification.Builder(this, "shade")
                .setSmallIcon(android.R.drawable.ic_dialog_email)
                .setContentTitle(title).setShowWhen(false)
                .setCustomContentView(new RemoteViews(getPackageName(), layout))
                .setCustomBigContentView(new RemoteViews(getPackageName(), layout));
    }
}
