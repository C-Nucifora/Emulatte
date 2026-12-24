package org.local.emulatte.probe;

import android.app.ActivityManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLExt;
import android.opengl.EGLSurface;
import android.opengl.GLES20;
import android.opengl.GLES30;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

final class Graphics {
    static void collect(Context context, Report report) throws JSONException {
        JSONObject graphics = new JSONObject();
        report.root.put("graphics", graphics);
        report.read("graphics.reported", () -> graphics.put("reported",
                context.getSystemService(ActivityManager.class).getDeviceConfigurationInfo().getGlEsVersion()));
        report.read("graphics.extensionPack", () -> graphics.put("extensionPack",
                context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_OPENGLES_EXTENSION_PACK)));
        report.read("graphics.es2", () -> graphics.put("es2", query(2)));
        report.read("graphics.es3", () -> graphics.put("es3", query(3)));
        report.read("graphics.vulkan", () -> {
            JSONObject vulkan = new JSONObject();
            graphics.put("vulkan", vulkan);
            new Vulkan(vulkan).query();
        });
    }

    private static void check(boolean success, String operation) {
        if (!success) {
            throw new IllegalStateException(operation + " EGL error 0x" + Integer.toHexString(EGL14.eglGetError()));
        }
    }

    private static JSONObject query(int version) throws JSONException {
        EGLDisplay display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        check(!EGL14.EGL_NO_DISPLAY.equals(display), "getDisplay");
        int[] values = new int[2];
        check(EGL14.eglInitialize(display, values, 0, values, 1), "initialize");
        EGLContext context = EGL14.EGL_NO_CONTEXT;
        EGLSurface surface = EGL14.EGL_NO_SURFACE;
        try {
            int bit = version == 3 ? EGLExt.EGL_OPENGL_ES3_BIT_KHR : EGL14.EGL_OPENGL_ES2_BIT;
            int[] attributes = {EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
                    EGL14.EGL_RENDERABLE_TYPE, bit, EGL14.EGL_NONE};
            EGLConfig[] configs = new EGLConfig[1];
            check(EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, values, 0)
                    && values[0] > 0, "chooseConfig");
            context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
                    new int[]{EGL14.EGL_CONTEXT_CLIENT_VERSION, version, EGL14.EGL_NONE}, 0);
            check(!EGL14.EGL_NO_CONTEXT.equals(context), "createContext");
            surface = EGL14.eglCreatePbufferSurface(display, configs[0],
                    new int[]{EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE}, 0);
            check(!EGL14.EGL_NO_SURFACE.equals(surface), "createPbufferSurface");
            check(EGL14.eglMakeCurrent(display, surface, surface, context), "makeCurrent");
            return capabilities(version);
        } finally {
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
            if (!EGL14.EGL_NO_SURFACE.equals(surface)) {
                EGL14.eglDestroySurface(display, surface);
            }
            if (!EGL14.EGL_NO_CONTEXT.equals(context)) {
                EGL14.eglDestroyContext(display, context);
            }
            EGL14.eglTerminate(display);
            EGL14.eglReleaseThread();
        }
    }

    private static int integer(int name) {
        int[] value = new int[1];
        GLES20.glGetIntegerv(name, value, 0);
        return value[0];
    }

    private static JSONObject capabilities(int version) throws JSONException {
        JSONObject info = new JSONObject().put("vendor", GLES20.glGetString(GLES20.GL_VENDOR))
                .put("renderer", GLES20.glGetString(GLES20.GL_RENDERER))
                .put("version", GLES20.glGetString(GLES20.GL_VERSION))
                .put("maxTextureSize", integer(GLES20.GL_MAX_TEXTURE_SIZE));
        JSONArray extensions = new JSONArray();
        if (version == 3) {
            int count = integer(GLES30.GL_NUM_EXTENSIONS);
            for (int i = 0; i < count; i++) {
                extensions.put(GLES30.glGetStringi(GLES20.GL_EXTENSIONS, i));
            }
        } else {
            for (String extension : GLES20.glGetString(GLES20.GL_EXTENSIONS).split("\\s+")) {
                if (!extension.isEmpty()) {
                    extensions.put(extension);
                }
            }
        }
        int[] formats = new int[integer(GLES20.GL_NUM_COMPRESSED_TEXTURE_FORMATS)];
        if (formats.length > 0) {
            GLES20.glGetIntegerv(GLES20.GL_COMPRESSED_TEXTURE_FORMATS, formats, 0);
        }
        int error = GLES20.glGetError();
        if (error != GLES20.GL_NO_ERROR) {
            throw new IllegalStateException("GL error 0x" + Integer.toHexString(error));
        }
        return info.put("extensions", extensions).put("compressedTextureFormats", new JSONArray(formats));
    }
}
