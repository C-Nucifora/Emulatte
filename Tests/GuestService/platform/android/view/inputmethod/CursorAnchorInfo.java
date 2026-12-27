package android.view.inputmethod;

public interface CursorAnchorInfo {
    interface Matrix { boolean mapRect(android.graphics.RectF rect); }
    Matrix getMatrix();
    float getInsertionMarkerHorizontal();
    float getInsertionMarkerTop();
    float getInsertionMarkerBottom();
}
