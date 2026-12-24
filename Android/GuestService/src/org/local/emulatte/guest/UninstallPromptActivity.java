package org.local.emulatte.guest;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.ActivityOptions;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Display;

import java.util.UUID;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Holds Android's uninstall confirmation in a task of its own. Android has no call that withdraws an
 * uninstall which is waiting for the user, unlike an install session. Removing this task is how a
 * closed connection takes the prompt off the screen.
 *
 * <p>It asks the confirmation for a result only to learn that it has closed, so this activity never
 * stays behind as an invisible layer that takes touches. The outcome comes from PackageInstaller.
 */
public final class UninstallPromptActivity extends Activity {
    private static final String TAG = "EmulatteGuestService";
    private static final String EXTRA_REQUEST = "org.local.emulatte.guest.UNINSTALL_REQUEST";
    private static final String FAILURE = "could not open Android's uninstall confirmation";
    private static final int NOT_LAUNCHED = -1;
    private static final int CONFIRM = 1;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final AtomicReference<Request> PENDING = new AtomicReference<>();

    private Request mRequest;

    static final class Request implements AutoCloseable {
        private final String mId = UUID.randomUUID().toString();
        private final Context mContext;
        private volatile Intent mPrompt;
        private volatile boolean mFailed;
        private volatile RequestException mDenied;
        private volatile boolean mClosed;
        // Only the main thread touches the activity, including during configuration changes.
        private UninstallPromptActivity mActivity;
        private volatile int mTaskId = NOT_LAUNCHED;

        private Request(Context context) {
            mContext = context;
        }

        static Request begin(Context context) throws RequestException {
            Request request = new Request(context);
            if (!PENDING.compareAndSet(null, request)) {
                throw new RequestException("Another uninstall is pending", ManageRules.REFUSED);
            }
            return request;
        }

        /** Shows the confirmation that PackageInstaller asked for. */
        void show(Intent prompt) throws RequestException {
            mPrompt = prompt;
            try {
                Intent host = new Intent(mContext, UninstallPromptActivity.class)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK
                                | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS)
                        .putExtra(EXTRA_REQUEST, mId);
                mContext.startActivity(host, primaryDisplay());
            } catch (RuntimeException e) {
                Log.w(TAG, FAILURE, e);
                throw new RequestException(FAILURE);
            }
        }

        /** Throws if the confirmation could not be opened. */
        void check() throws RequestException {
            if (mDenied != null) {
                throw mDenied;
            }
            if (mFailed) {
                throw new RequestException(FAILURE);
            }
        }

        boolean closed() {
            if (mClosed || mTaskId == NOT_LAUNCHED) {
                return mClosed;
            }
            // Home finishes the noHistory installer. Android can queue its result until
            // this excluded task resumes, which may never happen. Count only our own task.
            for (ActivityManager.AppTask task
                    : mContext.getSystemService(ActivityManager.class).getAppTasks()) {
                ActivityManager.RecentTaskInfo info = task.getTaskInfo();
                if (info != null && info.taskId == mTaskId) {
                    return info.numActivities <= 1;
                }
            }
            return true;
        }

        @Override
        public void close() {
            PENDING.compareAndSet(this, null);
            MAIN.post(() -> {
                if (mActivity != null) {
                    // Also removes the confirmation above it, if that is still there.
                    mActivity.finishAndRemoveTask();
                } else if (mTaskId != NOT_LAUNCHED) {
                    removeTask();
                }
            });
        }

        /** Android can discard the stopped activity but keep its task and the confirmation. */
        private void removeTask() {
            try {
                for (ActivityManager.AppTask task
                        : mContext.getSystemService(ActivityManager.class).getAppTasks()) {
                    ActivityManager.RecentTaskInfo info = task.getTaskInfo();
                    if (info != null && info.taskId == mTaskId) {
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
        Request request = PENDING.get();
        if (request == null || !request.mId.equals(id)) {
            // The request ended or the process restarted. Never ask again for a stale one.
            finishAndRemoveTask();
            return;
        }
        mRequest = request;
        mRequest.mActivity = this;
        if (mRequest.mTaskId != NOT_LAUNCHED) {
            return;
        }
        try {
            AppPackages.requireUnlocked(this);
            // No NEW_TASK flag, so the confirmation joins this task and leaves with it.
            Intent prompt = mRequest.mPrompt
                    .setClassName("com.android.packageinstaller",
                            "com.android.packageinstaller.UninstallerActivity")
                    .putExtra(Intent.EXTRA_RETURN_RESULT, true);
            startActivityForResult(prompt, CONFIRM, primaryDisplay());
            // Publish the task ID to the worker only after Android has added the installer.
            mRequest.mTaskId = getTaskId();
        } catch (RequestException e) {
            mRequest.mDenied = e;
            finishAndRemoveTask();
        } catch (RuntimeException e) {
            Log.w(TAG, FAILURE, e);
            mRequest.mFailed = true;
            finishAndRemoveTask();
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == CONFIRM && mRequest != null) {
            mRequest.mClosed = true;
            finishAndRemoveTask();
        }
    }

    @Override
    protected void onDestroy() {
        if (mRequest != null && mRequest.mActivity == this) {
            mRequest.mActivity = null;
        }
        super.onDestroy();
    }
}
