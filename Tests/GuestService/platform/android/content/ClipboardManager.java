package android.content;

public class ClipboardManager {
    public ClipData current;
    public int writes;
    public boolean canConfirm = true;
    public boolean failAfterWrite;

    public ClipData getPrimaryClip() { return current; }
    public void setPrimaryClip(ClipData data) {
        current = data;
        writes++;
        if (failAfterWrite) throw new IllegalStateException("reply lost");
    }
    public ClipDescription getPrimaryClipDescription() {
        return canConfirm && current != null ? current.getDescription() : null;
    }
}
