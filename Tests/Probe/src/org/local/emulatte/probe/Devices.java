package org.local.emulatte.probe;

import android.app.ActivityManager;
import android.content.Context;
import android.content.pm.FeatureInfo;
import android.content.pm.PackageInfo;
import android.graphics.Rect;
import android.hardware.Sensor;
import android.hardware.SensorManager;
import android.hardware.display.DisplayManager;
import android.hardware.usb.UsbManager;
import android.location.LocationManager;
import android.os.Build;
import android.os.Environment;
import android.os.StatFs;
import android.system.Os;
import android.system.OsConstants;
import android.view.Display;
import android.view.DisplayCutout;
import android.view.InputDevice;
import android.view.KeyCharacterMap;
import android.webkit.WebView;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;

final class Devices {
    private final Context context;
    private final Report report;
    private final JSONObject root;

    Devices(Context context, Report report) {
        this.context = context;
        this.report = report;
        root = report.root;
    }

    void collect() throws JSONException {
        report.read("build", this::build);
        report.read("displays", this::displays);
        report.read("sensors", this::sensors);
        report.read("inputs", this::inputs);
        report.read("features", this::features);
        report.read("sharedLibraries", () -> {
            String[] libraries = context.getPackageManager().getSystemSharedLibraryNames();
            root.put("sharedLibraries", libraries == null ? new JSONArray() : new JSONArray(libraries));
        });
        report.read("nativeLibraries", () -> Libraries.collect(report));
        report.read("webView", () -> {
            PackageInfo provider = WebView.getCurrentWebViewPackage();
            root.put("webView", provider == null ? JSONObject.NULL : new JSONObject()
                    .put("package", provider.packageName).put("versionName", provider.versionName)
                    .put("versionCode", provider.getLongVersionCode()));
        });
        report.read("locationProviders", () -> root.put("locationProviders",
                new JSONArray(context.getSystemService(LocationManager.class).getAllProviders())));
        report.readServiceAvailability("usbManagerAvailable", () -> context.getSystemService(UsbManager.class));
        report.read("memory", () -> {
            ActivityManager manager = context.getSystemService(ActivityManager.class);
            root.put("memory", new JSONObject().put("classMiB", manager.getMemoryClass())
                    .put("largeClassMiB", manager.getLargeMemoryClass())
                    .put("lowRam", manager.isLowRamDevice()));
        });
        JSONObject storage = new JSONObject();
        root.put("storage", storage);
        report.read("storage.data", () -> storage.put("data", space(Environment.getDataDirectory())));
        report.read("storage.shared", () ->
                storage.put("shared", space(Environment.getExternalStorageDirectory())));
    }

    private void build() throws JSONException {
        JSONObject build = new JSONObject().put("fingerprint", Build.FINGERPRINT)
                .put("sdk", Build.VERSION.SDK_INT).put("securityPatch", Build.VERSION.SECURITY_PATCH)
                .put("abis", new JSONArray(Build.SUPPORTED_ABIS));
        root.put("build", build);
        report.read("build.pageSize", () ->
                build.put("pageSize", Os.sysconf(OsConstants._SC_PAGESIZE)));
        for (String key : new String[]{"ro.emulatte.revision", "ro.emulatte.features"}) {
            report.read("build." + key, () -> {
                String value = Vulkan.property(key);
                build.put(key, value == null ? JSONObject.NULL : value);
            });
        }
    }

    private static JSONObject space(File directory) throws JSONException {
        StatFs stats = new StatFs(directory.getPath());
        return new JSONObject().put("freeBytes", stats.getFreeBytes())
                .put("availableBytes", stats.getAvailableBytes()).put("totalBytes", stats.getTotalBytes());
    }

    private void displays() throws JSONException {
        JSONArray displays = new JSONArray();
        root.put("displays", displays);
        for (Display display : context.getSystemService(DisplayManager.class).getDisplays()) {
            int id = display.getDisplayId();
            report.read("displays." + id, () -> {
                JSONObject item = new JSONObject().put("id", id);
                displays.put(item);
                Display.Mode active = display.getMode();
                int density = context.createDisplayContext(display).getResources().getConfiguration().densityDpi;
                item.put("width", active.getPhysicalWidth()).put("height", active.getPhysicalHeight())
                        .put("densityDpi", density).put("refreshRate", display.getRefreshRate());
                JSONArray modes = new JSONArray();
                for (Display.Mode mode : display.getSupportedModes()) {
                    modes.put(new JSONObject().put("width", mode.getPhysicalWidth())
                            .put("height", mode.getPhysicalHeight()).put("refreshRate", mode.getRefreshRate())
                            .put("hdrTypes", new JSONArray(mode.getSupportedHdrTypes())));
                }
                item.put("modes", modes);
                DisplayCutout cutout = display.getCutout();
                if (cutout == null) {
                    item.put("cutout", JSONObject.NULL);
                } else {
                    JSONArray bounds = new JSONArray();
                    for (Rect rect : cutout.getBoundingRects()) {
                        bounds.put(new JSONArray(new int[]{rect.left, rect.top, rect.right, rect.bottom}));
                    }
                    item.put("cutout", new JSONObject().put("bounds", bounds)
                            .put("safeInsets", new JSONArray(new int[]{cutout.getSafeInsetLeft(),
                                    cutout.getSafeInsetTop(), cutout.getSafeInsetRight(), cutout.getSafeInsetBottom()})));
                }
                Display.HdrCapabilities hdr = display.getHdrCapabilities();
                item.put("hdr", new JSONObject().put("types", new JSONArray(active.getSupportedHdrTypes()))
                        .put("max", hdr.getDesiredMaxLuminance()).put("min", hdr.getDesiredMinLuminance())
                        .put("maxAverage", hdr.getDesiredMaxAverageLuminance()));
            });
        }
    }

    private void sensors() throws JSONException {
        JSONArray sensors = new JSONArray();
        root.put("sensors", sensors);
        SensorManager manager = context.getSystemService(SensorManager.class);
        for (Sensor sensor : manager.getSensorList(Sensor.TYPE_ALL)) {
            report.read("sensors." + sensor.getName(), () -> sensors.put(new JSONObject()
                    .put("name", sensor.getName()).put("type", sensor.getType())
                    .put("stringType", sensor.getStringType()).put("vendor", sensor.getVendor())
                    .put("range", sensor.getMaximumRange()).put("resolution", sensor.getResolution())
                    .put("minDelayUs", sensor.getMinDelay())));
        }
    }

    private void inputs() throws JSONException {
        JSONArray devices = new JSONArray();
        root.put("inputs", devices);
        for (int id : InputDevice.getDeviceIds()) {
            report.read("inputs." + id, () -> {
                InputDevice device = InputDevice.getDevice(id);
                if (device == null) {
                    throw new IllegalStateException("Device disconnected");
                }
                JSONObject item = new JSONObject().put("id", id).put("name", device.getName())
                        .put("sources", device.getSources());
                devices.put(item);
                item.put("keyCharacterMap", KeyCharacterMap.load(id).getKeyboardType());
            });
        }
    }

    private void features() throws JSONException {
        JSONObject features = new JSONObject();
        root.put("features", features);
        for (FeatureInfo feature : context.getPackageManager().getSystemAvailableFeatures()) {
            if (feature.name == null) {
                features.put("reqGlEsVersion", feature.getGlEsVersion());
            } else {
                features.put(feature.name, feature.version);
            }
        }
    }
}
