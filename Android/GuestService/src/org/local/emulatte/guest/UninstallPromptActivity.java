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
import java.util.concurrent.ConcurrentHashMap;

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
    private static final ConcurrentHashMap<String, Request> REQUESTS = new ConcurrentHashMap<>();

    private Request mRequest;

    static final class Request implements AutoCloseable {
        private final String mId = UUID.randomUUID().toString();
        private final Context mContext;
        private volatile Intent mPrompt;
        private volatile boolean mFailed;
        private volatile RequestException mDenied;
        private volatile boolean mClosed;
        // Only the main thread touches these, including during configuration changes.
        private UninstallPromptActivity mActivity;
        private int mTaskId = NOT_LAUNCHED;

        Request(Context context) {
            mContext = context;
        }

        /** Shows the confirmation that PackageInstaller asked for. */
        void show(Intent prompt) throws RequestException {
            mPrompt = prompt;
            REQUESTS.put(mId, this);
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

        /** True once the confirmation has closed and Android has told this activity. */
        boolean closed() {
            return mClosed;
        }

        @Override
        public void close() {
            REQUESTS.remove(mId);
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
            // The request ended or the process restarted. Never ask again for a stale one.
            finishAndRemoveTask();
            return;
        }
        mRequest.mActivity = this;
        if (mRequest.mTaskId != NOT_LAUNCHED) {
            return;
        }
        mRequest.mTaskId = getTaskId();
        try {
            AppPackages.requireUnlocked(this);
            // No NEW_TASK flag, so the confirmation joins this task and leaves with it.
            Intent prompt = mRequest.mPrompt.putExtra(Intent.EXTRA_RETURN_RESULT, true);
            startActivityForResult(prompt, CONFIRM, primaryDisplay());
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
