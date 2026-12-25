package org.local.emulatte.probe;

import android.Manifest;
import android.content.Context;
import android.content.pm.PackageManager;
import android.graphics.ImageFormat;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.util.Size;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

final class Media {
    private final Context context;
    private final Report report;

    Media(Context context, Report report) {
        this.context = context;
        this.report = report;
    }

    void collect() throws JSONException {
        report.read("codecs", this::codecs);
        report.read("audio", this::audio);
        report.read("cameras", this::cameras);
    }

    private void codecs() throws JSONException {
        JSONArray codecs = new JSONArray();
        report.root.put("codecs", codecs);
        for (MediaCodecInfo codec : new MediaCodecList(MediaCodecList.ALL_CODECS).getCodecInfos()) {
            report.read("codecs." + codec.getName(), () -> {
                for (String type : codec.getSupportedTypes()) {
                    report.read("codecs." + codec.getName() + "." + type, () -> {
                        JSONObject item = new JSONObject().put("name", codec.getName())
                                .put("type", type).put("encoder", codec.isEncoder())
                                .put("canonicalName", codec.getCanonicalName()).put("isAlias", codec.isAlias())
                                .put("isHardwareAccelerated", codec.isHardwareAccelerated())
                                .put("isSoftwareOnly", codec.isSoftwareOnly()).put("isVendor", codec.isVendor());
                        codecs.put(item);
                        MediaCodecInfo.CodecCapabilities caps = codec.getCapabilitiesForType(type);
                        JSONArray profiles = new JSONArray();
                        for (MediaCodecInfo.CodecProfileLevel pair : caps.profileLevels) {
                            profiles.put(new JSONObject().put("profile", pair.profile).put("level", pair.level));
                        }
                        item.put("profileLevels", profiles);
                        MediaCodecInfo.VideoCapabilities video = caps.getVideoCapabilities();
                        if (video != null) {
                            JSONObject limits = new JSONObject();
                            item.put("video", limits);
                            int width = video.getSupportedWidths().getUpper();
                            limits.put("maxWidth", width).put("maxHeight", video.getSupportedHeights().getUpper())
                                    .put("maxFps", video.getSupportedFrameRates().getUpper());
                            // The independent upper bounds need not work together.
                            int height = video.getSupportedHeightsFor(width).getUpper();
                            limits.put("heightAtMaxWidth", height).put("fpsAtMaxWidth",
                                    video.getSupportedFrameRatesFor(width, height).getUpper());
                        }
                    });
                }
            });
        }
    }

    private void audio() throws JSONException {
        AudioManager manager = context.getSystemService(AudioManager.class);
        PackageManager packages = context.getPackageManager();
        JSONObject audio = new JSONObject();
        report.root.put("audio", audio);
        audio.put("lowLatency", packages.hasSystemFeature(PackageManager.FEATURE_AUDIO_LOW_LATENCY))
                .put("pro", packages.hasSystemFeature(PackageManager.FEATURE_AUDIO_PRO));
        for (String key : new String[]{AudioManager.PROPERTY_OUTPUT_FRAMES_PER_BUFFER,
                AudioManager.PROPERTY_OUTPUT_SAMPLE_RATE}) {
            report.read("audio." + key, () -> {
                String value = manager.getProperty(key);
                audio.put(key, value == null ? JSONObject.NULL : value);
            });
        }
        JSONArray devices = new JSONArray();
        audio.put("devices", devices);
        for (AudioDeviceInfo device : manager.getDevices(AudioManager.GET_DEVICES_ALL)) {
            report.read("audio.devices." + device.getId(), () -> devices.put(new JSONObject()
                    .put("id", device.getId()).put("type", device.getType())
                    .put("input", device.isSource()).put("output", device.isSink())
                    .put("sampleRates", new JSONArray(device.getSampleRates()))
                    .put("channelMasks", new JSONArray(device.getChannelMasks()))
                    .put("channelIndexMasks", new JSONArray(device.getChannelIndexMasks()))
                    .put("encodings", new JSONArray(device.getEncodings()))));
        }
    }

    private void cameras() throws Exception {
        CameraManager manager = context.getSystemService(CameraManager.class);
        JSONArray cameras = new JSONArray();
        report.root.put("cameras", cameras);
        for (String id : manager.getCameraIdList()) {
            String path = "cameras." + id;
            JSONObject camera = new JSONObject().put("id", id).put("opened", false);
            cameras.put(camera);
            report.read(path, () -> {
                CameraCharacteristics info = manager.getCameraCharacteristics(id);
                camera.put("facing", info.get(CameraCharacteristics.LENS_FACING))
                        .put("level", info.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL))
                        .put("flashAvailable", info.get(CameraCharacteristics.FLASH_INFO_AVAILABLE));
                report.read(path + ".afModes", () -> camera.put("afModes",
                        new JSONArray(info.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES))));
                report.read(path + ".capabilities", () -> camera.put("capabilities",
                        new JSONArray(info.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES))));
                StreamConfigurationMap streams = info.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
                report.read(path + ".jpeg", () -> camera.put("jpeg", sizes(streams, ImageFormat.JPEG)));
                report.read(path + ".yuv", () -> camera.put("yuv", sizes(streams, ImageFormat.YUV_420_888)));
            });
            if (context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                report.read(path + ".opened", () -> open(manager, id, camera));
            } else {
                camera.put("opened", JSONObject.NULL);
            }
        }
    }

    private static JSONArray sizes(StreamConfigurationMap streams, int format) throws JSONException {
        JSONArray result = new JSONArray();
        for (Size[] sizes : new Size[][]{streams.getOutputSizes(format),
                streams.getHighResolutionOutputSizes(format)}) {
            if (sizes == null) {
                continue;
            }
            for (Size size : sizes) {
                result.put(new JSONObject().put("width", size.getWidth()).put("height", size.getHeight())
                        .put("minFrameNs", streams.getOutputMinFrameDuration(format, size))
                        .put("stallNs", streams.getOutputStallDuration(format, size)));
            }
        }
        return result;
    }

    private void open(CameraManager manager, String id, JSONObject camera) throws Exception {
        CompletableFuture<String> closed = new CompletableFuture<>();
        manager.openCamera(id, context.getMainExecutor(), new CameraDevice.StateCallback() {
            private String error;

            @Override public void onOpened(CameraDevice device) {
                device.close();
            }

            @Override public void onDisconnected(CameraDevice device) {
                error = "Camera disconnected";
                device.close();
            }

            @Override public void onError(CameraDevice device, int code) {
                error = "Camera error " + code;
                device.close();
            }

            @Override public void onClosed(CameraDevice device) {
                closed.complete(error);
            }
        });
        String error = closed.get(10, TimeUnit.SECONDS);
        if (error != null) {
            throw new IllegalStateException(error);
        }
        camera.put("opened", true);
    }
}
