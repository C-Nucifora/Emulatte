package org.local.emulatte.guest;

import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Environment;
import android.os.storage.StorageManager;
import android.system.ErrnoException;
import android.system.Os;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;

/** Only the primary shared volume for the foreground user. */
final class Obb {
    private Obb() {}

    static JSONArray list(Context context, JSONObject request)
            throws RequestException, IOException, JSONException {
        Path directory = directory(context, request);
        JSONArray files = new JSONArray();
        for (ObbFiles.Entry file : ObbFiles.list(directory)) {
            files.put(new JSONObject().put("name", file.name()).put("size", file.size()));
        }
        DownloadImport.requireUnlocked(context);
        return files;
    }

    static void remove(Context context, JSONObject request) throws RequestException, IOException {
        Path target = ObbFiles.destination(directory(context, request),
                RequestHandler.requireString(request, "name"));
        DownloadImport.requireUnlocked(context);
        ObbFiles.remove(target);
    }

    static void receive(Context context, JSONObject request, FileInputStream in)
            throws RequestException, IOException {
        Path directory = directory(context, request);
        Path target = ObbFiles.destination(directory, RequestHandler.requireString(request, "name"));
        long size = RequestHandler.requireInteger(request, "size");
        if (size < 0) {
            throw new RequestException("size must be non-negative");
        }
        DownloadImport.requireUnlocked(context);
        File folder = directory.toFile();
        if (!folder.mkdir() && !Files.isDirectory(directory, LinkOption.NOFOLLOW_LINKS)) {
            throw new RequestException("Android could not open the expansion directory.");
        }
        // A directory created after install needs the game's UID and default ACL.
        // Retry if a previous transfer stopped between mkdir and fixup.
        String packageName = folder.getName();
        int uid = requireInstalled(context, packageName);
        try {
            if (Os.lstat(folder.getPath()).st_uid == android.os.Process.myUid()) {
                context.getSystemService(StorageManager.class).fixupAppDir(folder);
            }
            if (Os.lstat(folder.getPath()).st_uid != uid) {
                throw new RequestException("Android could not assign the expansion directory.");
            }
        } catch (ErrnoException e) {
            throw new RequestException("Android could not check the expansion directory.");
        }
        ObbFiles.receive(target, in, size, () -> DownloadImport.requireUnlocked(context), () -> {
            if (requireInstalled(context, packageName) != uid) {
                throw new RequestException("The app changed during the transfer.");
            }
            DownloadImport.requireConnected(in);
        });
    }

    private static Path directory(Context context, JSONObject request) throws RequestException {
        DownloadImport.requireUnlocked(context);
        String packageName = RequestHandler.requireString(request, "package");
        Arguments.packageName(packageName);
        requireInstalled(context, packageName);
        File[] roots = Environment.buildExternalStorageAndroidObbDirs();
        // A one-session install grant does not give this process the installer mount.
        if (roots.length == 0 || !roots[0].canWrite()) {
            throw new RequestException("Allow Emulatte Guest Service to install unknown apps "
                    + "in Android Settings, then restart Android for expansion file access.");
        }
        Path directory = roots[0].toPath().resolve(packageName);
        if (Files.isSymbolicLink(directory)) {
            throw new RequestException("Invalid expansion directory.");
        }
        return directory;
    }

    private static int requireInstalled(Context context, String packageName)
            throws RequestException {
        try {
            return context.getPackageManager().getPackageUid(packageName,
                    PackageManager.PackageInfoFlags.of(0));
        } catch (PackageManager.NameNotFoundException ignored) {
            // Hidden packages are unavailable too.
        }
        throw new RequestException("Install the app before accessing its expansion files.");
    }
}
