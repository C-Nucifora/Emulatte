//go:build linux

package main

import (
	"os"
	"strings"
)

// The lines that init writes on an Emulatte image, and one that only quotes a
// milestone. The engine passes on the four and not the quote.
func milestones(out msg) {
	const name = "emulatte-milestone: "
	for _, line := range []string{
		name + "start", name + "data", "quoted: [    1.0] " + name + "boot", name + "unlock", name + "boot",
	} {
		// Like init, with a file of its own for each line and at its level.
		// The kernel limits how much one open file may log, and holds a line
		// without its end back until the next one.
		must(os.WriteFile("/dev/kmsg", []byte("<6>"+line+"\n"), 0))
	}
	// The console prints what is below the first number.
	level, err := os.ReadFile("/proc/sys/kernel/printk")
	must(err)
	out["consoleLevel"] = strings.Fields(string(level))[0]
}
