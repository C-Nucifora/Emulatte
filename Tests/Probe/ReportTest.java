package org.local.emulatte.probe;

import org.json.JSONArray;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Comparator;
import java.util.List;
import java.util.Set;
import java.util.TreeSet;

public final class ReportTest {
    private static void checkDocuments(Path root) throws Exception {
        Path files = Files.createDirectory(root.resolve("reports"));
        Path obb = Files.createDirectory(root.resolve("expansions"));
        Path report = Files.writeString(files.resolve("report.json"), "{}");
        Path marker = Files.writeString(obb.resolve("emulatte-update-" + "a".repeat(32) + ".obb"), "one");
        Files.writeString(obb.resolve("private.obb"), "unrelated");
        Files.writeString(obb.resolve("emulatte-update-short.obb"), "unrelated");
        Files.createDirectory(obb.resolve("emulatte-update-" + "b".repeat(32) + ".obb"));
        Files.createSymbolicLink(obb.resolve("emulatte-update-" + "c".repeat(32) + ".obb"), marker.getFileName());
        Files.writeString(files.resolve(marker.getFileName()), "unrelated");
        assert ReportProvider.documents(files.toFile(), obb.toFile()).equals(List.of(report.toFile(), marker.toFile()));
        assert ReportProvider.documents(files.toFile(), null).equals(List.of(report.toFile()));
        Files.delete(report);
        assert ReportProvider.documents(files.toFile(), obb.toFile()).equals(List.of(marker.toFile()));
        Files.delete(marker);
        assert ReportProvider.documents(null, obb.toFile()).isEmpty();
    }

    public static void main(String[] args) throws Exception {
        Path root = Files.createTempDirectory("probe-documents");
        try {
            checkDocuments(root);
        } finally {
            try (var paths = Files.walk(root)) {
                for (Path path : paths.sorted(Comparator.reverseOrder()).toList()) {
                    Files.delete(path);
                }
            }
        }
        Report report = new Report();
        report.read("first", () -> report.root.put("first", 42));
        report.readServiceAvailability("usbManagerAvailable", Object::new);
        report.read("camera", () -> { throw new SecurityException("no camera permission"); });
        report.read("vulkan", () -> { throw new UnsatisfiedLinkError(); });
        report.read("last", () -> report.root.put("last", new JSONArray(new int[]{2, 3})));

        JSONObject decoded = new JSONObject(report.root.toString(2));
        assert decoded.getInt("schema") == 2;
        assert decoded.get("usbManagerAvailable").equals(true);
        assert decoded.getInt("first") == 42;
        assert decoded.getJSONArray("last").getInt(1) == 3;
        JSONArray errors = decoded.getJSONArray("errors");
        assert errors.length() == 2;
        assert errors.getJSONObject(0).getString("path").equals("camera");
        assert errors.getJSONObject(0).getString("class").equals("java.lang.SecurityException");
        assert errors.getJSONObject(0).getString("message").equals("no camera permission");
        assert errors.getJSONObject(1).isNull("message");

        Report absent = new Report();
        absent.readServiceAvailability("usbManagerAvailable", () -> null);
        assert absent.root.get("usbManagerAvailable").equals(false);
        assert absent.root.getJSONArray("errors").length() == 0;

        Report failed = new Report();
        failed.readServiceAvailability("usbManagerAvailable", () -> { throw new SecurityException(); });
        assert !failed.root.has("usbManagerAvailable");
        assert failed.root.getJSONArray("errors").getJSONObject(0).getString("path").equals("usbManagerAvailable");

        JSONObject graphics = new JSONObject();
        Vulkan vulkan = new Vulkan(graphics);
        vulkan.instance((1 << 22) | (3 << 12) | 280);
        vulkan.device("GPU 1".getBytes(StandardCharsets.UTF_8), 4, 1 << 22, 8);
        vulkan.feature("geometryShader", false);
        vulkan.extension("VK_KHR_swapchain");
        vulkan.device("GPU 2".getBytes(StandardCharsets.UTF_8), 2, (1 << 22) | (1 << 12), 16);
        vulkan.extendedFeatures(true, false, true);
        vulkan.queueFamily(7, 2);
        vulkan.queueFamily(4, 1);
        vulkan.feature("geometryShader", true);
        assert graphics.getString("instanceVersion").equals("1.3.280");
        JSONArray devices = graphics.getJSONArray("devices");
        assert devices.length() == 2;
        assert devices.getJSONObject(0).getString("apiVersion").equals("1.0.0");
        assert !devices.getJSONObject(0).getJSONObject("features").getBoolean("geometryShader");
        assert devices.getJSONObject(1).getJSONObject("features").getBoolean("geometryShader");
        assert devices.getJSONObject(0).getJSONArray("extensions").length() == 1;
        assert devices.getJSONObject(1).getJSONArray("extensions").length() == 0;
        assert !devices.getJSONObject(0).getJSONObject("features").has("variablePointers");
        JSONObject gpu = devices.getJSONObject(1);
        assert gpu.getJSONObject("limits").getInt("maxPerStageDescriptorStorageBuffers") == 16;
        assert gpu.getJSONObject("features").getBoolean("variablePointersStorageBuffer");
        assert !gpu.getJSONObject("features").getBoolean("variablePointers");
        assert gpu.getJSONObject("features").getBoolean("samplerYcbcrConversion");
        assert gpu.getJSONArray("queueFamilies").getJSONObject(0).getInt("flags") == 7;
        assert gpu.getJSONArray("queueFamilies").getJSONObject(1).getInt("index") == 1;
        assert devices.getJSONObject(0).getJSONArray("queueFamilies").length() == 0;

        Path file = Path.of("public.libraries.txt");
        Files.writeString(file, "# test\nlibA.so 64 nopreload\nlibB.so nopreload 32\n"
                + " libA.so  # duplicate\nlibC.so\t64\n\n");
        Set<String> names = new TreeSet<>();
        Libraries.parse(names, file);
        assert names.equals(Set.of("libA.so", "libC.so"));
        System.out.println("Report round trip, service availability, error isolation, libraries and Vulkan devices passed");
    }
}
