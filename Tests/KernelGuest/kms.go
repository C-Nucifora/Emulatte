//go:build linux

package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

// Linux DRM UAPI. Typed pointers keep the backing arrays live while the
// kernel follows the 64-bit userspace addresses in these requests.
const (
	getResources     = 0xc04064a0
	getCRTC          = 0xc06864a1
	setCRTC          = 0xc06864a2
	getEncoder       = 0xc01464a6
	getConnector     = 0xc05064a7
	addFB            = 0xc01c64ae
	rmFB             = 0xc00464af
	dirtyFB          = 0xc01864b1
	createDumb       = 0xc02064b2
	mapDumb          = 0xc01064b3
	destroyDumb      = 0xc00464b4
	preferredMode    = 1 << 3
	connected        = 1
	disconnected     = 2
	virtualConnector = 15
)

type resourceRequest struct {
	fbs, crtcs, connectors, encoders             *uint32
	numFBs, numCRTCs, numConnectors, numEncoders uint32
	minWidth, maxWidth, minHeight, maxHeight     uint32
}

type modeInfo struct {
	clock                                       uint32
	width, hsyncStart, hsyncEnd, htotal, hskew  uint16
	height, vsyncStart, vsyncEnd, vtotal, vscan uint16
	refresh, flags, kind                        uint32
	name                                        [32]byte
}

type connectorRequest struct {
	encoders                                *uint32
	modes                                   *modeInfo
	props                                   *uint32
	values                                  *uint64
	numModes, numProps, numEncoders         uint32
	encoderID, id, kind, typeID, connection uint32
	mmWidth, mmHeight, subpixel, pad        uint32
}

type encoderRequest struct{ id, kind, crtc, possibleCRTCs, possibleClones uint32 }
type crtcRequest struct {
	connectors                                *uint32
	count, id, fb, x, y, gammaSize, modeValid uint32
	mode                                      modeInfo
}
type dumbRequest struct {
	height, width, bpp, flags, handle, pitch uint32
	size                                     uint64
}
type fbRequest struct{ id, width, height, pitch, bpp, depth, handle uint32 }
type mapRequest struct {
	handle, pad uint32
	offset      uint64
}
type dirtyRequest struct {
	fb, flags, color, numClips uint32
	clips                      uint64
}

// Fail at build time if Go's layout differs from the Linux 6.18.32 headers.
var (
	_ [64]byte  = [unsafe.Sizeof(resourceRequest{})]byte{}
	_ [80]byte  = [unsafe.Sizeof(connectorRequest{})]byte{}
	_ [20]byte  = [unsafe.Sizeof(encoderRequest{})]byte{}
	_ [104]byte = [unsafe.Sizeof(crtcRequest{})]byte{}
	_ [36]byte  = [unsafe.Offsetof(crtcRequest{}.mode)]byte{}
	_ [68]byte  = [unsafe.Sizeof(modeInfo{})]byte{}
	_ [32]byte  = [unsafe.Sizeof(dumbRequest{})]byte{}
	_ [28]byte  = [unsafe.Sizeof(fbRequest{})]byte{}
	_ [16]byte  = [unsafe.Sizeof(mapRequest{})]byte{}
	_ [24]byte  = [unsafe.Sizeof(dirtyRequest{})]byte{}
)

func drmIO[T any](fd int, op uintptr, arg *T) error {
	for {
		_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), op, uintptr(unsafe.Pointer(arg)))
		runtime.KeepAlive(arg)
		if errno == syscall.EINTR {
			continue
		}
		if errno != 0 {
			return fmt.Errorf("ioctl %#x: %w", op, errno)
		}
		return nil
	}
}

func resources(fd int) (crtcs, connectors []uint32, err error) {
	crtcs, connectors = []uint32{}, []uint32{}
	for {
		r := resourceRequest{
			crtcs: unsafe.SliceData(crtcs), numCRTCs: uint32(len(crtcs)),
			connectors: unsafe.SliceData(connectors), numConnectors: uint32(len(connectors)),
		}
		if err := drmIO(fd, getResources, &r); err != nil {
			return nil, nil, fmt.Errorf("GETRESOURCES: %w", err)
		}
		if r.numCRTCs <= uint32(len(crtcs)) && r.numConnectors <= uint32(len(connectors)) {
			return crtcs[:r.numCRTCs], connectors[:r.numConnectors], nil
		}
		crtcs = make([]uint32, max(int(r.numCRTCs), len(crtcs)))
		connectors = make([]uint32, max(int(r.numConnectors), len(connectors)))
	}
}

type connectorInfo struct {
	raw      connectorRequest
	modes    []modeInfo
	encoders []uint32
}

func probeConnector(fd int, id uint32) (connectorInfo, error) {
	var c connectorInfo
	// Zero modes on the first call forces a fresh probe as DRM master.
	// Leave property capacity at zero because we don't need property values.
	for {
		c.raw = connectorRequest{
			id: id, modes: unsafe.SliceData(c.modes), numModes: uint32(len(c.modes)),
			encoders: unsafe.SliceData(c.encoders), numEncoders: uint32(len(c.encoders)),
		}
		if err := drmIO(fd, getConnector, &c.raw); err != nil {
			return c, fmt.Errorf("GETCONNECTOR: %w", err)
		}
		if c.raw.numModes <= uint32(len(c.modes)) && c.raw.numEncoders <= uint32(len(c.encoders)) {
			c.modes = c.modes[:c.raw.numModes]
			c.encoders = c.encoders[:c.raw.numEncoders]
			return c, nil
		}
		c.modes = make([]modeInfo, max(1, len(c.modes), int(c.raw.numModes)))
		c.encoders = make([]uint32, max(len(c.encoders), int(c.raw.numEncoders)))
	}
}

func (m modeInfo) describe() msg {
	return msg{
		"name": strings.TrimRight(string(m.name[:]), "\x00"), "width": m.width,
		"height": m.height, "refreshHz": m.refresh, "clockKHz": m.clock,
		"preferred": m.kind&preferredMode != 0, "type": m.kind, "flags": m.flags,
	}
}

type issues []string

func (e *issues) add(format string, args ...any) {
	*e = append(*e, fmt.Sprintf(format, args...))
}

// Virtio lists the requested mode as preferred alongside fallback modes.
func chooseMode(modes []modeInfo) modeInfo {
	var first modeInfo
	for _, m := range modes {
		if m.width == 0 || m.height == 0 {
			continue
		}
		if m.kind&preferredMode != 0 {
			return m
		}
		if first.width == 0 {
			first = m
		}
	}
	return first
}

// The initramfs has no udev. Discover primary nodes independently of the
// cached connector status, including guests without /sys/class/drm links.
type drmNode struct {
	name, dev, sys, path, statusBefore string
}

func drmNodes(info msg, detailed bool) []drmNode {
	var major string
	for _, line := range strings.Split(value("/proc/devices"), "\n") {
		if strings.HasPrefix(line, "Block devices:") {
			break
		}
		if fields := strings.Fields(line); len(fields) == 2 && fields[1] == "drm" {
			major = fields[0]
			break
		}
	}
	info["procMajor"] = major
	entries, err := os.ReadDir("/sys/class/drm")
	if err != nil {
		info["classError"] = err.Error()
	}
	var nodes []drmNode
	hasCard := false
	for _, entry := range entries {
		name := entry.Name()
		sys := "/sys/class/drm/" + name
		if name == "version" {
			info["version"] = value(sys)
			continue
		}
		n := drmNode{name: name, sys: sys}
		index, card := strings.CutPrefix(name, "card")
		if _, err := strconv.ParseUint(index, 10, 32); card && err == nil {
			hasCard = true
			n.path = "/dev/dri/" + name
		} else if !detailed {
			continue
		} else if strings.Contains(name, "-") {
			n.statusBefore = value(sys + "/status")
		}
		n.dev = value(sys + "/dev")
		if n.path != "" && n.dev == "" && major != "" {
			n.dev = major + ":" + index
		}
		nodes = append(nodes, n)
	}
	if !hasCard && major != "" {
		// The guest has a single virtio GPU even when the class links are absent.
		nodes = append(nodes, drmNode{name: "card0", dev: major + ":0", path: "/dev/dri/card0"})
		info["fallback"] = "/proc/devices"
	}
	return nodes
}

func (n *drmNode) describe() msg {
	result := msg{"dev": n.dev, "path": n.path, "sysfs": n.sys}
	if n.sys == "" {
		return result
	}
	for _, attr := range []string{"uevent", "device/uevent", "device/modalias", "device/vendor", "device/device", "enabled", "connector_id"} {
		if text := value(n.sys + "/" + attr); text != "" {
			result[attr] = text
		}
	}
	for _, link := range []string{"device", "device/driver", "device/driver/module"} {
		if target, err := filepath.EvalSymlinks(n.sys + "/" + link); err == nil {
			result[link] = target
		}
	}
	if strings.Contains(n.name, "-") {
		result["statusBefore"] = n.statusBefore
		if status, err := os.ReadFile(n.sys + "/status"); err != nil {
			result["statusError"] = err.Error()
		} else {
			result["status"] = strings.TrimSpace(string(status))
		}
		if modes, err := os.ReadFile(n.sys + "/modes"); err != nil {
			result["modesError"] = err.Error()
		} else {
			result["modes"] = strings.Fields(string(modes))
		}
		if edid, err := os.ReadFile(n.sys + "/edid"); err == nil {
			result["edidBytes"] = len(edid)
		}
	}
	return result
}

type kmsCard struct {
	fd     int
	active map[uint32]*framebuffer // CRTC ID -> framebuffer owned by this PID 1
}

// Keep master and framebuffer ownership across separate vsock requests.
var cards = make(map[string]*kmsCard)

func (n *drmNode) open() (*kmsCard, error) {
	var major, minor uint32
	if _, err := fmt.Sscanf(n.dev, "%d:%d", &major, &minor); err != nil || major != 226 {
		return nil, fmt.Errorf("invalid DRM device number %q", n.dev)
	}
	if card := cards[n.dev]; card != nil {
		return card, nil
	}
	if err := os.MkdirAll(filepath.Dir(n.path), 0755); err != nil {
		return nil, err
	}
	dev := mkdev(major, minor)
	if err := syscall.Mknod(n.path, syscall.S_IFCHR|0600, int(dev)); err != nil && err != syscall.EEXIST {
		return nil, fmt.Errorf("mknod %s: %w", n.path, err)
	}
	var st syscall.Stat_t
	if err := syscall.Lstat(n.path, &st); err != nil {
		return nil, err
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFCHR || st.Rdev != dev {
		return nil, fmt.Errorf("%s is not DRM device %s", n.path, n.dev)
	}
	fd, err := syscall.Open(n.path, syscall.O_RDWR|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", n.path, err)
	}
	card := &kmsCard{fd: fd, active: make(map[uint32]*framebuffer)}
	cards[n.dev] = card
	return card, nil
}

type framebuffer struct {
	connector, fb, handle uint32
	displayID             int
	mode                  modeInfo
	verified              bool
	app                   *fixtureApp
}

func (b framebuffer) release(fd int) error {
	var result error
	if b.fb != 0 {
		if err := drmIO(fd, rmFB, &b.fb); err != nil {
			result = fmt.Errorf("RMFB %d: %w", b.fb, err)
		}
	}
	if b.handle != 0 {
		if err := drmIO(fd, destroyDumb, &b.handle); err != nil {
			result = errors.Join(result, fmt.Errorf("DESTROY_DUMB %d: %w", b.handle, err))
		}
	}
	return result
}

func headColor(index int) uint32 {
	// Index by virtio scanout, independent of connector enumeration order.
	// Except for pure green, every colour exposes a red/blue channel swap.
	palette := [...]uint32{
		0xff0000, 0x00ff00, 0x0000ff, 0xc0ff20,
		0x00ffff, 0xff00a0, 0xffa000, 0xa080ff,
		0x006080, 0xffffa0, 0x80a000, 0xa00040,
		0x20e080, 0x6020c0, 0x40a0ff, 0xc08060,
	}
	if index >= 0 && index < len(palette) {
		return palette[index]
	}
	return (uint32(index)*0x619e37 + 0x403020) & 0xffffff
}

type pixelProducer string

const (
	linuxProducer   pixelProducer = "linux"
	androidProducer pixelProducer = "android2d"
)

func paintProducer(req msg) (pixelProducer, bool) {
	v, supplied := req["producer"]
	if !supplied {
		return linuxProducer, true
	}
	name, _ := v.(string)
	p := pixelProducer(name)
	return p, p == linuxProducer || p == androidProducer
}

func (p pixelProducer) pixel(rgb [3]byte) [4]byte {
	// Keep ADDFB's XRGB8888 label for both paths. Only the Android 2D
	// diagnostic writes the little-endian bytes of XBGR8888.
	if p == androidProducer {
		return [4]byte{rgb[0], rgb[1], rgb[2], 0xff}
	}
	return [4]byte{rgb[2], rgb[1], rgb[0], 0xff}
}

// DRM may pad the end of each line. Return a copy of the first mapped
// pixel so rawBytes is a JSON array even after the mapping is released.
func paintRows(pixels []byte, d dumbRequest, pixel [4]byte) [4]byte {
	word := binary.LittleEndian.Uint32(pixel[:])
	for y := range int(d.height) {
		row := pixels[y*int(d.pitch):]
		for x := range int(d.width) {
			binary.LittleEndian.PutUint32(row[x*4:], word)
		}
	}
	return [4]byte(pixels[:4])
}

func fillDumb(fd int, d dumbRequest, pixel [4]byte, head msg) error {
	m := mapRequest{handle: d.handle}
	if err := drmIO(fd, mapDumb, &m); err != nil {
		return fmt.Errorf("MAP_DUMB: %w", err)
	}
	head["mapOffset"] = m.offset
	if d.width == 0 || d.height == 0 || uint64(d.pitch) < uint64(d.width)*4 || d.size < uint64(d.pitch)*uint64(d.height) ||
		int(d.size) <= 0 || int64(m.offset) < 0 {
		return fmt.Errorf("invalid mapping: pitch=%d size=%d offset=%d", d.pitch, d.size, m.offset)
	}
	pixels, err := syscall.Mmap(fd, int64(m.offset), int(d.size), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		return fmt.Errorf("mmap: %w", err)
	}
	raw := paintRows(pixels, d, pixel)
	head["rawBytes"] = raw
	if err := syscall.Munmap(pixels); err != nil {
		return fmt.Errorf("munmap: %w", err)
	}
	if raw != pixel {
		return fmt.Errorf("framebuffer readback %v, expected %v", raw, pixel)
	}
	return nil
}

type route struct {
	index         int
	crtc, encoder uint32
}

// The host addresses a scanout by port. The guest deliberately assigns a
// different logical display ID to exercise the host's mapping on launch.
type displayOutput struct {
	card        *kmsCard
	name, label string
	connector   uint32
	route       route
	mode        modeInfo
}

func (d displayOutput) id() int {
	if d.route.index == 0 {
		return 0
	}
	return 7*d.route.index + 1
}

func (d displayOutput) describe() msg {
	return msg{"id": d.id(), "uniqueID": fmt.Sprintf("test:%d", d.route.index),
		"port": d.route.index, "width": d.mode.width, "height": d.mode.height}
}

func (d displayOutput) current() *framebuffer {
	b := d.card.active[d.route.crtc]
	if b == nil || b.connector != d.connector || b.displayID != d.id() {
		return nil
	}
	return b
}

func (d displayOutput) changed() bool {
	b := d.current()
	return b == nil || !b.verified || b.mode != d.mode
}

func (c crtcRequest) matches(fb uint32, mode modeInfo) bool {
	return c.modeValid != 0 && c.fb == fb && c.x == 0 && c.y == 0 &&
		c.mode.width == mode.width && c.mode.height == mode.height
}

func (d displayOutput) paint(app *fixtureApp, producer pixelProducer, head msg) (err error) {
	card, connector, r, mode := d.card, d.connector, d.route, d.mode
	old := card.active[r.crtc]
	var assigned *fixtureApp
	if current := d.current(); current != nil {
		assigned = current.app
	}
	if app == nil {
		app = assigned
	}
	head["card"], head["connector"], head["connectorID"] = d.name, d.label, connector
	head["encoderID"], head["crtcID"], head["scanout"] = r.encoder, r.crtc, r.index
	head["display"] = d.id()
	if app != nil {
		head["package"], head["activity"] = app.Package, app.Activity
	}
	color := headColor(r.index)
	rgb := [3]byte{byte(color >> 16), byte(color >> 8), byte(color)}
	head["rgb"], head["producer"] = rgb, producer
	head["hex"] = fmt.Sprintf("#%06X", color)
	head["mode"] = mode.describe()
	head["format"] = "XRGB8888"
	head["verified"] = false
	dumb := dumbRequest{width: uint32(mode.width), height: uint32(mode.height), bpp: 32}
	if err := drmIO(card.fd, createDumb, &dumb); err != nil {
		return fmt.Errorf("CREATE_DUMB: %w", err)
	}
	next := &framebuffer{connector: connector, handle: dumb.handle, displayID: d.id(), mode: mode, app: assigned}
	defer func() {
		if card.active[r.crtc] != next {
			err = errors.Join(err, next.release(card.fd))
		}
	}()
	fb := fbRequest{width: dumb.width, height: dumb.height, pitch: dumb.pitch, bpp: 32, depth: 24, handle: dumb.handle}
	if err := drmIO(card.fd, addFB, &fb); err != nil {
		return fmt.Errorf("ADDFB: %w", err)
	}
	next.fb = fb.id
	head["handle"], head["fbID"], head["pitch"], head["size"] = dumb.handle, fb.id, dumb.pitch, dumb.size
	if err := fillDumb(card.fd, dumb, producer.pixel(rgb), head); err != nil {
		return err
	}
	set := crtcRequest{connectors: &connector, count: 1, id: r.crtc, fb: fb.id, modeValid: 1, mode: mode}
	if err := drmIO(card.fd, setCRTC, &set); err != nil {
		return fmt.Errorf("SETCRTC: %w", err)
	}
	// The previous framebuffer is still live if any earlier step failed.
	card.active[r.crtc] = next
	if old != nil {
		err = old.release(card.fd)
	}
	if e := drmIO(card.fd, dirtyFB, &dirtyRequest{fb: fb.id}); e != nil {
		err = errors.Join(err, fmt.Errorf("DIRTYFB: %w", e))
	}
	actual := crtcRequest{id: r.crtc}
	if e := drmIO(card.fd, getCRTC, &actual); e != nil {
		return errors.Join(err, fmt.Errorf("GETCRTC: %w", e))
	}
	head["width"], head["height"] = actual.mode.width, actual.mode.height
	head["activeFB"], head["activeMode"] = actual.fb, actual.mode.describe()
	if !actual.matches(fb.id, mode) {
		return errors.Join(err, fmt.Errorf("GETCRTC mismatch: valid=%d fb=%d size=%dx%d origin=%d,%d",
			actual.modeValid, actual.fb, actual.mode.width, actual.mode.height, actual.x, actual.y))
	}
	// A failed flush or verification must be retried on the next discovery.
	if err == nil {
		next.verified = true
		next.app = app
	}
	head["verified"] = next.verified
	return err
}

// A failed resource query gives nil. On a successful query, keep any
// connector with an inconclusive probe and retire confirmed disconnects.
type connections map[uint32]uint32

func (states connections) removed(id uint32) bool {
	state, found := states[id]
	return states != nil && (!found || state == disconnected)
}

func (card *kmsCard) disableUnplugged(name string, states connections, errs *issues) {
	for crtc, b := range card.active {
		if !states.removed(b.connector) {
			continue
		}
		if err := drmIO(card.fd, setCRTC, &crtcRequest{id: crtc}); err != nil {
			errs.add("%s disable CRTC %d: %v", name, crtc, err)
		}
		// A confirmed disconnect invalidates the cache even if the CRTC
		// disappeared first. RMFB also detaches a still-bound framebuffer.
		delete(card.active, crtc)
		if err := b.release(card.fd); err != nil {
			errs.add("%s retire CRTC %d: %v", name, crtc, err)
		}
	}
}

// possible_crtcs uses positions in the full resource array. Unplugging a
// connector leaves a gap, so the ordinal of a connected head is unreliable.
func (selected route) consider(encoder encoderRequest, current uint32, crtcs []uint32, used map[uint32]bool) route {
	for i, crtc := range crtcs {
		if used[crtc] || encoder.possibleCRTCs&(uint32(1)<<i) == 0 {
			continue
		}
		if selected.crtc == 0 || (encoder.id == current && crtc == encoder.crtc) {
			selected = route{index: i, crtc: crtc, encoder: encoder.id}
		}
	}
	return selected
}

func (card *kmsCard) findRoute(c connectorInfo, crtcs []uint32, used map[uint32]bool, details msg, errs *issues) route {
	var selected route
	encoders := []msg{}
	for _, id := range c.encoders {
		encoder := encoderRequest{id: id}
		if err := drmIO(card.fd, getEncoder, &encoder); err != nil {
			errs.add("connector %d GETENCODER %d: %v", c.raw.id, id, err)
			continue
		}
		encoders = append(encoders, msg{"id": id, "crtcID": encoder.crtc, "possibleCRTCs": encoder.possibleCRTCs})
		selected = selected.consider(encoder, c.raw.encoderID, crtcs, used)
	}
	details["encoders"] = encoders
	if selected.crtc != 0 {
		details["scanout"], details["crtcID"] = selected.index, selected.crtc
	}
	return selected
}

func (card *kmsCard) inspect(name string, info, outputs msg, errs *issues) (targets []displayOutput, states connections) {
	crtcs, ids, err := resources(card.fd)
	if err != nil {
		info["error"] = err.Error()
		errs.add("%s: %v", name, err)
		return
	}
	info["crtcIDs"], info["connectorIDs"] = crtcs, ids
	used := map[uint32]bool{}
	states = connections{}
	connectors := []msg{}
	for _, id := range ids {
		details := msg{"id": id}
		connectors = append(connectors, details)
		c, err := probeConnector(card.fd, id)
		if err != nil {
			states[id] = 0
			details["error"] = err.Error()
			errs.add("%s connector %d: %v", name, id, err)
			continue
		}
		raw := c.raw
		states[id] = raw.connection
		label := fmt.Sprintf("%s-%d-%d", name, raw.kind, raw.typeID)
		if raw.kind == virtualConnector {
			label = fmt.Sprintf("%s-Virtual-%d", name, raw.typeID)
		}
		details["name"], details["type"], details["typeID"] = label, raw.kind, raw.typeID
		details["connection"], details["connected"] = raw.connection, raw.connection == connected
		details["mmWidth"], details["mmHeight"] = raw.mmWidth, raw.mmHeight
		details["currentEncoderID"] = raw.encoderID
		r := card.findRoute(c, crtcs, used, details, errs)
		modes := []msg{}
		for _, m := range c.modes {
			modes = append(modes, m.describe())
		}
		details["modes"] = modes
		if raw.connection != connected {
			continue
		}
		selected := chooseMode(c.modes)
		if selected.width == 0 || r.crtc == 0 {
			details["error"] = "no usable mode or CRTC"
			errs.add("%s connector %d: %d modes, CRTC %d", label, id, len(modes), r.crtc)
			continue
		}
		used[r.crtc] = true
		outputs[label] = fmt.Sprintf("%dx%d", selected.width, selected.height)
		details["selectedMode"] = selected.describe()
		target := displayOutput{card: card, name: name, label: label, connector: id, route: r, mode: selected}
		details["display"] = target.id()
		if b := target.current(); b != nil && b.app != nil {
			details["package"], details["activity"] = b.app.Package, b.app.Activity
		}
		targets = append(targets, target)
	}
	info["connectors"] = connectors
	return targets, states
}

func (d displayOutput) draw(app *fixtureApp, producer pixelProducer, errs *issues) msg {
	head := msg{}
	if err := d.paint(app, producer, head); err != nil {
		head["error"] = err.Error()
		errs.add("%s: %v", d.label, err)
	}
	return head
}

func discoverDisplays(targets []displayOutput, out msg, errs *issues) {
	displays := []msg{}
	painted := []int{}
	for _, target := range targets {
		displays = append(displays, target.describe())
		if target.changed() {
			head := target.draw(nil, linuxProducer, errs)
			if head["error"] == nil {
				painted = append(painted, target.id())
			}
		}
	}
	out["displays"], out["painted"] = displays, painted
}

func launch(targets []displayOutput, app *fixtureApp, id int, out msg, errs *issues) {
	var target *displayOutput
	for i := range targets {
		if targets[i].id() != id {
			continue
		}
		if target != nil {
			errs.add("ambiguous logical display ID %d", id)
			return
		}
		target = &targets[i]
	}
	if target == nil {
		errs.add("no connected display with logical ID %d", id)
		return
	}
	head := target.draw(app, linuxProducer, errs)
	out["head"] = head
	out["launched"] = head["error"] == nil
	out["package"], out["activity"] = app.Package, app.Activity
	out["display"], out["port"] = id, target.route.index
	out["width"], out["height"] = head["width"], head["height"]
}

func displayRequest(op string, req, out msg) {
	producer := linuxProducer
	if op == "paint" {
		var ok bool
		producer, ok = paintProducer(req)
		if !ok {
			out["ok"], out["error"] = false, "paint producer must be linux or android2d"
			return
		}
		out["producer"] = producer
	}
	var app *fixtureApp
	var displayID int
	if op == "launch" {
		out["launched"] = false
		app = component(req)
		if app == nil {
			out["ok"], out["error"] = false, "unknown package/activity pair"
			return
		}
		id, ok := req["display"].(float64)
		if !ok || id < 0 || id != float64(int(id)) {
			out["ok"], out["error"] = false, "display must be a nonnegative integer logical ID"
			return
		}
		displayID = int(id)
	}

	detailed := op == "status" || op == "paint"
	drm, probed := msg{}, msg{}
	cardInfo := map[string]msg{}
	if detailed {
		drm["beforeProbe"] = screens()
	}
	errs := issues{}
	nodes := drmNodes(drm, detailed)
	var targets []displayOutput
	for _, n := range nodes {
		if n.path == "" {
			continue
		}
		card, err := n.open()
		info := msg{"path": n.path, "dev": n.dev}
		cardInfo[n.name] = info
		if err != nil {
			errs.add("%s: %v", n.name, err)
			info["error"] = err.Error()
			continue
		}
		found, states := card.inspect(n.name, info, probed, &errs)
		targets = append(targets, found...)
		if op == "paint" || op == "displays" {
			card.disableUnplugged(n.name, states, &errs)
		}
	}
	if len(cardInfo) == 0 {
		errs.add("no DRM primary node discovered")
	}
	sort.Slice(targets, func(i, j int) bool { return targets[i].route.index < targets[j].route.index })
	switch op {
	case "displays":
		discoverDisplays(targets, out, &errs)
	case "launch":
		launch(targets, app, displayID, out, &errs)
	case "paint":
		heads := []msg{}
		for _, target := range targets {
			heads = append(heads, target.draw(nil, producer, &errs))
		}
		out["heads"] = heads
		if len(heads) == 0 && len(errs) == 0 {
			errs.add("no connected DRM connector with a usable mode and CRTC")
		}
	}
	if detailed {
		nodeInfo := msg{}
		for _, n := range nodes {
			nodeInfo[n.name] = n.describe()
			if card := cards[n.dev]; card != nil && cardInfo[n.name] != nil {
				if fdinfo := value(fmt.Sprintf("/proc/self/fdinfo/%d", card.fd)); fdinfo != "" {
					cardInfo[n.name]["fdinfo"] = fdinfo
				}
			}
		}
		drm["nodes"], drm["cards"], drm["probedOutputs"] = nodeInfo, cardInfo, probed
		after := screens()
		drm["afterProbe"] = after
		outputs := msg{}
		for name, size := range after {
			outputs[name] = size
		}
		for name, size := range probed {
			outputs[name] = size
		}
		out["outputs"], out["drm"] = outputs, drm
	}
	if op != "status" && out["launched"] != true && len(errs) != 0 {
		out["ok"], out["error"] = false, strings.Join(errs, "; ")
	}
	out["errors"] = errs
}
