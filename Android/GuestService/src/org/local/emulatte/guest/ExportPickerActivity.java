package org.local.emulatte.guest;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.ActivityOptions;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;

import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Future;

/** Owns the temporary read grant for one export, including while the Mac chooses a destination. */
public final class ExportPickerActivity extends Activity {
    private static final String EXTRA_REQUEST = "org.local.emulatte.guest.EXPORT_REQUEST";
    private static final int PICK_FILE = 1;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ConcurrentHashMap<String, Request> REQUESTS = new ConcurrentHashMap<>();

    private Request mRequest;

    static final class Request implements AutoCloseable {
        private final String mId = UUID.randomUUID().toString();
        private final CompletableFuture<Uri> mResult = new CompletableFuture<>();
        private Context mContext;
        // Only the main thread touches these, including during configuration changes.
        private ExportPickerActivity mActivity;
        private boolean mLaunched;
        private int mTaskId;

        Future<Uri> choose(Context context) throws RequestException {
            mContext = context;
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

        @Override
        public void close() {
            REQUESTS.remove(mId);
            MAIN.post(() -> {
                if (mActivity == null) {
                    if (mLaunched) {
                        removeTask();
                    }
                } else if (!mActivity.isFinishing()) {
                    mActivity.finishActivity(PICK_FILE);
                    mActivity.finishAndRemoveTask();
                }
            });
        }

        /** Android can discard the stopped activity but keep its task, picker and read grant. */
        private void removeTask() {
            try {
                for (ActivityManager.AppTask task
                        : mContext.getSystemService(ActivityManager.class).getAppTasks()) {
                    if (task.getTaskInfo().taskId == mTaskId) {
                        task.finishAndRemoveTask();
                        return;
                    }
                }
            } catch (RuntimeException ignored) {
                // The task can finish during the lookup.
            }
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
            finishAndRemoveTask();
            return;
        }
        mRequest.mActivity = this;
        if (mRequest.mLaunched) {
            return;
        }
        mRequest.mLaunched = true;
        mRequest.mTaskId = getTaskId();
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
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != PICK_FILE || mRequest == null || mRequest.mResult.isDone()) {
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
            // Keep the grant alive without covering the previous app during the save panel.
            moveTaskToBack(true);
            mRequest.mResult.complete(uri);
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
        mRequest.mResult.completeExceptionally(new RequestException("File selection failed."));
        finish();
    }

    @Override
    protected void onDestroy() {
        if (mRequest != null && mRequest.mActivity == this) {
            mRequest.mActivity = null;
            // Android can discard a stopped instance and recreate it to deliver the result.
            if (isFinishing() && !isChangingConfigurations()) {
                mRequest.mResult.complete(null);
            }
        }
        super.onDestroy();
    }
}
