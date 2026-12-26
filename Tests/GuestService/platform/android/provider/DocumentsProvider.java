package android.provider;

import android.content.Context;
import android.database.Cursor;
import android.os.CancellationSignal;
import android.os.ParcelFileDescriptor;

import java.io.FileNotFoundException;

public abstract class DocumentsProvider {
    public final Context context = new Context();
    public Context getContext() { return context; }
    public abstract boolean onCreate();
    public abstract Cursor queryRoots(String[] projection);
    public abstract Cursor queryDocument(String id, String[] projection) throws FileNotFoundException;
    public abstract Cursor queryChildDocuments(String parent, String[] projection, String sortOrder)
            throws FileNotFoundException;
    public abstract boolean isChildDocument(String parent, String id);
    public abstract String createDocument(String parent, String mimeType, String name)
            throws FileNotFoundException;
    public abstract ParcelFileDescriptor openDocument(String id, String mode, CancellationSignal signal)
            throws FileNotFoundException;
}
