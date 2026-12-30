package android.content;

import android.os.PersistableBundle;

public final class ClipDescription {
    public static final String EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE";
    public static final String MIMETYPE_TEXT_PLAIN = "text/plain";
    private PersistableBundle extras;

    public PersistableBundle getExtras() { return extras; }
    public void setExtras(PersistableBundle value) { extras = value; }
    public int getMimeTypeCount() { return 1; }
    public String getMimeType(int index) {
        if (index != 0) throw new AssertionError();
        return MIMETYPE_TEXT_PLAIN;
    }
}
