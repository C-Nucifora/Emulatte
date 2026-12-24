package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.app.KeyguardManager;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.os.UserManager;
import android.provider.MediaStore;
import android.provider.MediaStore.Downloads;
import android.webkit.MimeTypeMap;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;

/**
 * Hands imported Downloads files or plain text to one package on a chosen display using standard
 * Android share or view intents.
 */
final class ContentOffer {
    private static final String UNLOCK_REQUIRED = "Unlock Android to deliver dropped content.";
    private static final String UNSUPPORTED_CODE = "unsupported";
    private static final String LOCKED_CODE = "locked";

    private record ImportedFile(Uri uri, String mimeType) {}

    private final Context mContext;
    private final PackageManager mPackageManager;
    private final Displays mDisplays;

    ContentOffer(Context context, Displays displays) {
        mContext = context;
        mPackageManager = context.getPackageManager();
        mDisplays = displays;
    }

    void offer(JSONObject request) throws RequestException {
        String packageName = ContentOfferPlan.validatePackageName(
                RequestHandler.requireString(request, "package"));
        long display = RequestHandler.requireInteger(request, "display");

        boolean hasFiles = request.has("files");
        boolean hasText = request.has("text");
        if (hasFiles == hasText) {
            throw new RequestException(hasFiles
                    ? "specify either files or text, not both"
                    : "request must specify files or text");
        }
        List<String> fileNames = hasFiles ? parseFiles(request) : null;
        String text = hasText ? RequestHandler.requireString(request, "text") : null;

        requireUnlocked();
        int displayId = mDisplays.require(display);
        requireInstalled(packageName);

        List<Uri> uris = null;
        List<ContentOfferPlan.Candidate> candidates;
        if (fileNames != null) {
            List<ImportedFile> files = resolveDownloads(fileNames);
            uris = new ArrayList<>(files.size());
            List<String> mimeTypes = new ArrayList<>(files.size());
            for (ImportedFile file : files) {
                uris.add(file.uri());
                mimeTypes.add(file.mimeType());
            }
            candidates = ContentOfferPlan.planForFiles(mimeTypes);
        } else {
            candidates = ContentOfferPlan.planForText();
        }

        Intent intent = resolveIntent(packageName, candidates, uris, text);
        if (intent == null) {
            throw new RequestException(
                    packageName + " does not accept this content", UNSUPPORTED_CODE);
        }

        ActivityOptions options = ActivityOptions.makeBasic().setLaunchDisplayId(displayId);
        // Android may have locked during MediaStore and PackageManager lookups.
        requireUnlocked();
        try {
            mContext.startActivity(intent, options.toBundle());
        } catch (ActivityNotFoundException e) {
            throw new RequestException(
                    packageName + " does not accept this content", UNSUPPORTED_CODE);
        } catch (SecurityException e) {
            throw new RequestException("Android refused to open the offered content.");
        } catch (RuntimeException e) {
            // Keep offered text and file URIs out of error replies and logs.
            throw new RequestException("Android could not open the offered content.");
        }
    }

    private static List<String> parseFiles(JSONObject request) throws RequestException {
        if (!(request.opt("files") instanceof JSONArray array) || array.length() == 0) {
            throw new RequestException("files must be a non-empty array");
        }
        List<String> names = new ArrayList<>(array.length());
        for (int i = 0; i < array.length(); i++) {
            if (!(array.opt(i) instanceof String value)) {
                throw new RequestException("each file must be a non-empty string");
            }
            names.add(ContentOfferPlan.validateFileName(value));
        }
        return names;
    }

    private void requireUnlocked() throws RequestException {
        // Match GuestApplication.sharingAllowed, while marking a confirmed screen lock.
        try {
            UserManager users = mContext.getSystemService(UserManager.class);
            KeyguardManager keyguard = mContext.getSystemService(KeyguardManager.class);
            if (!users.isSystemUser() || !users.isUserForeground() || !users.isUserUnlocked()) {
                throw new RequestException(UNLOCK_REQUIRED);
            }
            if (keyguard.isDeviceLocked() || keyguard.isKeyguardLocked()) {
                throw new RequestException(UNLOCK_REQUIRED, LOCKED_CODE);
            }
        } catch (RuntimeException ignored) {
            throw new RequestException(UNLOCK_REQUIRED);
        }
    }

    private void requireInstalled(String packageName) throws RequestException {
        try {
            mPackageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0));
        } catch (PackageManager.NameNotFoundException e) {
            throw new RequestException(packageName + " is not installed");
        }
    }

    private List<ImportedFile> resolveDownloads(List<String> fileNames) throws RequestException {
        ContentResolver resolver = mContext.getContentResolver();
        Uri collection = Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
        String[] projection = {Downloads._ID, Downloads.MIME_TYPE};
        String selection = Downloads.DISPLAY_NAME + " = ? AND "
                + Downloads.RELATIVE_PATH + " = ? AND "
                + Downloads.IS_PENDING + " = 0 AND "
                + Downloads.IS_TRASHED + " = 0 AND "
                + Downloads.OWNER_PACKAGE_NAME + " = ?";
        String relativePath = Environment.DIRECTORY_DOWNLOADS + "/";
        String owner = mContext.getPackageName();
        String sortOrder = Downloads.DATE_MODIFIED + " DESC, " + Downloads._ID + " DESC";

        List<ImportedFile> result = new ArrayList<>(fileNames.size());
        for (String name : fileNames) {
            String[] args = {name, relativePath, owner};
            try (Cursor cursor = resolver.query(collection, projection, selection, args, sortOrder)) {
                if (cursor == null || !cursor.moveToFirst()) {
                    throw new RequestException("downloaded file not found: " + name);
                }
                long id = cursor.getLong(0);
                String mimeType = inferMimeType(name, cursor.getString(1));
                result.add(new ImportedFile(ContentUris.withAppendedId(collection, id), mimeType));
            } catch (RequestException e) {
                throw e;
            } catch (RuntimeException e) {
                // Provider exceptions can carry file paths or SQL details.
                throw new RequestException("Android could not look up the downloaded file.");
            }
        }
        return result;
    }

    private static String inferMimeType(String fileName, String storedMimeType) {
        String normalized = ContentOfferPlan.normalizeMimeType(storedMimeType);
        if (!ContentOfferPlan.MIME_OCTET_STREAM.equals(normalized)) {
            return normalized;
        }
        String extension = ContentOfferPlan.fileExtension(fileName);
        if (extension != null) {
            String guessed = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension);
            return ContentOfferPlan.normalizeMimeType(guessed);
        }
        return ContentOfferPlan.MIME_OCTET_STREAM;
    }

    private Intent resolveIntent(String packageName, List<ContentOfferPlan.Candidate> candidates,
            List<Uri> uris, String text) {
        for (ContentOfferPlan.Candidate candidate : candidates) {
            Intent intent = buildIntent(packageName, candidate, uris, text);
            List<String> allExported = matchingExportedActivities(intent, packageName);
            if (allExported.isEmpty()) {
                continue;
            }
            List<String> compatible = filterCompatible(
                    allExported, packageName, candidate);
            ContentOfferPlan.Target target = ContentOfferPlan.chooseTarget(allExported, compatible);
            if (target == null) {
                continue;
            }
            if (!target.usePackageResolver()) {
                intent.setClassName(packageName, target.componentName());
            }
            return intent;
        }
        return null;
    }

    private static Intent buildIntent(String packageName, ContentOfferPlan.Candidate candidate,
            List<Uri> uris, String text) {
        Intent intent = new Intent(candidate.action())
                .setPackage(packageName)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        if (candidate.needsReadGrant()) {
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        }
        if (uris == null) {
            intent.setType(candidate.mimeType());
            intent.putExtra(Intent.EXTRA_TEXT, text);
        } else if (candidate.dataUri()) {
            intent.setDataAndType(uris.get(0), candidate.mimeType());
        } else if (uris.size() == 1) {
            intent.setType(candidate.mimeType());
            intent.putExtra(Intent.EXTRA_STREAM, uris.get(0));
            intent.setClipData(buildClipData(candidate.mimeType(), uris));
        } else {
            intent.setType(candidate.mimeType());
            intent.putParcelableArrayListExtra(Intent.EXTRA_STREAM, new ArrayList<>(uris));
            intent.setClipData(buildClipData(candidate.mimeType(), uris));
        }
        return intent;
    }

    private static ClipData buildClipData(String mimeType, List<Uri> uris) {
        ClipData clip = new ClipData(
                new ClipDescription("", new String[] {mimeType}),
                new ClipData.Item(uris.get(0)));
        for (int i = 1; i < uris.size(); i++) {
            clip.addItem(new ClipData.Item(uris.get(i)));
        }
        return clip;
    }

    /**
     * Android matches wildcard MIME types like {@code *&#47;*} against any filter that declares a
     * MIME type. For multi-file wildcard intents, keep only activities that accept every distinct
     * file type in the drop.
     */
    private List<String> filterCompatible(List<String> allExported, String packageName,
            ContentOfferPlan.Candidate candidate) {
        if (!candidate.mimeType().contains("*") || candidate.requiredFileMimeTypes().isEmpty()) {
            return allExported;
        }
        List<String> remaining = new ArrayList<>(allExported);
        for (String requiredMime : candidate.requiredFileMimeTypes()) {
            Intent probe = new Intent(candidate.action())
                    .setPackage(packageName)
                    .setType(requiredMime);
            Set<String> matches = new LinkedHashSet<>(
                    matchingExportedActivities(probe, packageName));
            remaining.retainAll(matches);
            if (remaining.isEmpty()) {
                return remaining;
            }
        }
        return remaining;
    }

    private List<String> matchingExportedActivities(Intent intent, String packageName) {
        List<ResolveInfo> resolved = mPackageManager.queryIntentActivities(
                intent, PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_DEFAULT_ONLY));
        Set<String> names = new LinkedHashSet<>();
        for (ResolveInfo info : resolved) {
            if (info.activityInfo != null
                    && info.activityInfo.exported
                    && packageName.equals(info.activityInfo.packageName)) {
                names.add(info.activityInfo.name);
            }
        }
        return new ArrayList<>(names);
    }
}
