package android.content;

import android.os.Bundle;
import android.provider.Settings;

public class ContentResolver {
    public static final String SCHEME_CONTENT = "content";
    public Runnable onEnable;
    public Bundle reply = new Bundle();

    public ContentResolver() {
        reply.putString(Settings.Secure.VALUE, null);
    }

    public Bundle call(String uri, String method, String key, Bundle args) {
        if (!Settings.Secure.CONTENT_URI.equals(uri) || !Settings.CALL_METHOD_GET_SECURE.equals(method)
                || !Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES.equals(key)) {
            throw new AssertionError();
        }
        return reply;
    }

    public void notifyChange(java.util.List<android.net.Uri> uris, Object observer, int flags) {}

    public int update(String uri, ContentValues values, String where, String[] args) {
        throw new AssertionError("The bridge was already removed");
    }
}
