package org.local.emulatte.guest;

import android.content.ContentProviderOperation;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.content.OperationApplicationException;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.os.ParcelFileDescriptor;
import android.os.RemoteException;
import android.os.SystemClock;
import android.os.storage.StorageManager;
import android.provider.MediaStore;
import android.provider.MediaStore.Downloads;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.system.StructStat;
import android.webkit.MimeTypeMap;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.file.Path;
import java.nio.file.attribute.FileTime;
import java.util.ArrayList;
import java.util.Locale;
import java.util.UUID;

/** Streams one host file into Downloads and returns the name Android assigned it. */
final class DownloadImport {
    private static final String PENDING = Downloads.IS_PENDING + " = 1";

    private DownloadImport() {}

    static String receive(Context context, JSONObject request, FileInputStream in)
            throws RequestException, IOException, JSONException {
        String name = downloadName(RequestHandler.requireString(request, "name"));
        long size = RequestHandler.requireInteger(request, "size");
        FileTime modified = DownloadTime.parse(request.opt("modified"), System.currentTimeMillis());
        if (size < 0) {
            throw new RequestException("size must be non-negative");
        }

        ContentResolver resolver = context.getContentResolver();
        StorageRoot.Pending<Uri> created = null;
        try {
            requireUnlocked(context);
            ContentValues values = new ContentValues();
            String stagingName = pendingName(name);
            values.put(Downloads.DISPLAY_NAME, stagingName);
            values.put(Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/");
            values.put(Downloads.IS_PENDING, 1);
            created = StorageRoot.insert(
                    Environment::getExternalStorageDirectory,
                    () -> resolver.insert(Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY),
                            values), SystemClock::sleep);
            Uri pending = created.item();
            if (pending == null) {
                throw new RequestException("Android could not create a file in Downloads.");
            }

            StorageRoot volume = created.volume();
            volume.requirePrimary(Environment.getExternalStorageDirectory());
            write(context, pending, in, size, volume);
            if (modified != null) {
                requireUnlocked(context);
                volume.requirePrimary(Environment.getExternalStorageDirectory());
                setModified(resolver, pending, stagingName, modified);
            }
            // MediaProvider starts the batch transaction before choosing a unique destination.
            // Concurrent imports can stream independently without racing the final rename.
            ArrayList<ContentProviderOperation> operations = new ArrayList<>();
            operations.add(ContentProviderOperation.newUpdate(pending)
                    .withSelection(PENDING, null)
                    .withValue(Downloads.DISPLAY_NAME, name)
                    .withValue(Downloads.IS_PENDING, 0)
                    .withExpectedCount(1)
                    .build());
            requireUnlocked(context);
            volume.requirePrimary(Environment.getExternalStorageDirectory());
            requireConnected(in);
            resolver.applyBatch(MediaStore.AUTHORITY, operations);
            String savedName = publishedName(resolver, pending);
            created = null;
            volume.requirePrimary(Environment.getExternalStorageDirectory());
            return savedName;
        } catch (IOException | ErrnoException | RemoteException | OperationApplicationException
                | RuntimeException e) {
            // Provider errors can contain the file name or path. The server logs uncaught errors.
            throw new RequestException("Android could not confirm the download.");
        } finally {
            if (created != null && created.item() != null) {
                try {
                    // A row number on the new primary volume can belong to a different download.
                    created.volume().requirePrimary(Environment.getExternalStorageDirectory());
                    // A failed query can follow a successful publish.
                    resolver.delete(created.item(), PENDING, null);
                } catch (RequestException | RuntimeException ignored) {
                    // Leave expiry to MediaStore if the volume or provider is unavailable.
                }
            }
        }
    }

    private static void setModified(ContentResolver resolver, Uri pending, String stagingName,
            FileTime modified) {
        // Publishing clears DATE_MODIFIED. Set the underlying file time before the scan instead.
        try (Cursor cursor = resolver.query(pending, new String[] {Downloads.DATA}, PENDING, null, null)) {
            if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) {
                Path downloads = Environment.getExternalStoragePublicDirectory(
                        Environment.DIRECTORY_DOWNLOADS).toPath();
                DownloadTime.apply(downloads, Path.of(cursor.getString(0)), stagingName, modified);
            }
        } catch (IOException | RuntimeException ignored) {
            // If storage cannot preserve this optional time, keep the completed download.
        }
    }

    private static String downloadName(String name) throws RequestException {
        if (name.equals(".") || name.equals("..") || name.indexOf('/') >= 0
                || name.indexOf('\0') >= 0) {
            throw new RequestException("name must be a single file name");
        }
        // MediaProvider removes .nomedia in Downloads and treats expiry names as row state.
        if (name.equalsIgnoreCase(".nomedia")
                || name.matches("(?i)\\.(pending|trashed)-[0-9]+-[^/]+")) {
            return "_" + name;
        }
        return name;
    }

    private static String pendingName(String name) {
        // MediaProvider can reuse a same-name row before either writer opens it. It also logs
        // the path on open, so keep only a known extension for Android's MIME detection.
        String stem = UUID.randomUUID().toString();
        int dot = name.lastIndexOf('.');
        if (dot > 0) {
            String extension = name.substring(dot + 1).toLowerCase(Locale.ROOT);
            if (MimeTypeMap.getSingleton().hasExtension(extension)) {
                return stem + "." + extension;
            }
        }
        return stem;
    }

    private static void requireUnlocked(Context context) throws RequestException {
        GuestApplication.sharingState(context).require("Unlock Android to transfer files.");
    }

    private static void write(Context context, Uri uri, FileInputStream in, long size,
            StorageRoot volume) throws RequestException, IOException, ErrnoException {
        ParcelFileDescriptor file = context.getContentResolver().openFileDescriptor(uri, "rw");
        if (file == null) {
            throw new RequestException("Android could not open the new download.");
        }
        try (FileOutputStream out = new ParcelFileDescriptor.AutoCloseOutputStream(file)) {
            StructStat stat = Os.fstat(out.getFD());
            if (!OsConstants.S_ISREG(stat.st_mode) || stat.st_size != 0) {
                throw new RequestException("Android did not provide a new regular file.");
            }
            volume.requirePrimary(Environment.getExternalStorageDirectory());
            File root = volume.path().toFile();
            long reserve = context.getSystemService(StorageManager.class).getStorageLowBytes(root);
            try (DownloadSpace space = DownloadSpace.claim(size, root::getUsableSpace, reserve)) {
                Wire.copyExactly(in, out, size, () -> {
                    requireUnlocked(context);
                    space.check();
                }, space::written);
                Os.fsync(out.getFD());
                space.check();
            }
        }
    }

    static void requireConnected(FileInputStream in) throws RequestException {
        StructPollfd socket = new StructPollfd();
        try {
            socket.fd = in.getFD();
        } catch (IOException e) {
            throw new RequestException("Could not check the file transfer.");
        }
        socket.events = (short) OsConstants.POLLIN;
        StructPollfd[] sockets = {socket};
        while (true) {
            try {
                // After the declared bytes, readability means EOF or an invalid trailing payload.
                if (Os.poll(sockets, 0) != 0) {
                    throw new RequestException("The file transfer ended unexpectedly.");
                }
                return;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) {
                    throw new RequestException("Could not check the file transfer.");
                }
            }
        }
    }

    private static String publishedName(ContentResolver resolver, Uri uri) throws RequestException {
        String[] columns = {Downloads.DISPLAY_NAME};
        String published = Downloads.IS_PENDING + " = 0 AND " + Downloads.IS_TRASHED + " = 0";
        try (Cursor cursor = resolver.query(uri, columns, published, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                String name = cursor.getString(0);
                if (name != null && !name.isEmpty()) {
                    return name;
                }
            }
        }
        throw new RequestException("Android could not confirm the file name in Downloads.");
    }
}
