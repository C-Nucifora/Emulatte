# Touchscreen to display mapping

`input-port-associations.xml` installs to `/vendor/etc` and ties each of the engine's 16 touchscreens to its own display. It needs no root, ADB or runtime setup.

Two signed test images with this mapping booted. On 26 December 2026, touches reached both a calculator and a notes app in separate Mac windows on a [development image](../../../Docs/FirstRun.md#results-from-26-december-2026). We still need to check all 16 mappings.

## Rule for the host

```
engine display index == engine touch index == DisplayAddress.getPort()     0 to 15
```

After `display N ...`, find the entry with `port == N` in the guest service's `displays` reply. Use its `id` for `launch`, and send touches as `touch N ...`. Android display IDs are assigned at run time, so never derive one from N.

## Why the port is the scanout index

Sources are avo-vmm at `8758854`, AOSP at `android-17.0.0_r2`, and the `android17-6.18` kernel branch.

1. avo-vmm advertises 16 scanouts and creates touchscreen N for scanout N (`cuttlefish.rs`, `virtio/gpu.rs`).
2. The kernel's virtio-gpu driver creates one CRTC and one connector per scanout, in index order, and lists them in that order. Unplugged scanouts are included (`virtgpu_display.c`, `drm_mode_config.c`).
3. The ranchu composer numbers displays by position in that list and returns the number as the port (`DrmClient::loadDrmDisplays`, `Display::getDisplayIdentificationData`). avo-vmm selects ranchu with `display_finder_mode=drm` in both graphics modes.
4. SurfaceFlinger and `LocalDisplayAdapter` pass the port on unchanged to `DisplayAddress` and to the input viewport.

The EDID affects the `local:...` unique ID, not the port. That is why this uses ports and not `touch.displayId` in an `.idc` file.

## How the input keys are made

`InputDevice::configureInternal` looks in this table for the device's descriptor as well as its location. For these touchscreens `EventHub` computes the descriptor as

```
sha1(":1af4:" + hex4(0x0100 + N) + ":uniqueId:avo_touch_screen_" + N)
```

`hex4` is four lowercase hex digits and N is decimal. To print the table:

```sh
for n in $(seq 0 15); do
  printf '%d ' "$n"
  printf ':1af4:%04x:uniqueId:avo_touch_screen_%d' $((0x0100 + n)) "$n" | shasum | cut -d' ' -f1
done
```

AOSP documents only the location as a key, so check the descriptor lookup again when changing the AOSP tag. Regenerate the table if the engine changes a touchscreen's name, vendor or product ID. A key that no longer matches gives no error, and that touchscreen's input goes to display 0.

## Limits

- While display N is absent, Android disables touchscreen N and drops its touches. Wait for port N to appear in `displays` before sending any.
- Android also ignores touches on a display that is off.
- The engine has one keyboard. This file does not route keys.
- A file at `/odm/etc/input-port-associations.xml` would replace this one. The pinned Cuttlefish `shared` and `vsoc_arm64_only` directories do not install either.

## Check a booted image

Run `dumpsys input` on a development build. Each `Avo Touch Screen N` should show `AssociatedDisplayPort: N`.
