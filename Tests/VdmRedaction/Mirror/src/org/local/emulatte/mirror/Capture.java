package org.local.emulatte.mirror;

import android.app.Instrumentation;
import android.app.UiAutomation;
import android.app.role.RoleManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.PixelFormat;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.hardware.display.VirtualDisplayConfig;
import android.media.Image;
import android.media.ImageReader;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Telephony;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.Display;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;

/** Shell-launched instrumentation. No activity, service or shared UID. */
public final class Capture extends Instrumentation {
    private String scene;
    private long timeoutMs;
    private int source;
    private long durationMs;
    private String expectedLabel;

    @Override
    public void onCreate(Bundle args) {
        scene = args.getString("scene", "panel");
        source = Integer.parseInt(args.getString("display", "-1"));
        durationMs = Long.parseLong(args.getString("duration", "0"));
        timeoutMs = Long.parseLong(args.getString("timeout", "0"));
        expectedLabel = args.getString("label", "public");
        start();
    }

    @Override
    public void onStart() {
        Bundle result = new Bundle();
        try {
            Context context = getTargetContext();
            checkGrants(context);
            if ("peek".equals(scene)) {
                Shade check = new Shade(getUiAutomation(
                        UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES), timeoutMs);
                result.putString("label", check.await(expectedLabel));
            } else if ("sms".equals(scene)) {
                String sms = Telephony.Sms.getDefaultSmsPackage(context);
                result.putString("sms", sms == null ? "none" : sms);
                result.putString("roleAvailable", Boolean.toString(context.getSystemService(
                        RoleManager.class).isRoleAvailable(RoleManager.ROLE_SMS)));
            } else {
                capture(context, result);
            }
            result.putString("mirror", "complete");
            finish(-1, result);
        } catch (Exception | LinkageError error) {
            result.putString("error", Log.getStackTraceString(error));
            finish(0, result);
        }
    }

    private static boolean granted(Context context, String name) {
        return context.checkSelfPermission("android.permission." + name)
                == PackageManager.PERMISSION_GRANTED;
    }

    private static void checkGrants(Context context) {
        if (!Build.IS_DEBUGGABLE || !granted(context, "CAPTURE_VIDEO_OUTPUT")
                || granted(context, "CAPTURE_SECURE_VIDEO_OUTPUT")
                || granted(context, "RECORD_SENSITIVE_CONTENT")
                || context.getSystemService(RoleManager.class)
                        .isRoleHeld("android.app.role.COMPANION_DEVICE_APP_STREAMING")) {
            throw new SecurityException("Check development image, mirror grants and role");
        }
    }

    private void capture(Context context, Bundle result) throws Exception {
        DisplayManager manager = context.getSystemService(DisplayManager.class);
        Display display = manager.getDisplay(source);
        boolean shade = "shade".equals(scene);
        if (source < 0 || (source == Display.DEFAULT_DISPLAY) != shade || display == null
                || (display.getFlags() & Display.FLAG_SECURE) == 0
                || display.getType() == Display.TYPE_VIRTUAL) {
            throw new IllegalArgumentException("Expected a secure physical display, display 0 only for shade");
        }
        DisplayMetrics metrics = new DisplayMetrics();
        display.getRealMetrics(metrics);
        int width = metrics.widthPixels;
        int height = metrics.heightPixels;
        Frames frames = new Frames(width, height, shade);
        File active = new File(context.getFilesDir(), "overlap-active");
        Shade check = null;
        if (shade) {
            check = new Shade(getUiAutomation(UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES),
                    timeoutMs);
            String before = check.await("private");
            if (!"private".equals(before)) {
                throw new IllegalStateException("Expected private shade text before capture, saw " + before);
            }
            result.putString("before", before);
        }
        try (ImageReader reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 1)) {
            Semaphore ready = new Semaphore(0);
            reader.setOnImageAvailableListener(r -> ready.release(), new Handler(Looper.getMainLooper()));
            VirtualDisplayConfig config = config(reader, metrics);
            long start = System.nanoTime();
            VirtualDisplay mirror = manager.createVirtualDisplay(config);
            if (mirror == null) throw new IllegalStateException("Mirror creation failed");
            try {
                long created = System.nanoTime();
                if ((mirror.getDisplay().getFlags() & Display.FLAG_SECURE) != 0) {
                    throw new SecurityException("Secure mirror");
                }
                frames.log.append("start_ns,created_ns,width,height\n")
                        .append(start).append(',').append(created).append(',')
                        .append(width).append(',').append(height).append('\n')
                        .append(shade ? "index,image_ns,acquired_ns,label\n"
                                : "index,image_ns,acquired_ns,left,centre,right\n");
                long end = created + TimeUnit.MILLISECONDS.toNanos(durationMs);
                while (System.nanoTime() < end
                        && ready.tryAcquire(end - System.nanoTime(), TimeUnit.NANOSECONDS)) {
                    long acquired;
                    long timestamp;
                    try (Image image = reader.acquireNextImage()) {
                        if (image == null) continue;
                        acquired = System.nanoTime();
                        timestamp = image.getTimestamp();
                        frames.copy(image);
                    }
                    frames.add(timestamp, acquired);
                    if ("overlap".equals(scene) && frames.count == 1 && !active.createNewFile()) {
                        throw new IOException("Stale overlap marker");
                    }
                }
                if (shade) result.putString("during", check.await("public"));
            } finally {
                if ("overlap".equals(scene)) active.delete();
                mirror.release();
            }
        }
        if (shade) result.putString("after", check.await("private"));
        frames.save(context.getFilesDir());
    }

    private VirtualDisplayConfig config(ImageReader reader, DisplayMetrics metrics) throws Exception {
        VirtualDisplayConfig.Builder display = new VirtualDisplayConfig.Builder(
                "Redaction lab", reader.getWidth(), reader.getHeight(), metrics.densityDpi)
                .setFlags(DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR)
                .setSurface(reader.getSurface());
        // The pinned android-all predates the nested Android 17 r2 builder. Never fall back
        // to its old display-only setter, which cannot request sensitive content protection.
        Class<?> config = Class.forName("android.hardware.display.VirtualDisplayConfig$MirroringDisplayConfig");
        Class<?> builder = Class.forName(config.getName() + "$Builder");
        Object mirror = builder.getConstructor().newInstance();
        builder.getMethod("setDisplayIdToMirror", int.class).invoke(mirror, source);
        builder.getMethod("setSensitiveContentProtectionEnabled", boolean.class).invoke(mirror, true);
        display.getClass().getMethod("setMirroringDisplayConfig", config)
                .invoke(display, builder.getMethod("build").invoke(mirror));
        return display.build();
    }

    private static final class Frames {
        final StringBuilder log = new StringBuilder();
        final int width, height;
        final boolean shade;
        final byte[] pixels;
        byte[] first, blocked;
        int count;

        Frames(int width, int height, boolean shade) {
            this.shade = shade;
            this.width = width;
            this.height = height;
            pixels = new byte[width * height * 4];
        }

        void copy(Image image) {
            Image.Plane plane = image.getPlanes()[0];
            if (image.getWidth() != width || image.getHeight() != height
                    || plane.getPixelStride() != 4 || (image.getFormat() != PixelFormat.RGBA_8888
                    && image.getFormat() != PixelFormat.RGBX_8888)) {
                throw new IllegalStateException("Unexpected image layout, format " + image.getFormat());
            }
            ByteBuffer data = plane.getBuffer();
            for (int y = 0; y < height; y++) {
                data.position(y * plane.getRowStride());
                data.get(pixels, y * width * 4, width * 4);
            }
        }

        void add(long timestamp, long acquired) {
            if (first == null) first = pixels.clone();
            log.append(count++).append(',').append(timestamp).append(',').append(acquired)
                    .append(',');
            if (shade) {
                log.append(Shade.label(pixels, width, height)).append('\n');
            } else {
                String centre = colour(5, 11);
                if (blocked == null && centre.equals("000000")) blocked = pixels.clone();
                log.append(colour(2, 3)).append(',').append(centre).append(',')
                        .append(colour(13, 14)).append('\n');
            }
        }

        // Same interiors as Gate 2. Ignore alpha and require every RGB triple to agree.
        String colour(int left, int right) {
            int start = (height * 3 / 8 * width + width * left / 16) * 4;
            for (int y = height * 3 / 8; y < height * 5 / 8; y++) {
                for (int x = width * left / 16; x < width * right / 16; x++) {
                    int i = (y * width + x) * 4;
                    if (pixels[i] != pixels[start] || pixels[i + 1] != pixels[start + 1]
                            || pixels[i + 2] != pixels[start + 2]) return "mixed";
                }
            }
            return String.format("%02x%02x%02x", pixels[start], pixels[start + 1], pixels[start + 2]);
        }

        void save(File folder) throws IOException {
            if (first != null) {
                savePng(folder, "first", first);
                if (blocked != null) savePng(folder, "black", blocked);
                savePng(folder, "last", pixels);
            }
            try (FileOutputStream out = new FileOutputStream(new File(folder, "frames.csv"))) {
                out.write(log.toString().getBytes(StandardCharsets.UTF_8));
            }
        }

        void savePng(File folder, String name, byte[] data) throws IOException {
            Bitmap bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
            bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(data));
            bitmap.setHasAlpha(false);
            try (FileOutputStream out = new FileOutputStream(new File(folder, name + ".png"))) {
                if (!bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) throw new IOException(name);
            } finally {
                bitmap.recycle();
            }
        }
    }
}
