package org.local.emulatte.guest;

import android.os.SystemProperties;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Read only build metadata. */
final class ImageInfo {
    private ImageInfo() {}

    static JSONObject read() throws JSONException {
        return new JSONObject()
                .put("revision", SystemProperties.get("ro.emulatte.revision"))
                .put("payloadSHA256", SystemProperties.get("ro.emulatte.payload_sha256"))
                .put("stockBuild", SystemProperties.get("ro.emulatte.stock_build"))
                .put("features", new JSONArray(Wire.imageFeatures(
                        SystemProperties.get("ro.emulatte.features"))))
                .put("fingerprint", SystemProperties.get("ro.build.fingerprint"))
                .put("release", SystemProperties.get("ro.build.version.release"))
                .put("sdk", SystemProperties.get("ro.build.version.sdk"))
                .put("type", SystemProperties.get("ro.build.type"))
                .put("securityPatch", SystemProperties.get("ro.build.version.security_patch"));
    }
}
