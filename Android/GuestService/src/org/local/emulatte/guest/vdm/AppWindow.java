package org.local.emulatte.guest.vdm;

import static org.local.emulatte.guest.vdm.Protocol.integer;
import static org.local.emulatte.guest.vdm.Protocol.string;

import android.app.ActivityOptions;
import android.companion.virtual.ActivityPolicyExemption;
import android.companion.virtual.VirtualDeviceManager.VirtualDevice;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.hardware.display.VirtualDisplayConfig;
import android.hardware.input.VirtualKeyEvent;
import android.hardware.input.VirtualKeyboard;
import android.hardware.input.VirtualKeyboardConfig;
import android.hardware.input.VirtualTouchEvent;
import android.hardware.input.VirtualTouchscreen;
import android.hardware.input.VirtualTouchscreenConfig;
import android.util.Log;
import android.view.WindowManager;

import org.json.JSONException;
import org.json.JSONObject;
import org.local.emulatte.guest.VdmChannel;

import java.util.concurrent.Executor;
import java.util.function.Consumer;

final class AppWindow implements AutoCloseable {
    private static final int FLAGS = DisplayManager.VIRTUAL_DISPLAY_FLAG_TRUSTED
            | DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC
            | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY
            | DisplayManager.VIRTUAL_DISPLAY_FLAG_SECURE;

    final long id;
    final String packageName;
    final int displayId;
    private final VirtualDevice mDevice;
    private final Geometry mAxes;
    private final boolean mCpu;
    private VirtualDisplay mDisplay;
    private VirtualTouchscreen mTouch;
    private VirtualKeyboard mKeyboard;
    private Geometry mSize;
    long generation;
    FrameStream frames;

    AppWindow(VirtualDevice device, PackageManager packages, JSONObject request, long generation,
            Executor executor, Consumer<AppWindow> stopped) {
        id = Protocol.number(request, "window");
        packageName = string(request, "package");
        mDevice = device;
        mAxes = mSize = Protocol.geometry(request);
        mCpu = switch (string(request, "mode")) {
            case "cpu" -> true;
            case "gpu" -> false;
            default -> throw new IllegalArgumentException("unknown frame mode");
        };
        this.generation = generation;
        frames = new FrameStream(id, generation, mSize, mCpu);
        try {
            String name = "Emulatte " + id;
            VirtualDisplayConfig config = new VirtualDisplayConfig.Builder(name,
                    mSize.width(), mSize.height(), mSize.density())
                    .setFlags(FLAGS).setSurface(frames.surface).build();
            mDisplay = device.createVirtualDisplay(config, executor, new VirtualDisplay.Callback() {
                @Override
                public void onStopped() {
                    stopped.accept(AppWindow.this);
                }
            });
            if (mDisplay == null) {
                throw new IllegalStateException("virtual display creation failed");
            }
            displayId = mDisplay.getDisplay().getDisplayId();
            allow(packageName);
            allow(packages.getPermissionControllerPackageName());
            allow("com.android.intentresolver");
            // Stock ResolverActivity lives in the framework package. Exempt only that component.
            device.addActivityPolicyExemption(new ActivityPolicyExemption.Builder()
                    .setDisplayId(displayId).setComponentName(new ComponentName(
                            "android", "com.android.internal.app.ResolverActivity")).build());
            Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*");
            for (ResolveInfo info : packages.queryIntentActivities(picker,
                    PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_SYSTEM_ONLY))) {
                allow(info.activityInfo.packageName);
            }
            ime(string(request, "ime"));
            mTouch = device.createVirtualTouchscreen(
                    new VirtualTouchscreenConfig.Builder(mAxes.width(), mAxes.height())
                            .setInputDeviceName(name + " touch " + displayId)
                            .setAssociatedDisplayId(displayId).build());
            mKeyboard = device.createVirtualKeyboard(new VirtualKeyboardConfig.Builder()
                    .setInputDeviceName(name + " keys " + displayId)
                    .setAssociatedDisplayId(displayId).build());
        } catch (Throwable failure) {
            close();
            throw failure;
        }
    }

    private void allow(String name) {
        mDevice.addActivityPolicyExemption(new ActivityPolicyExemption.Builder()
                .setDisplayId(displayId).setPackageName(name).build());
    }

    void ime(String policy) {
        mDevice.setDisplayImePolicy(displayId, switch (policy) {
            case "local" -> WindowManager.DISPLAY_IME_POLICY_LOCAL;
            case "hide" -> WindowManager.DISPLAY_IME_POLICY_HIDE;
            case "fallback" -> WindowManager.DISPLAY_IME_POLICY_FALLBACK_DISPLAY;
            default -> throw new IllegalArgumentException("unknown IME policy");
        });
    }

    void launch(Context context, VdmChannel channel, String activity) {
        Intent intent = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                .setPackage(packageName);
        boolean exported = context.getPackageManager().queryIntentActivities(intent,
                PackageManager.ResolveInfoFlags.of(0)).stream().anyMatch(info ->
                        info.activityInfo.exported && activity.equals(info.activityInfo.name));
        if (!exported || !channel.unlocked()) {
            throw new IllegalArgumentException("launcher unavailable");
        }
        intent.setClassName(packageName, activity)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK);
        context.startActivity(intent, ActivityOptions.makeBasic()
                .setLaunchDisplayId(displayId).toBundle());
    }

    void resize(Geometry size, long next) {
        FrameStream replacement = new FrameStream(id, next, size, mCpu);
        try {
            mDisplay.resize(size.width(), size.height(), size.density());
            mDisplay.setSurface(replacement.surface);
        } catch (Throwable failure) {
            replacement.close();
            mDisplay.resize(mSize.width(), mSize.height(), mSize.density());
            throw failure;
        }
        FrameStream previous = frames;
        frames = replacement;
        mSize = size;
        generation = next;
        previous.close();
    }

    void touch(JSONObject request) {
        TouchPhase phase = TouchPhase.parse(string(request, "action"));
        VirtualTouchEvent.Builder event = new VirtualTouchEvent.Builder()
                .setAction(switch (phase) {
                    case DOWN -> VirtualTouchEvent.ACTION_DOWN;
                    case MOVE -> VirtualTouchEvent.ACTION_MOVE;
                    case UP -> VirtualTouchEvent.ACTION_UP;
                    case CANCEL -> VirtualTouchEvent.ACTION_CANCEL;
                })
                .setPointerId(integer(request, "pointer"))
                .setToolType(phase == TouchPhase.CANCEL
                        ? VirtualTouchEvent.TOOL_TYPE_PALM : VirtualTouchEvent.TOOL_TYPE_FINGER)
                .setX(Geometry.axis(integer(request, "x"), mSize.width(), mAxes.width()))
                .setY(Geometry.axis(integer(request, "y"), mSize.height(), mAxes.height()));
        if (phase.touching) {
            // Without pressure Android delivers hover events and no tap.
            event.setPressure(TouchPhase.FULL_PRESSURE)
                    .setMajorAxisSize(TouchPhase.CONTACT_SIZE);
        }
        mTouch.sendTouchEvent(event.build());
    }

    void key(JSONObject request) {
        int action = switch (string(request, "action")) {
            case "down" -> VirtualKeyEvent.ACTION_DOWN;
            case "up" -> VirtualKeyEvent.ACTION_UP;
            default -> throw new IllegalArgumentException("unknown key action");
        };
        mKeyboard.sendKeyEvent(new VirtualKeyEvent.Builder()
                .setAction(action).setKeyCode(integer(request, "keyCode")).build());
    }

    JSONObject header() throws JSONException {
        return Protocol.window(id, generation).put("display", displayId);
    }

    @Override
    public void close() {
        if (mKeyboard != null) cleanup(mKeyboard::close);
        if (mTouch != null) cleanup(mTouch::close);
        if (mDisplay != null) cleanup(mDisplay::release);
        cleanup(frames::close);
    }

    static void cleanup(Runnable action) {
        try {
            action.run();
        } catch (RuntimeException e) {
            Log.w("EmulatteVDM", "release failed: " + e.getClass().getSimpleName());
        }
    }
}
