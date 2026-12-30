package org.local.emulatte.guest;

import android.content.ContentResolver;
import android.content.Context;
import android.content.res.AssetFileDescriptor;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.DataOutputStream;
import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Future;

/** Sends one document selected in Android after the Mac accepts its proposed name. */
final class FileExport {
    private static final String READ_ERROR = "Android could not read the selected file.";
    private static final String SIZE_ERROR = "The file is larger than the Mac has room for.";

    /** The provider's own claims. The size is -1 if it gives none, and can be wrong. */
    private record Details(String name, long size) {}

    private FileExport() {}

    static void send(Context context, FileInputStream in, OutputStream out)
            throws RequestException, IOException, JSONException {
        requireUnlocked(context);
        StructPollfd[] socket = {watch(in.getFD())};
        ExportStream.Check connected = () -> requireConnected(socket);
        // Leaving this block releases the export's read grant, even if the provider is stuck.
        try (ExportPickerActivity.Request picker = new ExportPickerActivity.Request();
                ExportStream stream = new ExportStream(connected)) {
            Uri uri = awaitSelection(picker.choose(context), () -> {
                connected.run();
                picker.checkTask();
            });
            JSONObject metadata = reply(true);
            if (uri == null) {
                metadata.put("cancelled", true);
            } else {
                requireUnlocked(context);
                Details details = stream.call(() -> details(context.getContentResolver(), uri));
                metadata.put("name", details.name());
                if (details.size() >= 0) {
                    metadata.put("size", details.size());
                }
                requireUnlocked(context);
            }

            try {
                Wire.writeReply(out, metadata.toString());
                if (uri != null) {
                    long limit = acceptedLimit(in);
                    sendContents(context, uri, stream, limit, new DataOutputStream(out));
                }
            } catch (Throwable ignored) {
                // From the first write onward, the server's catch-all would append an error
                // frame where the host expects file bytes. Close the connection instead.
            }
        }
    }

    private static Uri awaitSelection(Future<Uri> selection, ExportStream.Check connected)
            throws RequestException, IOException {
        try {
            // No host bytes are due until we send a name. The picker has no deadline.
            return ExportStream.await(selection, connected);
        } catch (ExecutionException e) {
            throw new RequestException("Android could not select a file.");
        }
    }

    private static StructPollfd watch(FileDescriptor fd) {
        StructPollfd poll = new StructPollfd();
        poll.fd = fd;
        poll.events = (short) OsConstants.POLLIN;
        return poll;
    }

    private static void requireConnected(StructPollfd[] socket) throws IOException {
        while (true) {
            try {
                Os.poll(socket, 0);
                break;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) {
                    throw new ExportStream.Disconnected();
                }
            }
        }
        if (socket[0].revents != 0) {
            throw new ExportStream.Disconnected();
        }
    }

    private static JSONObject reply(boolean ok) throws JSONException {
        return new JSONObject().put("v", RequestHandler.VERSION).put("ok", ok);
    }

    /** The most bytes the Mac will take. Older versions of the Mac app do not say. */
    private static long acceptedLimit(FileInputStream in)
            throws IOException, RequestException, JSONException {
        JSONTokener tokens = new JSONTokener(Wire.readRequest(in));
        if (!(tokens.nextValue() instanceof JSONObject request) || tokens.nextClean() != 0
                || RequestHandler.requireInteger(request, "v") != RequestHandler.VERSION
                || !"file.accept".equals(request.opt("op"))) {
            throw new RequestException("file.accept expected");
        }
        return request.has("limit")
                ? RequestHandler.requireInteger(request, "limit") : Long.MAX_VALUE;
    }

    private static void requireUnlocked(Context context) throws RequestException {
        GuestApplication.sharingState(context).require("Unlock Android to transfer files.");
    }

    private static Details details(ContentResolver resolver, Uri uri) throws RequestException {
        // Never use a provider's URI or document ID as a suggested file name.
        String name = "Android file";
        long size = -1;
        String[] columns = {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        try (Cursor cursor = resolver.query(uri, columns, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                int column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                String value = column < 0 ? null : cursor.getString(column);
                if (value != null && !value.isBlank() && !value.equals(".") && !value.equals("..")
                        && !value.contains("/") && !value.contains("\\") && !value.contains(":")
                        && value.chars().noneMatch(Character::isISOControl)) {
                    name = value;
                }
                column = cursor.getColumnIndex(OpenableColumns.SIZE);
                if (column >= 0 && !cursor.isNull(column)) {
                    size = cursor.getLong(column);
                }
            }
            return new Details(name, size);
        } catch (RuntimeException e) {
            throw new RequestException(READ_ERROR);
        }
    }

    private static AssetFileDescriptor open(Context context, Uri uri)
            throws RequestException, IOException {
        // The Mac's save panel can stay open indefinitely. Recheck before opening the URI.
        requireUnlocked(context);
        AssetFileDescriptor asset = context.getContentResolver().openAssetFileDescriptor(uri, "r");
        if (asset == null) {
            throw new RequestException(READ_ERROR);
        }
        return asset;
    }

    private static void sendContents(Context context, Uri uri, ExportStream stream, long limit,
            DataOutputStream out) throws IOException, JSONException {
        String error = null;
        try {
            AssetFileDescriptor asset = stream.open(() -> open(context, uri));
            // The picker's size can be stale. Check the open asset, which can still shrink
            // during a read. Pipes without a declared length report -1.
            long length = stream.call(asset::getLength);
            if (!stream.copy(stream.call(asset::createInputStream), length, out, limit,
                    () -> requireUnlocked(context))) {
                error = SIZE_ERROR;
            }
        } catch (ExportStream.Disconnected e) {
            return;
        } catch (RequestException | IOException | RuntimeException e) {
            // Provider failures leave a complete chunk boundary.
            error = READ_ERROR;
        }
        out.writeInt(0);
        JSONObject result = reply(error == null);
        if (error != null) {
            result.put("error", error);
        }
        Wire.writeReply(out, result.toString());
    }
}
