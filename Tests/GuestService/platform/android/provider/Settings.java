package android.provider;

import android.content.ContentResolver;

public class Settings {
    public static final String CALL_METHOD_GET_SECURE = "GET_secure";
    public static final String CALL_METHOD_TRACK_GENERATION_KEY = "track";
    public static final String CALL_METHOD_GENERATION_KEY = "generation";

    public static class Secure {
        public static final String CONTENT_URI = "content://settings/secure";
        public static final String ENABLED_ACCESSIBILITY_SERVICES = "enabled_accessibility_services";
        public static final String ACCESSIBILITY_ENABLED = "accessibility_enabled";
        public static final String NAME = "name";
        public static final String VALUE = "value";

        public static String getUriFor(String name) { return CONTENT_URI + "/" + name; }
        public static int getInt(ContentResolver resolver, String name, int fallback) { return fallback; }
        public static boolean putInt(ContentResolver resolver, String name, int value) { return true; }
        public static String getString(ContentResolver resolver, String name) {
            return resolver.reply.getString(VALUE);
        }
        public static boolean putString(ContentResolver resolver, String name, String value) {
            resolver.reply.putString(VALUE, value);
            resolver.onEnable.run();
            return true;
        }
    }
}
