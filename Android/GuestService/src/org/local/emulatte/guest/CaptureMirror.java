package org.local.emulatte.guest;

import android.app.role.RoleManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.hardware.display.VirtualDisplayConfig;
import android.media.Image;
import android.media.ImageReader;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.view.Display;
import android.view.DisplayInfo;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

/** A protected mirror has no output surface until Android has blacked out a sensitive window. */
final class CaptureMirror {
    private VirtualDisplay mMirror;
    private long mNextLockCheck;
    private final Context mContext;
    private final DisplayManager mManager;
    private final CaptureSession mSession;
    private final StructPollfd mSocket = new StructPollfd();
    private final StructPollfd[] mPending = {mSocket};

    private CaptureMirror(Context context, CaptureSession session, FileDescriptor socket) {
        mContext = context;
        mManager = context.getSystemService(DisplayManager.class);
        mSession = session;
        mSocket.fd = socket;
    }

    static void stream(Context context, FileInputStream in, long display, String uniqueID,
            long duration, Consumer<String> log) throws RequestException {
        CaptureTrace trace = new CaptureTrace(log);
        try (CaptureSession session = CaptureSession.open(
                display, SystemClock.elapsedRealtime(), duration, trace)) {
            trace.step("accepted", "display=" + session.display);
            try {
                new CaptureMirror(context, session, in.getFD()).capture(uniqueID);
            } catch (Throwable e) {
                // After the first write even a partial pixel row must end in EOF, never JSON.
                trace.failed(e);
                if (!session.started()) {
                    if (e instanceof RequestException failure) throw failure;
                    throw CaptureSession.unavailable();
                }
            }
        }
    }

    private void capture(String uniqueID) throws Exception {
        CaptureTrace trace = mSession.trace;
        check();
        trace.step("sharing_allowed");
        checkPolicy();
        trace.step("policy_checked");
        DisplayInfo source = source(uniqueID);
        trace.step("source_checked");
        VirtualDisplayConfig config = config(source);
        trace.step("config_checked");
        try {
            new CaptureProbe(mSession, this::check, () -> {
                trace.step("fresh_yellow");
                check();
                mMirror = mManager.createVirtualDisplay(config);
                if (mMirror == null) throw trace.unavailable("mirror_null");
                Display output = mMirror.getDisplay();
                trace.step("mirror_created", "surface=false id=" + output.getDisplayId()
                        + " flags=" + output.getFlags() + " state=" + output.getState());
                checkMirror(mMirror, source);
                trace.step("mirror_checked");
            }).verify(mContext, mManager);
            trace.step("probe_released");
            VirtualDisplay mirror = mMirror;
            checkMirror(mirror, source);
            int flags = Os.fcntlInt(mSocket.fd, OsConstants.F_GETFL, 0);
            Os.fcntlInt(mSocket.fd, OsConstants.F_SETFL, flags | OsConstants.O_NONBLOCK);
            try (ImageReader reader = ImageReader.newInstance(source.logicalWidth,
                    source.logicalHeight, PixelFormat.RGBA_8888, 2)) {
                Semaphore ready = new Semaphore(0);
                reader.setOnImageAvailableListener(r -> ready.release(),
                        new Handler(Looper.getMainLooper()));
                trace.step("output_reader_created");
                mirror.setSurface(reader.getSurface());
                trace.step("surface_attached");
                frames(mirror, source, reader, ready);
            }
        } finally {
            if (mMirror != null) mMirror.release();
        }
    }

    private boolean granted(String permission) {
        return mContext.checkSelfPermission("android.permission." + permission)
                == PackageManager.PERMISSION_GRANTED;
    }

    private void checkPolicy() throws RequestException {
        if (!Build.IS_DEBUGGABLE || Settings.Global.getInt(mContext.getContentResolver(),
                "emulatte_lab_capture", 0) != 1) {
            if (!mSession.started()) mSession.trace.step("switch_off");
            throw mSession.trace.refused("switch_off", "Android capture policy does not permit this mirror.");
        }
        if (!granted("CAPTURE_VIDEO_OUTPUT") || granted("CAPTURE_SECURE_VIDEO_OUTPUT")
                || granted("RECORD_SENSITIVE_CONTENT")
                || mContext.getSystemService(RoleManager.class)
                        .isRoleHeld("android.app.role.COMPANION_DEVICE_APP_STREAMING")
                || Settings.Global.getInt(mContext.getContentResolver(),
                        "disable_screen_share_protections_for_apps_and_notifications", 0) != 0
                || Settings.Secure.getInt(mContext.getContentResolver(), "disable_secure_windows", 0) != 0) {
            if (!mSession.started()) mSession.trace.step("policy_denied");
            throw mSession.trace.refused("policy_denied", "Android capture policy does not permit this mirror.");
        }
    }

    private DisplayInfo source(String uniqueID) throws RequestException {
        for (Display display : mManager.getDisplays()) {
            if (display.getDisplayId() != mSession.display) continue;
            DisplayInfo info = new DisplayInfo();
            if (display.getDisplayInfo(info) && uniqueID.equals(info.uniqueId)
                    && info.address != null && info.address.getPort() > 0
                    && info.type != Display.TYPE_VIRTUAL && (info.flags & Display.FLAG_SECURE) != 0
                    && info.state == Display.STATE_ON) {
                return info;
            }
        }
        throw mSession.trace.refused("source_unavailable", "The requested app display is not available.");
    }

    private void checkMirror(VirtualDisplay mirror, DisplayInfo source) throws RequestException {
        check();
        checkPolicy();
        DisplayInfo current = source(source.uniqueId);
        Display output = mirror.getDisplay();
        if (!output.isValid()) throw mSession.trace.unavailable("mirror_invalid");
        if ((output.getFlags() & (Display.FLAG_SECURE | Display.FLAG_SUPPORTS_PROTECTED_BUFFERS)) != 0) {
            throw mSession.trace.unavailable("mirror_flags");
        }
        if (!source.address.equals(current.address) || source.rotation != current.rotation
                || source.logicalWidth != current.logicalWidth
                || source.logicalHeight != current.logicalHeight
                || source.logicalDensityDpi != current.logicalDensityDpi) {
            throw mSession.trace.unavailable("source_changed");
        }
    }

    // The pinned compile jar predates Android 17 r2's nested builder. The old setter
    // cannot request protection. Refuse if the runtime lacks any part of this API.
    private VirtualDisplayConfig config(DisplayInfo source) throws Exception {
        // framework-minus-apex relocates the generated flags. Jarjar cannot rewrite
        // a reflective name in our separately built APK. Use framework.jar's name.
        Class<?> flags = Class.forName(
                "com.android.internal.hidden_from_bootclasspath.android.companion.virtualdevice.flags.Flags");
        if (!Boolean.TRUE.equals(flags.getMethod("supportSingleAppMirroring").invoke(null))) {
            throw mSession.trace.unavailable("mirroring_flag_off");
        }
        mSession.trace.step("mirroring_flag_checked");
        VirtualDisplayConfig.Builder display = new VirtualDisplayConfig.Builder("Emulatte capture",
                source.logicalWidth, source.logicalHeight, source.logicalDensityDpi)
                .setFlags(DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR);
        Class<?> config = Class.forName(
                "android.hardware.display.VirtualDisplayConfig$MirroringDisplayConfig");
        Class<?> builder = Class.forName(config.getName() + "$Builder");
        Object mirror = builder.getConstructor().newInstance();
        builder.getMethod("setDisplayIdToMirror", int.class).invoke(mirror, mSession.display);
        builder.getMethod("setSensitiveContentProtectionEnabled", boolean.class).invoke(mirror, true);
        display.getClass().getMethod("setMirroringDisplayConfig", config)
                .invoke(display, builder.getMethod("build").invoke(mirror));
        VirtualDisplayConfig result = display.build();
        mSession.trace.step("config_built");
        Object actual = result.getClass().getMethod("getMirroringDisplayConfig").invoke(result);
        if (result.getFlags() != DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR
                || result.getSurface() != null
                || !Boolean.TRUE.equals(config.getMethod("isSensitiveContentProtectionEnabled")
                        .invoke(actual))
                || (int) config.getMethod("getDisplayIdToMirror").invoke(actual) != mSession.display) {
            throw mSession.trace.unavailable("config_mismatch");
        }
        return result;
    }

    private void frames(VirtualDisplay mirror, DisplayInfo source, ImageReader reader, Semaphore ready)
            throws Exception {
        long sequence = 0;
        int width = reader.getWidth();
        int height = reader.getHeight();
        while (true) {
            if (!ready.tryAcquire(remaining(), TimeUnit.MILLISECONDS)) {
                checkMirror(mirror, source);
                continue;
            }
            ready.drainPermits();
            try (Image image = reader.acquireLatestImage()) {
                if (image == null) continue;
                if (sequence == 0) mSession.trace.step("first_output_image");
                ByteBuffer data = pixels(mSession, image, width, height);
                checkMirror(mirror, source);
                if (!mSession.started()) {
                    byte[] header = Wire.frame(event("ready").put("display", mSession.display)
                            .put("session", mSession.token).toString());
                    mSession.start();
                    write(ByteBuffer.wrap(header));
                    mSession.trace.step("ready_sent");
                }
                write(ByteBuffer.wrap(Wire.frame(event("FRAME").put("sequence", ++sequence)
                        .put("timestampNs", image.getTimestamp()).put("width", width)
                        .put("height", height).put("format", "RGBX8888")
                        .put("bytes", data.remaining()).toString())));
                write(data);
                if (sequence == 1) mSession.trace.step("first_frame_sent");
            }
        }
    }

    private static JSONObject event(String name) throws JSONException {
        return new JSONObject().put("v", RequestHandler.VERSION).put("ok", true).put("event", name);
    }

    static ByteBuffer pixels(CaptureSession session, Image image, int width, int height)
            throws RequestException {
        Rect crop = image.getCropRect();
        Image.Plane[] planes = image.getPlanes();
        if (image.getWidth() != width || image.getHeight() != height || planes.length != 1
                || crop.left != 0 || crop.top != 0 || crop.right != width || crop.bottom != height
                || planes[0].getPixelStride() != 4 || (image.getFormat() != PixelFormat.RGBA_8888
                && image.getFormat() != PixelFormat.RGBX_8888)) {
            throw session.trace.unavailable("image_layout");
        }
        return session.pixels(planes[0].getBuffer(), width, height, planes[0].getRowStride());
    }

    private int remaining() throws RequestException {
        return mSession.remaining(SystemClock.elapsedRealtime(), SharingState.ALLOWED);
    }

    private int check() throws RequestException {
        mSocket.events = (short) OsConstants.POLLIN;
        while (true) {
            try {
                if (Os.poll(mPending, 0) != 0) throw mSession.trace.unavailable("peer_event");
                break;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) throw mSession.trace.unavailable("poll_error");
                remaining();
            }
        }
        SharingState state = GuestApplication.sharingState(mContext);
        long now = SystemClock.elapsedRealtime();
        mNextLockCheck = now + CaptureSession.CHECK_MS;
        return mSession.remaining(now, state);
    }

    private void write(ByteBuffer bytes) throws IOException, ErrnoException, RequestException {
        long progress = SystemClock.elapsedRealtime();
        while (bytes.hasRemaining()) {
            long now = SystemClock.elapsedRealtime();
            if (now - progress >= CaptureSession.TIMEOUT_MS) {
                throw mSession.trace.unavailable("write_deadline");
            }
            if (now >= mNextLockCheck) check();
            int wait = (int) Math.min(remaining(), mNextLockCheck - SystemClock.elapsedRealtime());
            if (wait <= 0) continue;
            try {
                if (Os.write(mSocket.fd, bytes) > 0) {
                    progress = SystemClock.elapsedRealtime();
                    continue;
                }
            } catch (ErrnoException e) {
                if (e.errno == OsConstants.EINTR) continue;
                if (e.errno != OsConstants.EAGAIN) throw e;
            }
            mSocket.events = (short) (OsConstants.POLLIN | OsConstants.POLLOUT);
            try {
                if (Os.poll(mPending, wait) != 0 && mSocket.revents != OsConstants.POLLOUT) {
                    throw mSession.trace.unavailable("write_peer_event");
                }
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) throw e;
            }
        }
    }
}
