package android.database;

public class MatrixCursor implements Cursor {
    public MatrixCursor(String[] columns) {}
    public MatrixCursor(String[] columns, int rows) {}
    public RowBuilder newRow() { return new RowBuilder(); }
    public void setNotificationUri(android.content.ContentResolver resolver, android.net.Uri uri) {}

    public static class RowBuilder {
        public RowBuilder add(String column, Object value) { return this; }
    }
}
