//go:build linux

package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// The amd64 syscall package used by host tests lacks these arm64 constants.
const (
	sysFinitModule = 273 // __NR_finit_module on Linux arm64
	afVsock        = 40
	cidAny         = 0xffffffff
	cidHost        = 2
)

// struct sockaddr_vm from linux/vm_sockets.h.
type sockaddrVM struct {
	family, reserved uint16
	port, cid        uint32
	flags            uint8
	zero             [3]uint8
}

var _ [16]byte = [unsafe.Sizeof(sockaddrVM{})]byte{}

// mkdev packs a device number the way the kernel expects it from userspace.
func mkdev(major, minor uint32) uint64 {
	ma, mi := uint64(major), uint64(minor)
	return mi&0xff | (ma&0xfff)<<8 | (mi&^0xff)<<12 | (ma&^0xfff)<<32
}

func finitModule(fd int) error {
	if runtime.GOARCH != "arm64" {
		return syscall.ENOSYS
	}
	params := [1]byte{} // empty C string
	_, _, errno := syscall.Syscall(sysFinitModule, uintptr(fd), uintptr(unsafe.Pointer(&params[0])), 0)
	if errno != 0 {
		return errno
	}
	return nil
}

func bindVsock(fd int, port uint32) error {
	addr := sockaddrVM{family: afVsock, port: port, cid: cidAny}
	_, _, errno := syscall.Syscall(syscall.SYS_BIND, uintptr(fd), uintptr(unsafe.Pointer(&addr)), unsafe.Sizeof(addr))
	if errno != 0 {
		return errno
	}
	return nil
}

// syscall.Accept can't decode AF_VSOCK peers, so call accept4 directly.
func acceptVsock(fd int) (int, sockaddrVM, error) {
	var addr sockaddrVM
	size := uint32(unsafe.Sizeof(addr))
	conn, _, errno := syscall.Syscall6(syscall.SYS_ACCEPT4, uintptr(fd),
		uintptr(unsafe.Pointer(&addr)), uintptr(unsafe.Pointer(&size)), 0, 0, 0)
	if errno != 0 {
		return -1, addr, errno
	}
	return int(conn), addr, nil
}

var kmsg *os.File

func report(f string, args ...any) { fmt.Fprintf(kmsg, "<5>Emulatte test "+f+"\n", args...) }

func must(err error) {
	if err != nil {
		report("failed %v", err)
		poweroff()
	}
}

func guestInit() bool {
	return runtime.GOOS == "linux" && runtime.GOARCH == "arm64" && os.Getpid() == 1
}

func poweroff() {
	if !guestInit() {
		panic("fixture only")
	}
	report("Linux guest poweroff")
	time.Sleep(100 * time.Millisecond)
	if err := syscall.Reboot(syscall.LINUX_REBOOT_CMD_POWER_OFF); err != nil {
		panic(err)
	}
}

// Modules the ramdisk may lack, and where to note how loading them went.
var balloonModule, mediaModule string
var optionalModules = map[string]*string{
	"virtio_blk": &blockModule, "virtio_balloon": &balloonModule, "virtio-media": &mediaModule,
}

func load(name string) {
	result := optionalModules[name]
	f, err := os.Open("/" + name + ".ko")
	if result != nil && err != nil {
		*result = err.Error()
		return
	}
	must(err)
	defer f.Close()
	err = finitModule(int(f.Fd()))
	if result != nil {
		*result = "loaded"
		if err != nil {
			*result = err.Error()
		}
	}
	report("module %s err=%v", name, err)
}

func value(path string) string {
	b, _ := os.ReadFile(path)
	return strings.TrimSpace(string(b))
}

func special(sys string, path string) {
	var major, minor uint32
	_, err := fmt.Sscanf(value(sys+"/dev"), "%d:%d", &major, &minor)
	must(err)
	err = syscall.Mknod(path, syscall.S_IFCHR|0600, int(mkdev(major, minor)))
	if err != syscall.EEXIST {
		must(err)
	}
}

var inputs = map[string]int{}
var inputNodes []msg

func devices() {
	events, _ := filepath.Glob("/sys/class/input/event*")
	for _, e := range events {
		name := value(e + "/device/name")
		path := "/dev/" + filepath.Base(e)
		special(e, path)
		fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NONBLOCK, 0)
		must(err)
		report("device %s %s phys=%s", name, path, value(e+"/device/phys"))
		inputs[name] = fd
		inputNodes = append(inputNodes, msg{
			"path": path, "dev": value(e + "/dev"), "name": name,
			"phys": value(e + "/device/phys"), "id": value(e + "/device/modalias"),
		})
	}
}

func readInput() []string {
	result := []string{}
	for name, fd := range inputs {
		var raw [4096]byte
		for {
			n, _ := syscall.Read(fd, raw[:])
			if n <= 0 {
				break
			}
			for i := 0; i+24 <= n; i += 24 {
				typ := binary.LittleEndian.Uint16(raw[i+16:])
				code := binary.LittleEndian.Uint16(raw[i+18:])
				x := int32(binary.LittleEndian.Uint32(raw[i+20:]))
				if typ != 0 {
					result = append(result, fmt.Sprintf("%s %d:%d=%d", name, typ, code, x))
				}
			}
		}
	}
	sort.Strings(result)
	return result
}

func screens() map[string]string {
	entries, _ := filepath.Glob("/sys/class/drm/card*-*/status")
	result := map[string]string{}
	for _, e := range entries {
		if value(e) == "connected" {
			result[filepath.Base(filepath.Dir(e))] = strings.Split(value(filepath.Dir(e)+"/modes"), "\n")[0]
		}
	}
	return result
}

type msg = map[string]any

type fixtureApp struct {
	Package  string `json:"package"`
	Activity string `json:"activity"`
	Label    string `json:"label"`
}

var fixtureApps = []fixtureApp{
	{"local.emulatte.linux", "Diagnostic", "Linux diagnostic fixture"},
	{"local.emulatte.lime", "local.emulatte.lime.DisplayActivity", "Lime"},
	{"local.emulatte.cobalt", "local.emulatte.cobalt.DisplayActivity", "Cobalt"},
}

func component(req msg) *fixtureApp {
	for i := range fixtureApps {
		app := &fixtureApps[i]
		if req["package"] == app.Package && req["activity"] == app.Activity {
			return app
		}
	}
	return nil
}

// Read and write each host connection independently. Only complete requests
// acquire the lock, keeping KMS ownership and evdev consumption serialized.
var requestMu sync.Mutex

// Fixture state is local to this boot and is only accessed under requestMu.
type launchCounts struct {
	Accepted uint64 `json:"accepted"`
	Denied   uint64 `json:"denied"`
}

var launcherLocked bool
var launchTotals launchCounts
var launchesByPackage = func() map[string]*launchCounts {
	counts := make(map[string]*launchCounts, len(fixtureApps))
	for _, app := range fixtureApps {
		counts[app.Package] = &launchCounts{}
	}
	return counts
}()

// Keep the host's exact cold-launch error, including field order.
const lockedReply = `{"v":1,"ok":false,"code":"locked","error":"Unlock Android System to launch apps."}`

func handle(conn int) (stop bool) {
	f := os.NewFile(uintptr(conn), "vsock")
	defer f.Close()
	var length uint32
	if binary.Read(f, binary.BigEndian, &length) != nil || length > 1<<20 {
		return
	}
	buf := make([]byte, length)
	if _, err := io.ReadFull(f, buf); err != nil {
		return
	}
	var req msg
	if json.Unmarshal(buf, &req) != nil || req["v"] != float64(1) {
		return
	}
	reply, stop := dispatch(req)
	err := binary.Write(f, binary.BigEndian, uint32(len(reply)))
	if err == nil {
		_, err = f.Write(reply)
	}
	report("request %v size=%d err=%v", req["op"], len(reply), err)
	return stop
}

func dispatch(req msg) (reply []byte, stop bool) {
	requestMu.Lock()
	defer requestMu.Unlock()
	op, _ := req["op"].(string)
	out := msg{"v": 1, "ok": true}
	switch op {
	case "list":
		out["sdk"] = 1
		out["apps"] = fixtureApps
	case "test.lock":
		locked, ok := req["locked"].(bool)
		if !ok {
			out["ok"], out["error"] = false, "locked must be a boolean"
			break
		}
		launcherLocked = locked
		out["locked"] = launcherLocked
	case "launch":
		pkg, _ := req["package"].(string)
		counts := launchesByPackage[pkg]
		if launcherLocked {
			launchTotals.Denied++
			if counts != nil {
				counts.Denied++
			}
			return []byte(lockedReply), false
		}
		displayRequest(op, req, out)
		if out["ok"] == true && out["launched"] == true {
			launchTotals.Accepted++
			if counts != nil {
				counts.Accepted++
			}
		}
	case "displays", "status", "paint":
		displayRequest(op, req, out)
		if op == "status" {
			out["locked"] = launcherLocked
			out["accepted"], out["denied"] = launchTotals.Accepted, launchTotals.Denied
			out["byPackage"] = launchesByPackage
			out["events"] = readInput()
			out["inputs"] = len(inputs)
			out["inputNodes"] = inputNodes
		}
	case "storage":
		storage(out)
	case "cameras":
		cameras(out)
	case "memory":
		memory(req, out)
	case "milestones":
		milestones(out)
	case "shutdown":
		stop = true
	default:
		out["ok"] = false
		out["error"] = "Unsupported Linux diagnostic"
	}
	reply, _ = json.Marshal(out)
	return
}

func main() {
	if !guestInit() {
		return
	}
	kmsg, _ = os.OpenFile("/dev/kmsg", os.O_WRONLY, 0)
	report("pid=%d guest_page_size=%d", os.Getpid(), os.Getpagesize())
	must(syscall.Mount("sysfs", "/sys", "sysfs", 0, ""))
	must(syscall.Mount("proc", "/proc", "proc", 0, ""))
	// Load PCI and DMA dependencies before their drivers.
	for _, name := range []string{
		"virtio_pci_legacy_dev", "virtio_pci_modern_dev", "virtio_pci",
		"virtio_blk", "virtio_console", "vmw_vsock_virtio_transport",
		"virtio_input", "virtio_dma_buf", "virtio-gpu",
		"virtio_balloon", "virtio-media",
	} {
		load(name)
	}
	time.Sleep(200 * time.Millisecond)
	devices()
	if value("/sys/class/tty/hvc2/dev") != "" {
		special("/sys/class/tty/hvc2", "/dev/hvc2")
		if f, e := os.OpenFile("/dev/hvc2", os.O_WRONLY|syscall.O_NOCTTY|syscall.O_NONBLOCK, 0); e == nil {
			fmt.Fprintln(f, "Emulatte Linux fixture")
			f.Close()
		}
	}
	sock, err := syscall.Socket(afVsock, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	must(err)
	must(bindVsock(sock, 5701))
	must(syscall.Listen(sock, 128))
	report("vsock READY displays=%v", screens())
	for {
		conn, addr, e := acceptVsock(sock)
		if e == syscall.EINTR || e == syscall.ECONNABORTED || e == syscall.ECONNRESET {
			continue
		}
		must(e)
		if addr.family != afVsock || addr.cid != cidHost {
			syscall.Close(conn)
			continue
		}
		go func(fd int) {
			if handle(fd) {
				poweroff()
			}
		}(conn)
	}
}
