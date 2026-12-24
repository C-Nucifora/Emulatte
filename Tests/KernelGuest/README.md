# Linux display regression guest

This test runs as PID 1 in a disposable ARM64 Linux VM on Emulatte's Apple
silicon engine. It drives virtio-gpu through DRM/KMS. The app list, launches
and lock state are synthetic. Keep these ramdisks out of Android builds and
production images.

## Build the ramdisks

Use Go 1.25 or later, Python 3 and an existing AOSP `mkbootimg.py` with its
companion files. Set `MKBOOTIMG` to that script and `MODULES` to a directory
containing the uncompressed modules listed in [pack.py](pack.py). They must
match the guest kernel. The reference run used Linux 6.18.32 with 4 KiB
pages. Include `virtio_blk.ko` for the storage test.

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
test disks. The packer writes only the init and vendor ramdisks. Pin the Go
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
