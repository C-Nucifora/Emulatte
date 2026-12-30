package org.local.emulatte.guest;

import android.app.Activity;
import android.app.ActivityClient;
import android.app.ActivityOptions;
import android.app.ActivityTaskManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.view.Display;

import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Future;

/** Lets the user choose one file and hands its read grant to the export service. */
public final class ExportPickerActivity extends Activity {
    private static final String EXTRA_REQUEST = "org.local.emulatte.guest.EXPORT_REQUEST";
    private static final int PICK_FILE = 1;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ConcurrentHashMap<String, Request> REQUESTS = new ConcurrentHashMap<>();

    private Request mRequest;

    static final class Request implements AutoCloseable {
        // Compare snapshots by identity. Android can reuse the token across recreations.
        private record Detached(IBinder token) {}

        private final String mId = UUID.randomUUID().toString();
        private final CompletableFuture<Uri> mResult = new CompletableFuture<>();
        private volatile Detached mDetached;
        private Context mContext;
        // Only the main thread touches these, including during configuration changes.
        private ExportPickerActivity mActivity;
        private boolean mLaunched;

        Future<Uri> choose(Context context) throws RequestException {
            mContext = context.getApplicationContext();
            REQUESTS.put(mId, this);
            try {
                // Give each connection its own task so closing one cannot dismiss another picker.
                Intent intent = new Intent(context, ExportPickerActivity.class)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK
                                | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS)
                        .putExtra(EXTRA_REQUEST, mId);
                context.startActivity(intent, primaryDisplay());
                return mResult;
            } catch (RuntimeException e) {
                throw new RequestException("Android could not open the file picker.");
            }
        }

        /** Called on the connection thread while waiting for the picker. */
        void checkTask() {
            Detached task = mDetached;
            if (task == null || mResult.isDone()) {
                return;
            }
            try {
                if (ActivityClient.getInstance().getTaskForActivity(task.token(), false)
                        != ActivityTaskManager.INVALID_TASK_ID) {
                    return;
                }
            } catch (RuntimeException ignored) {
                // A failed lookup says nothing about the task. Try on the next connection check.
                return;
            }
            MAIN.post(() -> {
                if (mDetached == task) {
                    mResult.complete(null);
                }
            });
        }

        void granted(Uri uri) {
            if (mResult.isDone()) {
                return;
            }
            if (finishPicker()) {
                mResult.complete(uri);
            } else {
                reject();
            }
        }

        /** Reject a pending choice and say whether its grant can be released. */
        boolean reject() {
            mResult.completeExceptionally(new RequestException("File selection failed."));
            // The connection can close before its cleanup runs on the main thread.
            return !REQUESTS.containsKey(mId) || mResult.isCompletedExceptionally()
                    || mResult.getNow(null) == null;
        }

        @Override
        public void close() {
            mResult.complete(null);
            REQUESTS.remove(mId);
            MAIN.post(() -> {
                ExportGrantService.release(mContext, this);
                if (!finishPicker()) {
                    // Retry after any queued lifecycle callbacks. The connection has closed.
                    MAIN.post(this::finishPicker);
                }
            });
        }

        private boolean finishPicker() {
            if (mActivity != null) {
                return mActivity.finishExportTask();
            }
            // Like finishAndRemoveTask(), using the discarded instance's activity record.
            Detached task = mDetached;
            try {
                return task == null || ActivityClient.getInstance().finishActivity(
                        task.token(), RESULT_CANCELED, null, FINISH_TASK_WITH_ROOT_ACTIVITY);
            } catch (RuntimeException ignored) {
                return false;
            }
        }
    }

    private boolean finishExportTask() {
        if (isFinishing()) {
            return true;
        }
        try {
            finishActivity(PICK_FILE);
        } catch (RuntimeException ignored) {
            // Removing the root can still close the whole task.
        }
        try {
            finishAndRemoveTask();
            return isFinishing();
        } catch (RuntimeException ignored) {
            return false;
        }
    }

    private static Bundle primaryDisplay() {
        return ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY).toBundle();
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        String id = getIntent().getStringExtra(EXTRA_REQUEST);
        mRequest = id == null ? null : REQUESTS.get(id);
        if (mRequest == null) {
            // The host disconnected or the process restarted. Never replay a stale selection.
            finishExportTask();
            return;
        }
        mRequest.mDetached = null;
        mRequest.mActivity = this;
        if (mRequest.mLaunched) {
            return;
        }
        mRequest.mLaunched = true;
        try {
            Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("*/*")
                    .putExtra(Intent.EXTRA_LOCAL_ONLY, true);
            ResolveInfo handler = getPackageManager().resolveActivity(picker,
                    PackageManager.ResolveInfoFlags.of(
                            PackageManager.MATCH_DEFAULT_ONLY | PackageManager.MATCH_SYSTEM_ONLY));
            if (handler == null) {
                fail();
                return;
            }
            picker.setClassName(handler.activityInfo.packageName, handler.activityInfo.name);
            startActivityForResult(picker, PICK_FILE, primaryDisplay());
        } catch (RuntimeException e) {
            fail();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        // Android can resume a closed picker after refusing to finish it.
        if (mRequest == null || (mRequest.mActivity == this && mRequest.mResult.isDone())) {
            finishExportTask();
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != PICK_FILE || mRequest == null || mRequest.mActivity != this
                || mRequest.mResult.isDone()) {
            return;
        }
        if (resultCode == RESULT_CANCELED) {
            mRequest.mResult.complete(null);
            finish();
            return;
        }
        try {
            Uri uri = data == null ? null : data.getData();
            if (resultCode != RESULT_OK || uri == null
                    || !ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())
                    || !isPrimaryAuthority(uri.getAuthority())
                    || data.getClipData() != null
                    || (data.getFlags() & Intent.FLAG_GRANT_READ_URI_PERMISSION) == 0) {
                fail();
                return;
            }
            // Removing a task also removes its grants. Wait for a separate owner.
            if (!ExportGrantService.hold(mRequest.mContext, mRequest, uri)) {
                fail();
            }
        } catch (RuntimeException e) {
            fail();
        }
    }

    // ContentProvider reads a user prefix before the last @ in the decoded
    // authority. A picker may offer documents from another Android profile.
    private static boolean isPrimaryAuthority(String authority) {
        if (authority == null || authority.isEmpty()) {
            return false;
        }
        int separator = authority.lastIndexOf('@');
        return separator < 0 || (separator == 1 && authority.startsWith("0@")
                && authority.length() > 2);
    }

    private void fail() {
        mRequest.reject();
        finish();
    }

    @Override
    protected void onDestroy() {
        if (mRequest != null && mRequest.mActivity == this) {
            mRequest.mActivity = null;
            mRequest.mDetached = new Request.Detached(getActivityToken());
            // Android can discard a stopped instance and recreate it to deliver the result.
            if (isFinishing() && !isChangingConfigurations()) {
                mRequest.mResult.complete(null);
            }
        }
        super.onDestroy();
    }
}
