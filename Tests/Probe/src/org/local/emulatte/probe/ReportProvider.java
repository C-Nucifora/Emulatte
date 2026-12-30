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
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.regex.Pattern;

/** Offer the completed report and this probe's disposable update markers to the picker. */
public final class ReportProvider extends DocumentsProvider {
    private static final String TITLE = "Emulatte Probe";
    private static final String ROOT = "reports";
    private static final String REPORT = "report.json";
    private static final Pattern MARKER = Pattern.compile("emulatte-update-[0-9a-f]{32}\\.obb");
    private static final String JSON = "application/json";
    private static final String BINARY = "application/octet-stream";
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
                case Root.COLUMN_MIME_TYPES -> JSON + "\n" + BINARY;
                default -> null;
            });
        }
        return cursor;
    }

    private List<File> documents() {
        return documents(getContext().getExternalFilesDir(null), getContext().getObbDir());
    }

    static List<File> documents(File directory, File obb) {
        List<File> files = new ArrayList<>();
        if (directory != null) {
            files.add(new File(directory, REPORT));
        }
        if (obb != null) {
            File[] markers = obb.listFiles((dir, name) -> MARKER.matcher(name).matches());
            if (markers != null) {
                Collections.addAll(files, markers);
            }
        }
        files.removeIf(file -> !Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS));
        return files;
    }

    private File document(String id) throws FileNotFoundException {
        for (File file : documents()) {
            if (file.getName().equals(id)) {
                return file;
            }
        }
        throw new FileNotFoundException(id);
    }

    private void add(MatrixCursor cursor, File file) {
        MatrixCursor.RowBuilder row = cursor.newRow();
        for (String column : cursor.getColumnNames()) {
            row.add(switch (column) {
                case Document.COLUMN_DOCUMENT_ID -> file == null ? ROOT : file.getName();
                case Document.COLUMN_DISPLAY_NAME -> file == null ? TITLE : file.getName();
                case Document.COLUMN_MIME_TYPE -> file == null ? Document.MIME_TYPE_DIR
                        : REPORT.equals(file.getName()) ? JSON : BINARY;
                case Document.COLUMN_FLAGS -> 0;
                case Document.COLUMN_SIZE -> file == null ? null : file.length();
                case Document.COLUMN_LAST_MODIFIED -> file == null ? null : file.lastModified();
                default -> null;
            });
        }
    }

    @Override public Cursor queryDocument(String id, String[] projection) throws FileNotFoundException {
        MatrixCursor cursor = new MatrixCursor(projection == null ? DOCUMENT_COLUMNS : projection);
        add(cursor, ROOT.equals(id) ? null : document(id));
        return cursor;
    }

    @Override public Cursor queryChildDocuments(String parent, String[] projection, String sortOrder)
            throws FileNotFoundException {
        if (!ROOT.equals(parent)) {
            throw new FileNotFoundException(parent);
        }
        MatrixCursor cursor = new MatrixCursor(projection == null ? DOCUMENT_COLUMNS : projection);
        for (File file : documents()) {
            add(cursor, file);
        }
        return cursor;
    }

    @Override public ParcelFileDescriptor openDocument(String id, String mode, CancellationSignal signal)
            throws FileNotFoundException {
        if (!"r".equals(mode)) {
            throw new FileNotFoundException(id);
        }
        return ParcelFileDescriptor.open(document(id), ParcelFileDescriptor.MODE_READ_ONLY);
    }
}
