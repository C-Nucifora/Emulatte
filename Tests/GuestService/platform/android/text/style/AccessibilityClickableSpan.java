package android.text.style;

public class AccessibilityClickableSpan extends ClickableSpan {
    private final int id;
    public AccessibilityClickableSpan(int id) { this.id = id; }
    public AccessibilityClickableSpan(android.os.Parcel parcel) { this(0); }
    public int getOriginalClickableSpanId() { return id; }
}
