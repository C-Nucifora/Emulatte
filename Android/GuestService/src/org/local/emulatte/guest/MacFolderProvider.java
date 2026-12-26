package org.local.emulatte.guest;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.Binder;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.ParcelFileDescriptor;
import android.os.Process;
import android.os.ProxyFileDescriptorCallback;
import android.os.UserManager;
import android.os.storage.StorageManager;
import android.provider.DocumentsContract;
import android.provider.DocumentsContract.Document;
import android.provider.DocumentsContract.Root;
import android.provider.DocumentsProvider;
import android.system.ErrnoException;
import android.system.OsConstants;
import android.util.Log;
import android.webkit.MimeTypeMap;

import java.io.FileNotFoundException;
import java.io.IOException;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;

/** Exposes only the folder shared by the current Mac session. */
public final class MacFolderProvider extends DocumentsProvider {
    private static final String TAG = "EmulatteGuestService";
    private static final String AUTHORITY = "org.local.emulatte.guest.macfolder";
    private static final Uri ROOTS = DocumentsContract.buildRootsUri(AUTHORITY);
    private static final Uri DOCUMENTS = Uri.parse("content://" + AUTHORITY + "/document");
    private static final String UNAVAILABLE = "The Mac folder is unavailable.";
    private static final String[] ROOT_COLUMNS = {
        Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID, Root.COLUMN_TITLE, Root.COLUMN_SUMMARY,
        Root.COLUMN_FLAGS, Root.COLUMN_MIME_TYPES
    };
    private static final String[] DOCUMENT_COLUMNS = {
        Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE,
        Document.COLUMN_FLAGS, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED
    };

    private final MacFolderLoops mLoops = new MacFolderLoops(
            task -> fileHandler().post(task));
    /** Android has refused the call that lets the guest follow its loops. */
    private volatile boolean mLoopsRefused;
    private Handler mHandler;

    @Override
    public boolean onCreate() {
        Context context = getContext();
        if (!context.getSystemService(UserManager.class).isSystemUser()) {
            return true;
        }
        // DocumentsUI caches roots, including an empty result while the device is locked.
        IntentFilter transitions = new IntentFilter(Intent.ACTION_SCREEN_OFF);
        transitions.addAction(Intent.ACTION_USER_PRESENT);
        transitions.addAction(Intent.ACTION_USER_BACKGROUND);
        transitions.addAction(Intent.ACTION_USER_FOREGROUND);
        context.registerReceiver(new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (MacFolderSession.current() != null) {
                    changed(context);
                }
            }
        }, transitions, Context.RECEIVER_NOT_EXPORTED);
        return true;
    }

    static void changed(Context context) {
        notifyChange(context, ROOTS, DOCUMENTS);
    }

    private static void notifyChange(Context context, Uri... uris) {
        try {
            context.getContentResolver().notifyChange(List.of(uris), null, 0);
        } catch (RuntimeException ignored) {
            // A failed picker refresh must not turn a completed save into a failed one.
        }
    }

    private MacFolderSession activeSession() {
        MacFolderSession session = MacFolderSession.current();
        if (session == null || !Process.myUserHandle().equals(Binder.getCallingUserHandle())) {
            return null;
        }
        return GuestApplication.sharingAllowed(getContext())
                && session == MacFolderSession.current() ? session : null;
    }

    private interface Request<T> {
        T run(MacFolderSession session) throws IOException;
    }

    private <T> T request(Request<T> request) throws FileNotFoundException {
        MacFolderSession session = activeSession();
        if (session != null) {
            try {
                T result = request.run(session);
                if (activeSession() == session) {
                    return result;
                }
            } catch (IOException ignored) {
                // Keep host names, paths and handles out of errors returned to apps.
            }
        }
        throw new FileNotFoundException(UNAVAILABLE);
    }

    @Override
    public Cursor queryRoots(String[] projection) {
        MatrixCursor cursor = new MatrixCursor(projection == null ? ROOT_COLUMNS : projection);
        cursor.setNotificationUri(getContext().getContentResolver(), ROOTS);
        MacFolderSession session = activeSession();
        if (session != null) {
            MacFolderSession.Entry root = session.root();
            if (MacFolderSession.current() != session) {
                return cursor;
            }
            int flags = Root.FLAG_SUPPORTS_IS_CHILD;
            if (root.writable()) {
                flags |= Root.FLAG_SUPPORTS_CREATE;
            }
            cursor.newRow()
                    .add(Root.COLUMN_ROOT_ID, root.id())
                    .add(Root.COLUMN_DOCUMENT_ID, root.id())
                    .add(Root.COLUMN_TITLE, "Mac")
                    .add(Root.COLUMN_SUMMARY, root.name())
                    .add(Root.COLUMN_FLAGS, flags)
                    .add(Root.COLUMN_MIME_TYPES, "*/*");
        }
        return cursor;
    }

    @Override
    public Cursor queryDocument(String documentId, String[] projection)
            throws FileNotFoundException {
        return documents(projection, DocumentsContract.buildDocumentUri(AUTHORITY, documentId),
                session -> List.of(session.stat(documentId)));
    }

    @Override
    public Cursor queryChildDocuments(String parentDocumentId, String[] projection,
            String sortOrder) throws FileNotFoundException {
        Uri children = DocumentsContract.buildChildDocumentsUri(AUTHORITY, parentDocumentId);
        return documents(projection, children, session -> session.list(parentDocumentId));
    }

    private Cursor documents(String[] projection, Uri uri,
            Request<List<MacFolderSession.Entry>> list) throws FileNotFoundException {
        MatrixCursor cursor = request(session -> {
            List<MacFolderSession.Entry> entries = list.run(session);
            String[] columns = projection == null ? DOCUMENT_COLUMNS : projection;
            MatrixCursor rows = new MatrixCursor(columns, entries.size());
            for (MacFolderSession.Entry entry : entries) {
                int flags = 0;
                if (entry.writable()) {
                    flags = entry.directory() ? Document.FLAG_DIR_SUPPORTS_CREATE
                            : Document.FLAG_SUPPORTS_WRITE;
                }
                rows.newRow()
                        .add(Document.COLUMN_DOCUMENT_ID, entry.id())
                        .add(Document.COLUMN_DISPLAY_NAME, entry.name())
                        .add(Document.COLUMN_MIME_TYPE, mimeType(entry))
                        .add(Document.COLUMN_FLAGS, flags)
                        .add(Document.COLUMN_SIZE, entry.directory() ? null : entry.size())
                        .add(Document.COLUMN_LAST_MODIFIED, entry.modified());
            }
            return rows;
        });
        cursor.setNotificationUri(getContext().getContentResolver(), uri);
        return cursor;
    }

    private static String mimeType(MacFolderSession.Entry entry) {
        if (entry.directory()) {
            return Document.MIME_TYPE_DIR;
        }
        int dot = entry.name().lastIndexOf('.');
        if (dot > 0) {
            String extension = entry.name().substring(dot + 1).toLowerCase(Locale.ROOT);
            String type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension);
            if (type != null) {
                return type;
            }
        }
        return "application/octet-stream";
    }

    @Override
    public boolean isChildDocument(String parentDocumentId, String documentId) {
        try {
            return request(session -> session.child(parentDocumentId, documentId));
        } catch (FileNotFoundException e) {
            return false;
        }
    }

    @Override
    public String createDocument(String parentDocumentId, String mimeType, String displayName)
            throws FileNotFoundException {
        if (displayName == null || displayName.isEmpty() || displayName.equals(".")
                || displayName.equals("..") || displayName.indexOf('/') >= 0
                || displayName.indexOf('\0') >= 0) {
            throw new FileNotFoundException("Invalid file name.");
        }
        int uid = Binder.getCallingUid();
        MacFolderSession.Entry created = request(session -> session.create(parentDocumentId,
                displayName, Document.MIME_TYPE_DIR.equals(mimeType), uid));
        Uri children = DocumentsContract.buildChildDocumentsUri(AUTHORITY, parentDocumentId);
        notifyChange(getContext(), children);
        return created.id();
    }

    private synchronized Handler fileHandler() {
        if (mHandler == null) {
            HandlerThread thread = new HandlerThread("mac-folder-files");
            thread.start();
            mHandler = new Handler(thread.getLooper());
        }
        return mHandler;
    }

    @Override
    public ParcelFileDescriptor openDocument(String documentId, String mode,
            CancellationSignal signal) throws FileNotFoundException {
        // The Mac handles append and truncation. The proxy needs only the access bits.
        int access = ParcelFileDescriptor.parseMode(mode) & ParcelFileDescriptor.MODE_READ_WRITE;
        boolean truncate = mode.equals("w") || mode.equals("wt") || mode.equals("rwt");
        MacFolderSession session = activeSession();
        StorageManager storage = getContext().getSystemService(StorageManager.class);
        if (signal != null) {
            signal.throwIfCanceled();
        }
        if (session == null || storage == null) {
            throw new FileNotFoundException(UNAVAILABLE);
        }
        MacFolderOpens.Room room = MacFolderOpens.SHARED.reserve(Binder.getCallingUid());
        if (room == null) {
            throw new FileNotFoundException(UNAVAILABLE);
        }
        try (room) {
            String handle;
            // An open can wait behind another request.
            synchronized (session) {
                if (signal != null) {
                    signal.throwIfCanceled();
                }
                handle = session.open(documentId, mode, truncate);
            }
            MacFile file = new MacFile(session, handle, access, signal, room.keep());
            return file.open(storage, truncate);
        } catch (IOException | ErrnoException e) {
            if (signal != null) {
                signal.throwIfCanceled();
            }
            throw new FileNotFoundException(UNAVAILABLE);
        }
    }

    /**
     * The first call is hidden. Android allows it to an app signed with the platform key, which
     * Android.bp asks for. If a later Android refuses or drops it, sharing must go on with the
     * public call. Then a loop that breaks keeps its files counted until the service restarts.
     */
    private ParcelFileDescriptor openProxy(StorageManager storage, MacFile file)
            throws IOException {
        if (!mLoopsRefused) {
            try {
                return mLoops.open(file, loops -> storage.openProxyFileDescriptor(
                        file.mAccess, file, fileHandler(), loops));
            } catch (LinkageError | SecurityException e) {
                mLoopsRefused = true;
                Log.w(TAG, "Android refused the Mac folder's loop thread, using the public call: "
                        + e.getClass().getSimpleName());
            }
        }
        return storage.openProxyFileDescriptor(file.mAccess, file, fileHandler());
    }

    private final class MacFile extends ProxyFileDescriptorCallback
            implements MacFolderLoops.OpenFile {
        private final MacFolderSession mSession;
        private final String mHandle;
        private final int mAccess;
        private final CancellationSignal mSignal;
        private final MacFolderOpens.Room mRoom;
        private final AtomicBoolean mReleased = new AtomicBoolean();

        MacFile(MacFolderSession session, String handle, int access, CancellationSignal signal,
                MacFolderOpens.Room room) {
            mSession = session;
            mHandle = handle;
            mAccess = access;
            mSignal = signal;
            mRoom = room;
        }

        ParcelFileDescriptor open(StorageManager storage, boolean truncate)
                throws IOException, ErrnoException {
            ParcelFileDescriptor descriptor = null;
            try {
                checkAccess("open");
                // Proxy setup can call onGetSize, which needs the session monitor.
                descriptor = openProxy(storage, this);
                if (descriptor == null) {
                    throw new IOException(UNAVAILABLE);
                }
                synchronized (mSession) {
                    checkAccess("open");
                    if (truncate) {
                        // This commits the open. A later cancellation applies to subsequent I/O.
                        mSession.truncate(mHandle, () -> mReleased.get() || cancelled());
                    }
                }
                return descriptor;
            } catch (IOException | ErrnoException | RuntimeException e) {
                // Closing a newly created proxy may also queue onRelease on the handler.
                try {
                    if (descriptor != null) {
                        descriptor.close();
                    }
                } finally {
                    release(true);
                }
                throw e;
            }
        }

        private boolean cancelled() {
            return mSignal != null && mSignal.isCanceled();
        }

        private void checkAccess(String operation) throws ErrnoException {
            if (cancelled()) {
                throw new ErrnoException(operation, OsConstants.ECANCELED);
            }
            if (mReleased.get() || activeSession() != mSession) {
                throw new ErrnoException(operation, OsConstants.EACCES);
            }
        }

        private <T> T perform(String operation, Request<T> request) throws ErrnoException {
            try {
                T result;
                synchronized (mSession) {
                    checkAccess(operation);
                    result = request.run(mSession);
                }
                checkAccess(operation);
                return result;
            } catch (IOException e) {
                checkAccess(operation);
                throw new ErrnoException(operation, OsConstants.EIO);
            }
        }

        @Override
        public long onGetSize() throws ErrnoException {
            return perform("size", session -> session.size(mHandle));
        }

        @Override
        public int onRead(long offset, int size, byte[] data) throws ErrnoException {
            if ((mAccess & ParcelFileDescriptor.MODE_READ_ONLY) == 0) {
                throw new ErrnoException("read", OsConstants.EBADF);
            }
            return perform("read", session -> session.read(mHandle, offset, size, data));
        }

        @Override
        public int onWrite(long offset, int size, byte[] data) throws ErrnoException {
            if ((mAccess & ParcelFileDescriptor.MODE_WRITE_ONLY) == 0) {
                throw new ErrnoException("write", OsConstants.EBADF);
            }
            // The proxy expects a full write. A host write can complete only part of it.
            int written = 0;
            do {
                int start = written;
                byte[] bytes = start == 0 ? data : Arrays.copyOfRange(data, start, size);
                int count = perform("write",
                        session -> session.write(mHandle, offset + start, size - start, bytes));
                if (count == 0 && size > 0) {
                    throw new ErrnoException("write", OsConstants.EIO);
                }
                written += count;
            } while (written < size);
            return written;
        }

        @Override
        public void onFsync() throws ErrnoException {
            perform("fsync", session -> {
                session.sync(mHandle);
                return null;
            });
        }

        @Override
        public void onRelease() {
            release(false);
        }

        @Override
        public void abandon() {
            release(true);
        }

        private void release(boolean incomplete) {
            if (!mReleased.compareAndSet(false, true)) {
                return;
            }
            mLoops.closed(this);
            try {
                if (incomplete) {
                    mSession.abandon(mHandle);
                } else {
                    mSession.close(mHandle);
                }
            } catch (IOException ignored) {
                // The Mac also closes its handles on disconnect.
            } finally {
                mRoom.release();
            }
            if ((mAccess & ParcelFileDescriptor.MODE_WRITE_ONLY) != 0
                    && MacFolderSession.current() == mSession) {
                notifyChange(getContext(), DOCUMENTS);
            }
        }
    }
}
