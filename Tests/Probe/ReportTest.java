package org.local.emulatte.probe;

import org.json.JSONArray;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;

public final class ReportTest {
    public static void main(String[] args) throws Exception {
        Report report = new Report();
        report.read("first", () -> report.root.put("first", 42));
        report.read("camera", () -> { throw new SecurityException("no camera permission"); });
        report.read("vulkan", () -> { throw new UnsatisfiedLinkError(); });
        report.read("last", () -> report.root.put("last", new JSONArray(new int[]{2, 3})));

        JSONObject decoded = new JSONObject(report.root.toString(2));
        assert decoded.getInt("schema") == 1;
        assert decoded.getInt("first") == 42;
        assert decoded.getJSONArray("last").getInt(1) == 3;
        JSONArray errors = decoded.getJSONArray("errors");
        assert errors.length() == 2;
        assert errors.getJSONObject(0).getString("path").equals("camera");
        assert errors.getJSONObject(0).getString("class").equals("java.lang.SecurityException");
        assert errors.getJSONObject(0).getString("message").equals("no camera permission");
        assert errors.getJSONObject(1).isNull("message");
        JSONObject graphics = new JSONObject();
        Vulkan vulkan = new Vulkan(graphics);
        vulkan.instance((1 << 22) | (3 << 12) | 280);
        vulkan.device("GPU 1".getBytes(StandardCharsets.UTF_8), 4, 1 << 22);
        vulkan.feature("geometryShader", false);
        vulkan.extension("VK_KHR_swapchain");
        vulkan.device("GPU 2".getBytes(StandardCharsets.UTF_8), 2, 1 << 22);
        vulkan.feature("geometryShader", true);
        assert graphics.getString("instanceVersion").equals("1.3.280");
        JSONArray devices = graphics.getJSONArray("devices");
        assert devices.length() == 2;
        assert devices.getJSONObject(0).getString("apiVersion").equals("1.0.0");
        assert !devices.getJSONObject(0).getJSONObject("features").getBoolean("geometryShader");
        assert devices.getJSONObject(1).getJSONObject("features").getBoolean("geometryShader");
        assert devices.getJSONObject(0).getJSONArray("extensions").length() == 1;
        assert devices.getJSONObject(1).getJSONArray("extensions").length() == 0;
        System.out.println("Report round trip, error isolation and Vulkan devices passed");
    }
}
