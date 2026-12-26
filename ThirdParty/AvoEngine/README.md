# Avo engine

Emulatte builds `avo-vmm` from [nizwar/avo at 8758854f168bcc1f13e9988e3177d2f03407994a](https://github.com/nizwar/avo/tree/8758854f168bcc1f13e9988e3177d2f03407994a).
Copyright 2026 Avo contributors.

The [LICENSE](LICENSE) and [NOTICE](NOTICE) are verbatim copies from that
revision. The notice describes all of Avo, including components outside this
engine.

## Which licence applies

- The engine uses the `avo-vmm`, `hvf` and `hvf-sys` crates under
  `engine/hvf`. Avo's notice, both READMEs and the workspace `Cargo.toml`
  declare BSD-3-Clause for those crates. The archive omits the full BSD text.
  We reconstructed [LICENSE-BSD-3-Clause](LICENSE-BSD-3-Clause) from the
  [SPDX text](https://github.com/spdx/license-list-data/blob/8ef412df51e71cd92dafdf837676973375627222/text/BSD-3-Clause.txt)
  and the copyright line in Avo's notice. Avo supplies no separate copyright
  line for the engine.
- The embedded Vulkan layer also uses `guest/gfxsync/src/frag_outputs.c` and
  `guest/gfxsync/src/frag_outputs.h` unchanged. We apply Avo's root Apache-2.0
  licence to both files. They are outside the engine crates and carry no
  separate licence headers.

## Local changes

Emulatte applies the patches in `Tools/Engine/patches` in order. They request
shutdown through the guest service, create sparse data disks, check the
writable disk set on restart and reject malformed sparse images. They preserve
display changes that arrive while the guest acknowledges an earlier change.

They also refuse connections from Android to the Mac's loopback address and
local networks, sync
only the partitions a guest wrote, publish only frames that changed and that
somebody watches, open the microphone during a recording
and drop what it heard when sharing stops,
keep the instance and runtime folders private, keep an instance in the boot
state it was made in, keep the images and disks of a release in one folder,
update it with a way back and report which variant runs. Apps hear how far Android got.
New control commands return counters, list the engine's features and set the
motion sensors. Input ends with the connection that set it, and every stop asks
Android once it runs. Cameras tell Android which way they look. With a flag, memory
or disk space that the guest has free goes back to the Mac. A window can get its frames in
IOSurfaces that the renderer fills.

The `harden` patches set SELinux to enforcing, disable the serial
console, remove debug ramdisk overrides, name the variant and start only images
signed with a given key. Only `avo-vmm` includes these patches.
Only `avo-vmm-dev` includes the `developer` patches, which add an optional WAV
capture of audio submitted to the Mac.

Under `engine/hvf/vmm/src` the patches add `avb.rs`, `avb/`, `disk/`, `features.rs`,
`instance.rs`, `instance/`, `milestones.rs`, `net/`, `stats.rs`,
`virtio/balloon.rs`, `virtio/sound/wav.rs` (developer only),
`virtio/gpu/surfaces.rs` and `virtio/gpu/surfaces/`, and change these files.

- `android.rs`, `control.rs`, `cuttlefish.rs`, `disk.rs`, `frames.rs`,
  `machine.rs`, `main.rs`, `memory.rs`, `net.rs`, `pause.rs`, `sensors.rs` and
  `sparse.rs`
- `virtio/block.rs`, `virtio/console.rs`, `virtio/gpu.rs`,
  `virtio/gpu/gfxstream.rs`, `virtio/gpu/guest.rs`, `virtio/gpu/render.rs`,
  `virtio/media.rs`, `virtio/mod.rs` and `virtio/sound.rs`

Under `engine/hvf/hvf/src` they change `lib.rs` and `memory.rs`. They also
change `engine/hvf/probe/tests/tiny_guest.rs`.

Only the `--offline` build applies `Tools/Engine/avo-vmm-offline.patch`.
It points the workspace and lockfile at six pinned GitHub sources and removes
the unused `defmt?/alloc` entry from smoltcp's manifest. The local changes
follow Emulatte's Apache-2.0 licence. The upstream terms still apply
to the original code.
