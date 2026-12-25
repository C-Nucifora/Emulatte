# Linux regression guest

This test runs as PID 1 in a disposable ARM64 Linux VM on Emulatte's Apple
silicon engine. It drives virtio-gpu through DRM/KMS, and checks the engine's
cameras and memory with the drivers Android uses. The app list, launches
and lock state are synthetic. Keep these ramdisks out of Android builds and
production images.

## Build the ramdisks

Use Go 1.25 or later, Python 3 and an existing AOSP `mkbootimg.py` with its
companion files. Set `MKBOOTIMG` to that script and `MODULES` to a directory
containing the uncompressed modules listed in [pack.py](pack.py). They must
match the guest kernel. The reference run used Linux 6.18.32 with 4 KiB
pages. Include `virtio_blk.ko` for the storage test, `virtio-media.ko` for the
cameras and `virtio_balloon.ko` for the memory check. For the reference kernel,
`virtio-media.ko` comes from
`kernel/prebuilts/common-modules/virtual-device/6.18/arm64` and the other two
from `kernel/prebuilts/6.18/arm64`.

Run these commands from this directory on Linux amd64 or arm64.

```sh
set -eu
out=$(mktemp -d)
export GOTOOLCHAIN=local GOWORK=off GOPROXY=off CGO_ENABLED=0
go test -buildvcs=false .
GOOS=linux GOARCH=arm64 go vet -buildvcs=false .
GOOS=linux GOARCH=arm64 go build -buildvcs=false -trimpath -ldflags="-s -w" -o "$out/init" .
python3 -B pack.py --init "$out/init" --modules "$MODULES" --out "$out"
python3 -B "$MKBOOTIMG" --header_version 4 --ramdisk "$out/init.cpio" \
    --output "$out/init_boot.img"
python3 -B "$MKBOOTIMG" --header_version 4 --pagesize 2048 \
    --vendor_cmdline 'bootconfig loglevel=7 panic=-1' \
    --vendor_ramdisk "$out/vendor.cpio" --vendor_boot "$out/vendor_boot.img"
sha256sum "$out/init" "$out"/*.cpio "$out"/*.img
```

Use the two images with the matching kernel and the existing disposable
test disks. Start them with `avo-vmm-dev`, because the normal engine boots only
signed images. The packer writes only the init and vendor ramdisks. Pin the Go
toolchain, modules and `mkbootimg.py` version when comparing hashes.

## Check the displays

For each request, connect to the engine's `vsock.sock`, send `CONNECT 5701\n`
and wait for the `OK` line. Each JSON request and reply starts with a
four-byte big-endian byte count.

1. Send `{"v":1,"op":"displays"}` after each host attach, resize or removal.
   Check the returned ports and sizes. New and resized displays appear in
   `painted` by logical ID. Match the host `port` and use its `id` for `launch`.
2. With all 16 outputs attached, send `{"v":1,"op":"paint","producer":"linux"}`.
   Check for 16 verified heads with distinct colours and compare the host
   frames with `rgb`. Repeat with `"producer":"android2d"`. Both use XRGB8888.
   The first pixel in `rawBytes` is B,G,R,255 for Linux and R,G,B,255 for
   the simulated Android producer.
3. Check `status` for input events, display state and launch counts. Use
   `list`, `test.lock` with a boolean `locked`, and `launch` with the listed
   `package`, `activity` and logical `display` to exercise the launcher.
   `storage` reads kernel metadata. Send `shutdown` to power off the VM.

## Check the engine

[check.py](check.py) starts the engine itself, on an Apple silicon Mac, with a
folder that holds this guest's images. It takes about a minute.

```sh
python3 -B check.py build/Engine/avo-vmm-dev "$images"
```

- **Input.** A key and a finger that are down must go up when the control
  connection that set them closes.
- **Instance.** A first start makes it and a second one opens it without the
  image folder. A second engine, a lost manifest and an instance from an
  earlier engine must be refused with status 81, and no file may change.
- **Updates.** The developer engine must refuse one with status 80. This part
  starts no guest.
- **Milestones.** The guest writes the lines that init writes on an Emulatte
  image, at init's log level. Each must arrive as one event, and again on a
  stream that opens later. A message that quotes one must not count.
- **Cameras.** The guest makes the calls of Android's virtio-media camera HAL
  on both camera devices. The back camera must answer 1 and the front one 0,
  also when `--cameras` leaves it out. Linux 6.15 and later pass the HAL's
  `VIDIOC_QUERYCTRL` on as `VIDIOC_QUERY_EXT_CTRL`, so only a real kernel shows
  that the engine answers what the HAL asks.
- **Memory.** The guest uses 600 MiB and frees it. Without
  `--return-free-memory` the engine's footprint must stay, with it at least 80%
  must go back within 40 seconds. Then three threads take, mark, check and free
  memory while the engine takes free blocks back. A page that lost its contents
  or a new one that is not zero fails the check. `--churn` sets how many
  seconds that lasts.

By hand, `{"v":1,"op":"cameras"}` lists the camera devices and `milestones`
writes the lines and answers with the console's log level. `memory` takes
`"do"` with `take` and a size in `"mib"`, `free`, `churn` with the largest
buffer in `"mib"`, or `still`. Without `"do"` it reports the counts so far.
