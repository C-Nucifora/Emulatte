package org.local.emulatte.guest.vdm;

import static android.companion.AssociationRequest.DEVICE_PROFILE_NEARBY_DEVICE_STREAMING;
import static android.companion.virtual.VirtualDeviceParams.DEVICE_POLICY_CUSTOM;
import static android.companion.virtual.VirtualDeviceParams.POLICY_TYPE_ACTIVITY;
import static android.companion.virtual.VirtualDeviceParams.POLICY_TYPE_BLOCKED_ACTIVITY;
import static org.local.emulatte.guest.vdm.Protocol.number;
import static org.local.emulatte.guest.vdm.Protocol.string;

import android.app.ActivityOptions;
import android.app.KeyguardManager;
import android.app.role.RoleManager;
import android.companion.AssociationInfo;
import android.companion.AssociationRequest;
import android.companion.CompanionDeviceManager;
import android.companion.virtual.VirtualDeviceManager;
import android.companion.virtual.VirtualDeviceManager.VirtualDevice;
import android.companion.virtual.VirtualDeviceParams;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.IntentSender;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.os.Handler;
import android.os.UserHandle;
import android.util.Log;
import android.view.Display;

import org.json.JSONException;
import org.json.JSONObject;
import org.local.emulatte.guest.VdmChannel;

import java.io.IOException;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.atomic.AtomicReference;

/** The control connection owns the device. Frame connections borrow one reader each. */
public final class VdmSession implements VirtualDeviceManager.ActivityListener {
    private static final AtomicReference<VdmSession> ACTIVE = new AtomicReference<>();
    private static final String TAG = "EmulatteVDM";
    private static final boolean DEBUGGABLE = !"user".equals(Build.TYPE);

    private final Context mContext;
    private final VdmChannel mControl;
    private final String mId = UUID.randomUUID().toString();
    private final Map<Long, AppWindow> mWindows = new HashMap<>();
    private final LaunchTokens<IntentSender> mTokens = new LaunchTokens<>();
    private final FrameConnections<VdmChannel> mFrames = new FrameConnections<>();
    private final ExecutorService mCallbacks = Executors.newSingleThreadExecutor();
    private final Executor mExecutor = this::schedule;
    private VirtualDevice mDevice;
    private long mGeneration;
    private boolean mClosed;

    private VdmSession(Context context, VdmChannel control) {
        mContext = context;
        mControl = control;
    }

    public static void serve(Context context, JSONObject request, VdmChannel channel) {
        try {
            String refusal = channel.refusal();
            if (refusal != null) {
                channel.refuse(refusal);
                return;
            }
            if ("vdm.frames".equals(string(request, "op"))) {
                VdmSession owner = ACTIVE.get();
                if (owner == null || !owner.mId.equals(string(request, "session"))) {
                    channel.send(new JSONObject().put("error", "no matching session"));
                    return;
                }
                FrameStream frames = owner.frames(request);
                if (frames == null) {
                    channel.send(new JSONObject().put("error", "unknown window"));
                    return;
                }
                if (!owner.mFrames.add(channel)) {
                    channel.send(new JSONObject().put("error", "no matching session"));
                    return;
                }
                try {
                    frames.serve(channel, number(request, "generation"));
                } finally {
                    owner.mFrames.remove(channel);
                }
                return;
            }
            VdmSession session = new VdmSession(context, channel);
            if (!ACTIVE.compareAndSet(null, session)) {
                channel.send(new JSONObject().put("error", "VDM session already active"));
                return;
            }
            try {
                session.run();
            } finally {
                session.close();
                ACTIVE.compareAndSet(session, null);
            }
        } catch (IOException ignored) {
            // A disconnected socket may have a partial frame. Never append an error.
        } catch (Throwable failure) {
            log("stream stopped", failure);
        }
    }

    // A first device run needs the reason, not only the exception class.
    private static void log(String what, Throwable failure) {
        if (DEBUGGABLE) {
            Log.w(TAG, what, failure);
        } else {
            Log.w(TAG, what + ": " + Failure.kind(failure));
        }
    }

    private static JSONObject error(Throwable failure) throws JSONException {
        JSONObject reply = new JSONObject().put("error", Failure.kind(failure));
        String detail = Failure.detail(failure, DEBUGGABLE);
        return detail == null ? reply : reply.put("detail", detail);
    }

    private synchronized FrameStream frames(JSONObject request) {
        AppWindow window = mWindows.get(number(request, "window"));
        return window == null ? null : window.frames;
    }

    // Do not wait for the session monitor. A writer may hold it while blocked in vsock.
    private void stopStreams() {
        mControl.stop();
        for (VdmChannel frame : mFrames.close()) frame.stop();
    }

    private void checkAccess() {
        if (!mControl.unlocked()) stopStreams();
    }

    private void run() throws IOException, JSONException {
        BroadcastReceiver lock = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                stopStreams();
            }
        };
        IntentFilter filter = new IntentFilter(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_USER_BACKGROUND);
        mContext.registerReceiver(lock, filter, Context.RECEIVER_NOT_EXPORTED);
        try {
            watchLock();
        } finally {
            mContext.unregisterReceiver(lock);
        }
    }

    private void watchLock() throws IOException, JSONException {
        KeyguardManager keyguard = mContext.getSystemService(KeyguardManager.class);
        // A nonsecure keyguard can appear at boot. Always consult SharingState again.
        KeyguardManager.KeyguardLockedStateListener listener = showing -> checkAccess();
        keyguard.addKeyguardLockedStateListener(mContext.getMainExecutor(), listener);
        try {
            watchDisplay();
        } finally {
            keyguard.removeKeyguardLockedStateListener(listener);
        }
    }

    private void watchDisplay() throws IOException, JSONException {
        // The virtual display group can stay awake and suppress ACTION_SCREEN_OFF.
        DisplayManager displays = mContext.getSystemService(DisplayManager.class);
        DisplayManager.DisplayListener listener = new DisplayManager.DisplayListener() {
            @Override public void onDisplayAdded(int id) {}
            @Override public void onDisplayChanged(int id) {
                if (id == Display.DEFAULT_DISPLAY) checkAccess();
            }
            @Override public void onDisplayRemoved(int id) {
                if (id == Display.DEFAULT_DISPLAY) stopStreams();
            }
        };
        displays.registerDisplayListener(listener, new Handler(mContext.getMainLooper()));
        try {
            if (!mControl.unlocked()) return;
            schedule(this::associate);
            while (true) {
                JSONObject command = mControl.read();
                if (!mControl.unlocked()) return;
                dispatch(command);
            }
        } finally {
            displays.unregisterDisplayListener(listener);
        }
    }

    // Never write to a socket on a framework callback thread. Serialize callbacks
    // with commands so a display cannot emit events before its open reply.
    private void schedule(Runnable callback) {
        try {
            mCallbacks.execute(() -> {
                synchronized (this) {
                    if (mClosed) return;
                    try {
                        if (!mControl.unlocked()) {
                            mControl.stop();
                            return;
                        }
                        callback.run();
                    } catch (Throwable failure) {
                        fail(failure);
                    }
                }
            });
        } catch (RejectedExecutionException ignored) {
            // A queued Binder callback arrived after teardown.
        }
    }

    private void fail(Throwable failure) {
        log("session failed", failure);
        try {
            if (!(failure instanceof IOException)) {
                mControl.send(error(failure));
            }
        } catch (Throwable ignored) {
            // The host may already have disconnected.
        } finally {
            mControl.stop();
        }
    }

    private void associate() {
        CompanionDeviceManager cdm = mContext.getSystemService(CompanionDeviceManager.class);
        for (AssociationInfo info : cdm.getMyAssociations()) {
            if (info.isSelfManaged()
                    && mContext.getSystemService(RoleManager.class)
                            .isRoleHeld(DEVICE_PROFILE_NEARBY_DEVICE_STREAMING)
                    && DEVICE_PROFILE_NEARBY_DEVICE_STREAMING.equals(info.getDeviceProfile())) {
                start(info);
                return;
            }
        }
        AssociationRequest request = new AssociationRequest.Builder().setSelfManaged(true)
                .setDisplayName("Emulatte Mac")
                .setDeviceProfile(DEVICE_PROFILE_NEARBY_DEVICE_STREAMING).build();
        cdm.associate(request, mExecutor, new CompanionDeviceManager.Callback() {
            @Override
            public void onAssociationPending(IntentSender sender) {
                try {
                    send(sender, Display.DEFAULT_DISPLAY);
                    mControl.send(new JSONObject().put("event", "pending"));
                } catch (Exception e) {
                    fail(e);
                }
            }

            @Override
            public void onAssociationCreated(AssociationInfo info) {
                start(info);
            }

            @Override
            public void onFailure(CharSequence error) {
                fail(new IllegalStateException("association failed"));
            }
        });
    }

    private void start(AssociationInfo association) {
        // A blocked cross-task policy would also reject exempt pickers in new tasks.
        // The activity policy checks every target package, including same-task links.
        VirtualDeviceParams params = new VirtualDeviceParams.Builder().setName("Emulatte Mac")
                .setDevicePolicy(POLICY_TYPE_ACTIVITY, DEVICE_POLICY_CUSTOM)
                .setDevicePolicy(POLICY_TYPE_BLOCKED_ACTIVITY, DEVICE_POLICY_CUSTOM).build();
        mDevice = mContext.getSystemService(VirtualDeviceManager.class)
                .createVirtualDevice(association.getId(), params);
        mDevice.addActivityListener(mExecutor, this);
        try {
            mControl.send(new JSONObject().put("event", "ready").put("session", mId)
                    .put("association", association.getId()).put("device", mDevice.getDeviceId()));
        } catch (IOException | JSONException e) {
            fail(e);
        }
    }

    private void send(IntentSender sender, int display) throws IntentSender.SendIntentException {
        if (!mControl.unlocked()) throw new SecurityException("locked");
        ActivityOptions options = ActivityOptions.makeBasic().setLaunchDisplayId(display)
                .setPendingIntentBackgroundActivityStartMode(
                        ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOW_ALWAYS);
        sender.sendIntent(mContext, 0, null, null, options.toBundle(), null, null);
    }

    private synchronized void dispatch(JSONObject command) throws IOException, JSONException {
        long request = number(command, "request");
        JSONObject reply;
        try {
            if (mDevice == null) throw new IllegalStateException("device not ready");
            reply = apply(command);
        } catch (RuntimeException | IntentSender.SendIntentException | LinkageError e) {
            log("command failed", e);
            reply = error(e);
        }
        mControl.send(reply.put("request", request));
    }

    private JSONObject apply(JSONObject command)
            throws IntentSender.SendIntentException, JSONException {
        String op = string(command, "op");
        if ("vdm.dismiss".equals(op)) {
            mTokens.discard(string(command, "ticket"));
            return new JSONObject();
        }
        long id = number(command, "window");
        AppWindow window = mWindows.get(id);
        if ("vdm.open".equals(op)) {
            if (window != null) throw new IllegalArgumentException("duplicate window");
            window = new AppWindow(mDevice, mContext.getPackageManager(), command,
                    ++mGeneration, mExecutor, this::stopped);
            mWindows.put(id, window);
            return window.header();
        }
        if (window == null || window.generation != number(command, "generation")) {
            throw new IllegalArgumentException("stale window");
        }
        switch (op) {
            case "vdm.launch" -> window.launch(mContext, mControl, string(command, "activity"));
            case "vdm.replay" -> send(mTokens.take(string(command, "ticket"), id,
                    window.packageName), window.displayId);
            case "vdm.touch" -> window.touch(command);
            case "vdm.key" -> window.key(command);
            case "vdm.ime" -> window.ime(string(command, "ime"));
            case "vdm.resize" -> window.resize(Protocol.geometry(command), ++mGeneration);
            case "vdm.close" -> remove(window);
            default -> throw new IllegalArgumentException("unknown operation");
        }
        return window.header();
    }

    private void remove(AppWindow window) {
        mWindows.remove(window.id);
        mTokens.close(window.id);
        window.close();
    }

    private void stopped(AppWindow window) {
        if (mWindows.get(window.id) == window) {
            event(window.displayId, "stopped", null, null);
            remove(window);
        }
    }

    private synchronized void close() {
        mClosed = true;
        mCallbacks.shutdown();
        // A stream waiting for a release would otherwise outlive the device and its lock check.
        for (VdmChannel frames : mFrames.close()) frames.stop();
        for (AppWindow window : mWindows.values()) window.close();
        mWindows.clear();
        if (mDevice != null) {
            AppWindow.cleanup(() -> mDevice.removeActivityListener(this));
            AppWindow.cleanup(mDevice::close);
        }
    }

    @Override
    public void onDisplayEmpty(int displayId) {
        event(displayId, "empty", null, null);
    }

    // Android 17 still calls this abstract method before the user-aware callback.
    @SuppressWarnings("deprecation")
    @Override
    public void onTopActivityChanged(int displayId, ComponentName top) {}

    @Override
    public void onTopActivityChanged(int displayId, ComponentName top, int userId) {
        if (userId == UserHandle.USER_SYSTEM) {
            event(displayId, "top", top, null);
        }
    }

    @Override
    public void onActivityLaunchBlocked(int displayId, ComponentName target, UserHandle user,
            IntentSender sender) {
        if (user.isSystem()) {
            event(displayId, "blocked", target, sender);
        }
    }

    private void event(int displayId, String type, ComponentName component, IntentSender sender) {
        for (AppWindow window : mWindows.values()) {
            if (window.displayId != displayId) continue;
            try {
                JSONObject event = window.header().put("event", type);
                if (component != null) {
                    event.put("package", component.getPackageName())
                            .put("activity", component.getClassName());
                    if (sender != null) {
                        event.put("ticket", mTokens.issue(window.id,
                                component.getPackageName(), sender));
                    }
                }
                mControl.send(event);
            } catch (IOException | JSONException e) {
                fail(e);
            }
            return;
        }
    }
}
