//go:build linux

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

var blockModule string

// Only read kernel metadata. The /dev paths are labels for the host, and
// don't need to exist in this initramfs.
func storage(out msg) {
	errs := issues{}
	blocks := []msg{}
	out["virtioBlk"] = blockModule
	partitions, err := os.ReadFile("/proc/partitions")
	if err != nil {
		errs.add("%v", err)
	}
	out["procPartitions"] = string(partitions)
	entries, err := os.ReadDir("/sys/class/block")
	if err != nil {
		errs.add("%v", err)
	}
	for _, entry := range entries {
		root := "/sys/class/block/" + entry.Name()
		sysfs, err := filepath.EvalSymlinks(root)
		if err != nil {
			errs.add("%s: %v", root, err)
			sysfs = root
		}
		event := map[string]string{}
		data, err := os.ReadFile(root + "/uevent")
		if err != nil {
			errs.add("%v", err)
		}
		for _, line := range strings.Split(string(data), "\n") {
			if key, val, ok := strings.Cut(line, "="); ok {
				event[key] = val
			}
		}
		name := event["DEVNAME"]
		if name == "" {
			name = entry.Name()
		}
		block := msg{"name": name, "path": "/dev/" + name, "sysfs": sysfs,
			"partName": event["PARTNAME"], "uevent": event}
		var major, minor uint32
		dev := value(root + "/dev")
		if dev == "" {
			dev = event["MAJOR"] + ":" + event["MINOR"]
		}
		if _, err := fmt.Sscanf(dev, "%d:%d", &major, &minor); err != nil {
			errs.add("%s/dev: %v", root, err)
		} else {
			block["major"], block["minor"] = major, minor
		}
		// Linux reports /sys/class/block/*/size in 512-byte sectors.
		sectors, err := strconv.ParseUint(value(root+"/size"), 10, 64)
		if err != nil {
			errs.add("%s/size: %v", root, err)
		} else {
			block["sectors"], block["sizeBytes"] = sectors, sectors*512
		}
		blocks = append(blocks, block)
	}
	out["blocks"], out["errors"] = blocks, errs
	if len(errs) != 0 {
		out["ok"], out["error"] = false, strings.Join(errs, "; ")
	}
}
