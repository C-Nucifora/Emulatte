//go:build linux

package main

import "testing"

func TestScanoutPaletteAndIDs(t *testing.T) {
	colors := map[uint32]bool{}
	ids := map[int]bool{}
	for port := range 16 {
		color := headColor(port)
		if colors[color] || color > 0xffffff {
			t.Fatalf("port %d has duplicate or invalid RGB %#x", port, color)
		}
		colors[color] = true
		d := displayOutput{route: route{index: port}}
		if ids[d.id()] || (port == 0 && d.id() != 0) || (port != 0 && d.id() == port) {
			t.Fatalf("unexpected logical ID %d for port %d", d.id(), port)
		}
		ids[d.id()] = true
	}
	if headColor(0) != 0xff0000 || headColor(1) != 0x00ff00 || headColor(2) != 0x0000ff {
		t.Fatal("the first three scanouts must be red, green and blue")
	}
}

func TestPaintProducers(t *testing.T) {
	rgb := [3]byte{0x12, 0x34, 0x56}
	for _, tc := range []struct {
		req  msg
		want [4]byte
	}{
		{msg{}, [4]byte{0x56, 0x34, 0x12, 0xff}},
		{msg{"producer": "linux"}, [4]byte{0x56, 0x34, 0x12, 0xff}},
		{msg{"producer": "android2d"}, [4]byte{0x12, 0x34, 0x56, 0xff}},
	} {
		p, ok := paintProducer(tc.req)
		if !ok {
			t.Fatalf("rejected %v", tc.req)
		}
		d := dumbRequest{width: 2, height: 2, pitch: 12}
		var rows [6][4]byte
		var pixels [24]byte
		raw := paintRows(pixels[:], d, p.pixel(rgb))
		for i := range rows {
			rows[i] = [4]byte(pixels[4*i:])
		}
		if raw != tc.want || rows != [6][4]byte{tc.want, tc.want, {}, tc.want, tc.want, {}} {
			t.Errorf("%v read back %v, rows %v, want %v with untouched padding", tc.req, raw, rows, tc.want)
		}
	}
	for _, bad := range []any{nil, false, "", "android", "LINUX"} {
		if _, ok := paintProducer(msg{"producer": bad}); ok {
			t.Errorf("accepted invalid producer %v", bad)
		}
	}
}

func TestModeSelectionAndReadback(t *testing.T) {
	invalid := modeInfo{kind: preferredMode, width: 720}
	fallback := modeInfo{width: 640, height: 480}
	want := modeInfo{kind: preferredMode, width: 720, height: 1280}
	if chooseMode([]modeInfo{invalid, fallback, want}) != want ||
		chooseMode([]modeInfo{invalid, fallback}) != fallback || chooseMode([]modeInfo{invalid}) != (modeInfo{}) {
		t.Fatal("expected the first usable preferred mode or the first usable fallback")
	}
	active := crtcRequest{fb: 7, modeValid: 1, mode: want}
	if !active.matches(7, want) || active.matches(8, want) || active.matches(7, fallback) {
		t.Fatal("unexpected framebuffer or mode verification result")
	}
	active.x = 1
	if active.matches(7, want) {
		t.Fatal("accepted a nonzero origin")
	}
	active.x, active.modeValid = 0, 0
	if active.matches(7, want) {
		t.Fatal("accepted an invalid CRTC mode")
	}
}

func TestDisplayHotplug(t *testing.T) {
	card := &kmsCard{active: map[uint32]*framebuffer{}}
	d := displayOutput{card: card, connector: 41, route: route{index: 2, crtc: 19},
		mode: modeInfo{width: 800, height: 600}}
	if !d.changed() || d.id() != 15 {
		t.Fatal("new scanout 2 should paint logical display 15")
	}
	app := &fixtureApp{Package: "test", Activity: "Display"}
	b := &framebuffer{connector: d.connector, displayID: d.id(), mode: d.mode, app: app}
	card.active[19] = b
	if !d.changed() {
		t.Fatal("an unverified framebuffer should be retried")
	}
	b.verified = true
	if d.changed() {
		t.Fatal("unchanged scanout should keep its framebuffer")
	}
	d.mode.width = 1024
	if !d.changed() || d.current() == nil || d.current().app != app {
		t.Fatal("a resize should repaint and keep the app")
	}
	d.mode, d.connector = b.mode, 42
	if !d.changed() || d.current() != nil {
		t.Fatal("a replacement connector should repaint without inheriting the app")
	}
}

func TestSparseScanoutRouting(t *testing.T) {
	crtcs := []uint32{117, 39, 63, 24}
	used := map[uint32]bool{117: true}
	encoder := encoderRequest{id: 9, crtc: 24, possibleCRTCs: 0b1101}
	var first route
	if got := first.consider(encoder, 9, crtcs, used); got != (route{index: 3, crtc: 24, encoder: 9}) {
		t.Fatalf("lost existing scanout 3 after unplugging port 1: %+v", got)
	}
	used[24] = true
	if got := first.consider(encoder, 9, crtcs, used); got != (route{index: 2, crtc: 63, encoder: 9}) {
		t.Fatalf("expected free, compatible scanout 2: %+v", got)
	}
	used[63] = true
	if got := first.consider(encoder, 9, crtcs, used); got.crtc != 0 {
		t.Fatalf("reused an occupied or unsupported scanout: %+v", got)
	}
}

func TestConfirmedDisconnect(t *testing.T) {
	states := connections{1: connected, 2: disconnected, 3: 0, 4: 3}
	if states.removed(1) || states.removed(3) || states.removed(4) || connections(nil).removed(1) {
		t.Fatal("a connected, unknown or unprobed connector must keep its framebuffer")
	}
	if !states.removed(2) || !states.removed(5) {
		t.Fatal("a disconnected or missing connector should release its framebuffer")
	}
}
