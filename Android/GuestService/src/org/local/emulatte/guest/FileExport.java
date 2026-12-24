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
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/** Sends one document selected in Android after the Mac accepts its proposed name. */
final class FileExport {
    private static final String READ_ERROR = "Android could not read the selected file.";

    private FileExport() {}

    static void send(Context context, FileInputStream in, OutputStream out)
            throws RequestException, IOException, JSONException {
        requireUnlocked(context);
        StructPollfd socket = watch(in.getFD());
        try (ExportPickerActivity.Request picker = new ExportPickerActivity.Request()) {
            Uri uri = awaitSelection(picker.choose(context), socket);
            JSONObject metadata = reply(true);
            if (uri == null) {
                metadata.put("cancelled", true);
            } else {
                requireUnlocked(context);
                metadata.put("name", displayName(context.getContentResolver(), uri));
                requireUnlocked(context);
            }

            try {
                Wire.writeReply(out, metadata.toString());
                if (uri != null && accepted(in)) {
                    sendContents(context, uri, socket, new DataOutputStream(out));
                }
            } catch (Throwable ignored) {
                // From the first write onward, the server's catch-all would append an error
                // frame where the host expects file bytes. Close the connection instead.
            }
        }
    }

    private static Uri awaitSelection(Future<Uri> selection, StructPollfd socket)
            throws RequestException, IOException {
        StructPollfd[] connection = {socket};
        while (true) {
            try {
                return selection.get(1, TimeUnit.SECONDS);
            } catch (TimeoutException e) {
                // No host bytes are due until we send a name. The picker has no deadline.
                if (!connected(connection, 0)) {
                    throw new IOException("export connection closed");
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new RequestException("File selection was interrupted.");
            } catch (ExecutionException e) {
                throw new RequestException("Android could not select a file.");
            }
        }
    }

    private static StructPollfd watch(FileDescriptor fd) {
        StructPollfd poll = new StructPollfd();
        poll.fd = fd;
        poll.events = (short) OsConstants.POLLIN;
        return poll;
    }

    private static boolean connected(StructPollfd[] fds, int timeout) throws IOException {
        while (true) {
            try {
                Os.poll(fds, timeout);
                return fds[0].revents == 0;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) {
                    throw new IOException("could not check export connection");
                }
            }
        }
    }

    private static JSONObject reply(boolean ok) throws JSONException {
        return new JSONObject().put("v", RequestHandler.VERSION).put("ok", ok);
    }

    private static boolean accepted(FileInputStream in)
            throws IOException, RequestException, JSONException {
        JSONTokener tokens = new JSONTokener(Wire.readRequest(in));
        return tokens.nextValue() instanceof JSONObject request && tokens.nextClean() == 0
                && RequestHandler.requireInteger(request, "v") == RequestHandler.VERSION
                && "file.accept".equals(request.opt("op"));
    }

    private static void requireUnlocked(Context context) throws RequestException {
        if (!GuestApplication.sharingAllowed(context)) {
            throw new RequestException("Unlock Android to transfer files.");
        }
    }

    private static String displayName(ContentResolver resolver, Uri uri) throws RequestException {
        String[] columns = {OpenableColumns.DISPLAY_NAME};
        try (Cursor cursor = resolver.query(uri, columns, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                int column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                String name = column < 0 ? null : cursor.getString(column);
                if (name != null && !name.isBlank() && !name.equals(".") && !name.equals("..")
                        && !name.contains("/") && !name.contains("\\") && !name.contains(":")
                        && name.chars().noneMatch(Character::isISOControl)) {
                    return name;
                }
            }
            // Never use a provider's URI or document ID as a suggested file name.
            return "Android file";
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

    private static void sendContents(Context context, Uri uri, StructPollfd socket,
            DataOutputStream out) throws IOException, JSONException {
        boolean ok;
        boolean writingChunk = false;
        try (AssetFileDescriptor asset = open(context, uri);
                FileInputStream file = asset.createInputStream()) {
            // A local provider can supply a pipe. Watch the socket as well so a stalled
            // writer cannot keep the grant after the Mac cancels the transfer.
            StructPollfd[] sources = {socket, watch(file.getFD())};
            byte[] buffer = new byte[Wire.MAX_REQUEST_BYTES];
            while (true) {
                if (!connected(sources, -1)) {
                    return;
                }
                requireUnlocked(context);
                int count = file.read(buffer);
                if (count < 0) {
                    break;
                }
                if (count > 0) {
                    requireUnlocked(context);
                    writingChunk = true;
                    out.writeInt(count);
                    out.write(buffer, 0, count);
                    writingChunk = false;
                }
            }
            requireUnlocked(context);
            ok = true;
        } catch (RequestException | IOException | RuntimeException e) {
            // Provider failures leave a complete chunk boundary. A failed socket write may not.
            if (writingChunk || socket.revents != 0) {
                return;
            }
            ok = false;
        }
        out.writeInt(0);
        JSONObject result = reply(ok);
        if (!ok) {
            result.put("error", READ_ERROR);
        }
        Wire.writeReply(out, result.toString());
    }
}
