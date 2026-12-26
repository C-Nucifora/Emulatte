package android.view.accessibility;

public record AccessibilityWindowInfo(int getId, int getDisplayId, AccessibilityNodeInfo root,
                                      int getTaskId) {
    public AccessibilityWindowInfo(int id, int display, AccessibilityNodeInfo root) {
        this(id, display, root, id);
    }
    public static final int TYPE_INPUT_METHOD = 2;
    public AccessibilityNodeInfo getRoot(int flags) { return root; }
    public AccessibilityWindowInfo getParent() { return null; }
    public int getType() { return 1; }
    public String getTitle() { return "Form"; }
    public boolean isFocused() { return true; }
    public void getBoundsInScreen(android.graphics.Rect bounds) {}
}
