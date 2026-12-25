package org.local.emulatte.probe;

import android.database.Cursor;
import android.database.MatrixCursor;
import android.os.CancellationSignal;
import android.os.ParcelFileDescriptor;
import android.provider.DocumentsContract.Document;
import android.provider.DocumentsContract.Root;
import android.provider.DocumentsProvider;

import java.io.File;
import java.io.FileNotFoundException;

/** Let the system picker grant read access to the completed report alone. */
public final class ReportProvider extends DocumentsProvider {
    private static final String TITLE = "Emulatte Probe";
    private static final String ROOT = "reports";
    private static final String REPORT = "report.json";
    private static final String[] ROOT_COLUMNS = {Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID,
            Root.COLUMN_TITLE, Root.COLUMN_FLAGS, Root.COLUMN_ICON, Root.COLUMN_MIME_TYPES};
    private static final String[] DOCUMENT_COLUMNS = {Document.COLUMN_DOCUMENT_ID, Document.COLUMN_MIME_TYPE,
            Document.COLUMN_DISPLAY_NAME, Document.COLUMN_FLAGS, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED};

    @Override public boolean onCreate() {
        return true;
    }

    @Override public Cursor queryRoots(String[] projection) {
        MatrixCursor cursor = new MatrixCursor(projection == null ? ROOT_COLUMNS : projection);
        MatrixCursor.RowBuilder row = cursor.newRow();
        for (String column : cursor.getColumnNames()) {
            row.add(switch (column) {
                case Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID -> ROOT;
                case Root.COLUMN_TITLE -> TITLE;
                case Root.COLUMN_FLAGS -> Root.FLAG_LOCAL_ONLY;
                case Root.COLUMN_ICON -> android.R.drawable.ic_menu_info_details;
                case Root.COLUMN_MIME_TYPES -> "application/json";
                default -> null;
            });
        }
        return cursor;
    }

    private File report() throws FileNotFoundException {
        File directory = getContext().getExternalFilesDir(null);
        if (directory == null) {
            throw new FileNotFoundException("Shared storage unavailable");
        }
        return new File(directory, REPORT);
    }

    private void add(MatrixCursor cursor, File file) {
        MatrixCursor.RowBuilder row = cursor.newRow();
        for (String column : cursor.getColumnNames()) {
            row.add(switch (column) {
                case Document.COLUMN_DOCUMENT_ID -> file == null ? ROOT : REPORT;
                case Document.COLUMN_DISPLAY_NAME -> file == null ? TITLE : REPORT;
                case Document.COLUMN_MIME_TYPE -> file == null ? Document.MIME_TYPE_DIR : "application/json";
                case Document.COLUMN_FLAGS -> 0;
                case Document.COLUMN_SIZE -> file == null ? null : file.length();
                case Document.COLUMN_LAST_MODIFIED -> file == null ? null : file.lastModified();
                default -> null;
            });
        }
    }

    @Override public Cursor queryDocument(String id, String[] projection) throws FileNotFoundException {
        MatrixCursor cursor = new MatrixCursor(projection == null ? DOCUMENT_COLUMNS : projection);
        if (ROOT.equals(id)) {
            add(cursor, null);
        } else if (REPORT.equals(id) && report().isFile()) {
            add(cursor, report());
        } else {
            throw new FileNotFoundException(id);
        }
        return cursor;
    }

    @Override public Cursor queryChildDocuments(String parent, String[] projection, String sortOrder)
            throws FileNotFoundException {
        if (!ROOT.equals(parent)) {
            throw new FileNotFoundException(parent);
        }
        MatrixCursor cursor = new MatrixCursor(projection == null ? DOCUMENT_COLUMNS : projection);
        File file = report();
        if (file.isFile()) {
            add(cursor, file);
        }
        return cursor;
    }

    @Override public ParcelFileDescriptor openDocument(String id, String mode, CancellationSignal signal)
            throws FileNotFoundException {
        if (!REPORT.equals(id) || !"r".equals(mode)) {
            throw new FileNotFoundException(id);
        }
        return ParcelFileDescriptor.open(report(), ParcelFileDescriptor.MODE_READ_ONLY);
    }
}
