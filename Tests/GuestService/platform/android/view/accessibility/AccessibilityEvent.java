package android.view.accessibility;

public record AccessibilityEvent(int getDisplayId, int getWindowId, int getEventType,
        int getWindowChanges) {
    public static final int TYPE_VIEW_HOVER_ENTER = 1, TYPE_VIEW_HOVER_EXIT = 2,
            TYPE_TOUCH_EXPLORATION_GESTURE_START = 4, TYPE_TOUCH_EXPLORATION_GESTURE_END = 8,
            TYPE_GESTURE_DETECTION_START = 16, TYPE_GESTURE_DETECTION_END = 32,
            TYPE_TOUCH_INTERACTION_START = 64, TYPE_TOUCH_INTERACTION_END = 128,
            TYPE_NOTIFICATION_STATE_CHANGED = 256, TYPE_WINDOWS_CHANGED = 512,
            WINDOWS_CHANGE_REMOVED = 2;
}
