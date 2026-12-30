package android.content;

import android.net.Uri;
import android.os.Bundle;

public class Intent {
    public static final String ACTION_SCREEN_OFF = "", ACTION_SCREEN_ON = "", ACTION_USER_PRESENT = "",
            ACTION_USER_BACKGROUND = "", ACTION_USER_FOREGROUND = "";
    public static final String ACTION_OPEN_DOCUMENT = "", CATEGORY_OPENABLE = "",
            EXTRA_LOCAL_ONLY = "";
    public static final int FLAG_ACTIVITY_NEW_TASK = 0x10000000,
            FLAG_ACTIVITY_MULTIPLE_TASK = 0x08000000, FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS = 0x00800000,
            FLAG_GRANT_READ_URI_PERMISSION = 1;
    private final Bundle extras = new Bundle();
    private int flags;
    private Uri data;
    private ComponentName component;
    private ClipData clip;

    public Intent() {}
    public Intent(Context context, Class<?> type) {
        component = new ComponentName(context.getPackageName(), type.getName());
    }
    public ComponentName getComponent() { return component; }
    public Intent(String action) {}
    public Intent addFlags(int mask) { flags |= mask; return this; }
    public int getFlags() { return flags; }
    public Intent putExtra(String key, String value) { extras.putString(key, value); return this; }
    public Intent putExtra(String key, boolean value) { return this; }
    public String getStringExtra(String key) { return extras.getString(key); }
    public Intent addCategory(String category) { return this; }
    public Intent setType(String type) { return this; }
    public Intent setClassName(String pkg, String name) { return this; }
    public Intent setData(Uri uri) { data = uri; return this; }
    public Uri getData() { return data; }
    public void setClipData(ClipData value) { clip = value; }
    public ClipData getClipData() { return clip; }
}
