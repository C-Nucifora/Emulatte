package android.inputmethodservice;

import android.view.Display;
import android.view.KeyEvent;
import android.view.inputmethod.CursorAnchorInfo;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputBinding;
import android.view.inputmethod.InputConnection;

public abstract class InputMethodService extends android.content.Context {
    public Display display;
    public InputConnection connection;
    private EditorInfo editor;

    public Display getDisplay() { return display; }
    public int getDisplayId() { return display.getDisplayId(); }
    public InputConnection getCurrentInputConnection() { return connection; }
    public InputBinding getCurrentInputBinding() { return null; }
    public EditorInfo getCurrentInputEditorInfo() { return editor; }
    public boolean getCurrentInputStarted() { return editor != null; }
    public void onStartInput(EditorInfo info, boolean restarting) { editor = info; }
    public void onFinishInput() { editor = null; }
    public void onUnbindInput() { editor = null; }
    public void onCreate() {}
    public void onDestroy() {}
    public abstract boolean onEvaluateInputViewShown();
    public abstract boolean onEvaluateFullscreenMode();
    public boolean onKeyDown(int code, KeyEvent event) { return false; }
    public boolean onKeyUp(int code, KeyEvent event) { return false; }
    public void onUpdateSelection(int a, int b, int c, int d, int e, int f) {}
    public void onUpdateCursorAnchorInfo(CursorAnchorInfo info) {}
}
