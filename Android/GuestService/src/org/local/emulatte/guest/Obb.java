package org.local.emulatte.guest;

import android.app.AppOpsManager;
import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.os.Environment;
import android.os.Process;
import android.os.SystemClock;
import android.os.storage.StorageManager;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructStat;
import android.util.JsonWriter;
import android.util.Log;

import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;

/** Only the primary shared volume for the foreground user. */
final class Obb {
    private static final String TAG = "EmulatteGuestService";

    private Obb() {}

    /**
     * Restarts the service once if Android started it before the image allowed it as an install
     * source. ProcessList gives the group to a process with the installer's storage view, and
     * ActivityManager starts a persistent app again when it exits.
     */
    static void awaitAccess(Context context) {
        try {
            boolean held = ObbRestart.inGroup(
                    Files.readString(Path.of("/proc/self/status")), Process.EXT_OBB_RW_GID);
            String boot = Files.readString(Path.of("/proc/sys/kernel/random/boot_id")).trim();
            Path record = context.getNoBackupFilesDir().toPath().resolve("obb-restart");
            if (ObbRestart.due(held, record, boot, () -> installSource(context),
                    SystemClock::elapsedRealtime, SystemClock::sleep)) {
                Log.i(TAG, "restarting for expansion file access");
                Process.killProcess(Process.myPid());
            }
        } catch (IOException | RuntimeException e) {
            // The service still works without expansion files.
            Log.w(TAG, "could not check expansion file access", e);
        }
    }

    private static ObbRestart.Grant installSource(Context context) {
        int mode = context.getSystemService(AppOpsManager.class).unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_REQUEST_INSTALL_PACKAGES, Process.myUid(),
                context.getPackageName());
        return switch (mode) {
            case AppOpsManager.MODE_ALLOWED -> ObbRestart.Grant.ALLOWED;
            case AppOpsManager.MODE_DEFAULT -> ObbRestart.Grant.UNSET;
            default -> ObbRestart.Grant.DENIED;
        };
    }

    private record Folder(Path path, ObbFiles.Owner owner, StorageRoot volume) {
        void verify(Context context) throws RequestException {
            // The volume or package can change while Android answers the lock queries.
            AppPackages.requireUnlocked(context);
            volume.requirePrimary(Environment.buildExternalStorageAndroidObbDirs());
            owner.requireSame(requireInstalled(context, path.getFileName().toString()));
        }
    }

    /** Returns the check to run after the caller finishes encoding the reply. */
    static Wire.AccessCheck list(Context context, JSONObject request, JsonWriter json)
            throws RequestException, IOException {
        Folder expansion = directory(context, request);
        json.name("versionCode").value(expansion.owner().versionCode());
        json.name("updated").value(expansion.owner().updated());
        json.name("files").beginArray();
        ObbFiles.list(expansion.path(), (name, size) -> json.beginObject()
                .name("name").value(name).name("size").value(size)
                .name("allocated").value(allocated(expansion.path().resolve(name), size))
                .endObject());
        json.endArray();
        // The directory may not exist yet. Its parent does and is on the same disk.
        Path root = expansion.path().getParent();
        json.name("free").value(ObbFiles.room(root, reserve(context, root)));
        return () -> expansion.verify(context);
    }

    private static long allocated(Path file, long size) {
        try {
            StructStat stat = Os.lstat(file.toString());
            if (OsConstants.S_ISREG(stat.st_mode) && stat.st_size == size) {
                return ObbFiles.replacementCredit(size, stat.st_blocks, stat.st_nlink);
            }
        } catch (ErrnoException ignored) {
            // The file may have disappeared since the listing.
        }
        return 0;
    }

    static void remove(Context context, JSONObject request) throws RequestException, IOException {
        Folder expansion = directory(context, request);
        Path target = ObbFiles.destination(expansion.path(),
                RequestHandler.requireString(request, "name"));
        ObbFiles.remove(target, () -> expansion.verify(context));
    }

    static void receive(Context context, JSONObject request, FileInputStream in)
            throws RequestException, IOException {
        Folder expansion = directory(context, request);
        if (request.has("versionCode")) {
            expansion.owner().requireVersion(RequestHandler.requireInteger(request, "versionCode"));
        }
        if (request.has("updated")) {
            expansion.owner().requireUpdate(RequestHandler.requireInteger(request, "updated"));
        }
        Path directory = expansion.path();
        Path target = ObbFiles.destination(directory, RequestHandler.requireString(request, "name"));
        long size = RequestHandler.requireInteger(request, "size");
        if (size < 0) {
            throw new RequestException("size must be non-negative");
        }
        expansion.verify(context);
        File folder = directory.toFile();
        if (!folder.mkdir() && !Files.isDirectory(directory, LinkOption.NOFOLLOW_LINKS)) {
            throw new RequestException("Android could not open the expansion directory.");
        }
        // A directory created after install needs the game's UID and default ACL.
        // Retry if a previous transfer stopped between mkdir and fixup.
        expansion.verify(context);
        try {
            if (Os.lstat(folder.getPath()).st_uid == Process.myUid()) {
                context.getSystemService(StorageManager.class).fixupAppDir(folder);
            }
            if (Os.lstat(folder.getPath()).st_uid != expansion.owner().uid()) {
                throw new RequestException("Android could not assign the expansion directory.");
            }
        } catch (ErrnoException e) {
            throw new RequestException("Android could not check the expansion directory.");
        }
        ObbFiles.receive(target, in, size, reserve(context, directory),
                () -> AppPackages.requireUnlocked(context), () -> {
            DownloadImport.requireConnected(in);
            expansion.verify(context);
        });
    }

    /** The free space below which Android considers itself low on storage. */
    private static long reserve(Context context, Path path) {
        return context.getSystemService(StorageManager.class).getStorageLowBytes(path.toFile());
    }

    /**
     * Run this before Android installs a package too, because the install itself hands over the
     * directory. Returns the volume we checked, or null if only visible packages could be compared.
     */
    static StorageRoot refuseSharedStorage(Context context, String packageName)
            throws RequestException, IOException {
        AppPackages.refuseSharedStorage(context, packageName);
        File[] roots = Environment.buildExternalStorageAndroidObbDirs();
        if (roots.length == 0 || !roots[0].canWrite()) {
            return null;
        }
        StorageRoot volume = StorageRoot.read(roots[0]);
        ObbFiles.refuseSharedDirectory(volume.path(), packageName);
        return volume;
    }

    private static Folder directory(Context context, JSONObject request)
            throws RequestException, IOException {
        AppPackages.requireUnlocked(context);
        String packageName = RequestHandler.requireString(request, "package");
        Arguments.packageName(packageName);
        ObbFiles.Owner owner = requireInstalled(context, packageName);
        StorageRoot volume = refuseSharedStorage(context, packageName);
        // A one-session install grant does not give this process the installer mount.
        if (volume == null) {
            if (installSource(context) == ObbRestart.Grant.ALLOWED) {
                throw new RequestException(
                        "Restart Android for expansion file access.", "unavailable");
            }
            throw new RequestException("Allow Emulatte Guest Service to install unknown apps "
                    + "in Android Settings, then restart Android for expansion file access.",
                    "refused");
        }
        Path directory = volume.path().resolve(packageName);
        if (Files.isSymbolicLink(directory)) {
            throw new RequestException("Invalid expansion directory.");
        }
        return new Folder(directory, owner, volume);
    }

    private static ObbFiles.Owner requireInstalled(Context context, String packageName)
            throws RequestException {
        try {
            PackageInfo info = context.getPackageManager().getPackageInfo(packageName,
                    PackageManager.PackageInfoFlags.of(0));
            return new ObbFiles.Owner(info.applicationInfo.uid, info.firstInstallTime,
                    info.getLongVersionCode(), info.lastUpdateTime);
        } catch (PackageManager.NameNotFoundException ignored) {
            // Hidden packages are unavailable too.
        }
        throw AppPackages.notInstalled(packageName);
    }
}
