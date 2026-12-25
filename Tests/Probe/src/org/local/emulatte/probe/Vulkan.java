package org.local.emulatte.probe;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;

/** JNI supplies the loader version and one set of callbacks per physical device. */
final class Vulkan {
    static String property(String key) {
        System.loadLibrary("probe");
        return readProperty(key);
    }

    void query() {
        System.loadLibrary("probe");
        enumerate();
    }

    private static native String readProperty(String key);
    private native void enumerate();

    private final JSONObject result;
    private final JSONArray devices = new JSONArray();
    private JSONObject features;
    private JSONArray extensions;
    private JSONArray queueFamilies;

    Vulkan(JSONObject result) throws JSONException {
        this.result = result;
        result.put("devices", devices);
    }

    void instance(int version) throws JSONException {
        result.put("instanceVersion", Report.version(version));
    }

    void device(byte[] name, int type, int version, int maxStorageBuffers) throws JSONException {
        features = new JSONObject();
        extensions = new JSONArray();
        queueFamilies = new JSONArray();
        devices.put(new JSONObject().put("name", new String(name, StandardCharsets.UTF_8))
                .put("type", type).put("apiVersion", Report.version(version))
                .put("limits", new JSONObject().put("maxPerStageDescriptorStorageBuffers", maxStorageBuffers))
                .put("queueFamilies", queueFamilies).put("features", features).put("extensions", extensions));
    }

    void queueFamily(int flags, int count) throws JSONException {
        queueFamilies.put(new JSONObject().put("index", queueFamilies.length())
                .put("flags", flags).put("count", count));
    }

    void extendedFeatures(boolean storageBuffer, boolean pointers, boolean conversion) throws JSONException {
        features.put("variablePointersStorageBuffer", storageBuffer)
                .put("variablePointers", pointers).put("samplerYcbcrConversion", conversion);
    }

    void feature(String key, boolean value) throws JSONException {
        features.put(key, value);
    }

    void extension(String name) {
        extensions.put(name);
    }
}
