# Avo engine

Emulatte builds `avo-vmm` from [nizwar/avo at 8758854f168bcc1f13e9988e3177d2f03407994a](https://github.com/nizwar/avo/tree/8758854f168bcc1f13e9988e3177d2f03407994a).
Copyright 2026 Avo contributors.

The [LICENSE](LICENSE) and [NOTICE](NOTICE) are verbatim copies from that
revision. The notice describes all of Avo, including components outside this
engine.

## Which licence applies

- The engine uses the `avo-vmm`, `hvf` and `hvf-sys` crates under
  `engine/hvf`. Avo's notice, both READMEs and the workspace `Cargo.toml`
  declare BSD-3-Clause for those crates. Avo's
  [contribution terms](https://github.com/nizwar/avo/blob/8758854f168bcc1f13e9988e3177d2f03407994a/CONTRIBUTING.md#L77-L78)
  specify BSD-3-Clause for `engine/hvf`. The archive omits the full BSD text.
  We reconstructed [LICENSE-BSD-3-Clause](LICENSE-BSD-3-Clause) from the
  [SPDX text](https://github.com/spdx/license-list-data/blob/8ef412df51e71cd92dafdf837676973375627222/text/BSD-3-Clause.txt)
  and the copyright line in Avo's notice. Avo supplies no separate copyright
  line for the engine.
- The embedded Vulkan layer also uses `guest/gfxsync/src/frag_outputs.c` and
  `guest/gfxsync/src/frag_outputs.h` unchanged. We apply Avo's root Apache-2.0
  licence to both files. They are outside the engine crates and carry no
  separate licence headers.

## Local changes

The build applies the patches in `Tools/Engine/patches` in order. Both
engines give each instance its own device identifiers, create sparse data
disks and check the disk set on restart. They report boot progress,
reject malformed sparse images and ask the guest service to shut Android
down. They sync the partitions Android writes to and can return unused
memory and disk space to the Mac.

Both engines accept connections from the Mac app. A window's connections
close when the app ends its lease. By default, Android can't connect to
the Mac or its local networks. The engines keep instance and runtime folders
private and preserve each instance's verified boot policy.

The display code keeps changes that arrive while Android acknowledges a
previous change. It sends changed frames to subscribers and can deliver
them in IOSurfaces. The Vulkan layer reports long runs of pipeline
compilation. The engines expose performance counters, report their features
and support motion sensors, camera direction, speaker volume and mute.
Closing a connection releases its input. Stopping microphone sharing
discards pending samples.

The release engine, `avo-vmm`, also applies the `harden` patches. It checks
image signatures against the supplied key and keeps the old disks until
an update is confirmed. It enforces SELinux, disables the serial console,
removes debug ramdisk overrides and accepts only connections passed by its
parent. The `developer` patches apply only to `avo-vmm-dev` and add
optional WAV recording of audio sent to the Mac.

An offline build also applies `Tools/Engine/avo-vmm-offline.patch`. It
uses six pinned GitHub sources and removes the unused `defmt?/alloc` entry
from smoltcp's manifest.

Emulatte's local changes use Apache-2.0. The upstream terms still apply
to the original code.

## Files changed by the patches

Paths are relative to `engine/hvf/`. Each variant includes the shared
changes and its own section below. `M` means modified, `A` added and
`D` deleted. The last section lists the extra changes for `--offline`.

### Both engines

```text
M hvf/src/lib.rs
M hvf/src/memory.rs
M probe/tests/tiny_guest.rs
M vmm/layer/native_astc.c
M vmm/src/android.rs
M vmm/src/bluetooth.rs
M vmm/src/control.rs
M vmm/src/cuttlefish.rs
M vmm/src/disk.rs
M vmm/src/frames.rs
M vmm/src/machine.rs
M vmm/src/main.rs
M vmm/src/memory.rs
M vmm/src/modem.rs
M vmm/src/net.rs
M vmm/src/oemlock.rs
M vmm/src/pause.rs
M vmm/src/sensors.rs
M vmm/src/shm.rs
M vmm/src/sparse.rs
M vmm/src/virtio/block.rs
M vmm/src/virtio/console.rs
M vmm/src/virtio/fs/server.rs
M vmm/src/virtio/gpu.rs
M vmm/src/virtio/gpu/astc.rs
M vmm/src/virtio/gpu/gfxstream.rs
M vmm/src/virtio/gpu/render.rs
M vmm/src/virtio/input.rs
M vmm/src/virtio/media.rs
M vmm/src/virtio/mod.rs
M vmm/src/virtio/sound.rs
M vmm/src/virtio/vsock.rs
A vmm/src/control/tests/files.rs
A vmm/src/disk/discard.rs
A vmm/src/features.rs
A vmm/src/identity.rs
A vmm/src/instance.rs
A vmm/src/instance/tests.rs
A vmm/src/instance/tests/updates.rs
A vmm/src/instance/tests/updates/between.rs
A vmm/src/instance/tests/updates/replacements.rs
A vmm/src/instance/tests/updates/seed.rs
A vmm/src/instance/tests/updates/stale.rs
A vmm/src/milestones.rs
A vmm/src/net/guard.rs
A vmm/src/net/interfaces.rs
A vmm/src/passed.rs
A vmm/src/passed/tests.rs
A vmm/src/stats.rs
A vmm/src/virtio/balloon.rs
A vmm/src/virtio/block/tests/punch.rs
A vmm/src/virtio/gpu/surfaces.rs
A vmm/src/virtio/gpu/surfaces/ffi.rs
A vmm/src/virtio/gpu/surfaces/real.rs
A vmm/src/virtio/gpu/surfaces/tests.rs
A vmm/src/virtio/sound/gain.rs
A vmm/src/virtio/sound/playback.rs
D vmm/src/virtio/sound/tap.rs
```

### Release only

```text
M vmm/src/virtio/gpu/guest.rs
A vmm/src/avb.rs
A vmm/src/avb/avbtool.hex
A vmm/src/avb/tests.rs
```

### Developer only

```text
A vmm/src/virtio/sound/wav.rs
```

### Offline builds

```text
M Cargo.lock
M Cargo.toml
M crates/smoltcp/Cargo.toml
```
