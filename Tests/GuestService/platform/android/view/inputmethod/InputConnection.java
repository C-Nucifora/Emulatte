package android.view.inputmethod;

public interface InputConnection {
    int CURSOR_UPDATE_IMMEDIATE = 1, CURSOR_UPDATE_MONITOR = 2;
    boolean requestCursorUpdates(int mode);
    int getCursorCapsMode(int modes);
    boolean beginBatchEdit();
    boolean commitText(CharSequence text, int cursor);
    boolean endBatchEdit();
    default boolean finishComposingText() { throw new AssertionError(); }
    default boolean deleteSurroundingText(int before, int after) { throw new AssertionError(); }
    default boolean performEditorAction(int code) { throw new AssertionError(); }
    default boolean sendKeyEvent(android.view.KeyEvent event) { throw new AssertionError(); }
    default boolean setComposingText(CharSequence text, int cursor) { throw new AssertionError(); }
    default boolean setSelection(int start, int end) { throw new AssertionError(); }
}
