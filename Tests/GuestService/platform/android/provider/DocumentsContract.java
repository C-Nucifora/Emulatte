package android.provider;

import android.net.Uri;

public class DocumentsContract {
    public static Uri buildRootsUri(String authority) { return new Uri(authority); }
    public static Uri buildDocumentUri(String authority, String id) { return new Uri(id); }
    public static Uri buildChildDocumentsUri(String authority, String id) { return new Uri(id); }

    public static class Root {
        public static final String COLUMN_ROOT_ID = "", COLUMN_DOCUMENT_ID = "", COLUMN_TITLE = "",
                COLUMN_SUMMARY = "", COLUMN_FLAGS = "", COLUMN_MIME_TYPES = "";
        public static final int FLAG_SUPPORTS_IS_CHILD = 16, FLAG_SUPPORTS_CREATE = 1;
    }

    public static class Document {
        public static final String COLUMN_DOCUMENT_ID = "", COLUMN_DISPLAY_NAME = "",
                COLUMN_MIME_TYPE = "", COLUMN_FLAGS = "", COLUMN_SIZE = "", COLUMN_LAST_MODIFIED = "",
                MIME_TYPE_DIR = "directory";
        public static final int FLAG_DIR_SUPPORTS_CREATE = 8, FLAG_SUPPORTS_WRITE = 2;
    }
}
