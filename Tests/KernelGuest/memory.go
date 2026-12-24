//go:build linux

package main

import (
	"encoding/binary"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

const pageSize = 4096

// takePages returns zeroed memory that stays unused until it is touched.
func takePages(size int) []byte {
	pages, err := syscall.Mmap(-1, 0, size, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_PRIVATE|syscall.MAP_ANON)
	must(err)
	return pages
}

// markPages gives the first and last word of every page a value of its own.
func markPages(pages []byte, seed uint64) {
	for at := 0; at < len(pages); at += pageSize {
		binary.LittleEndian.PutUint64(pages[at:], seed^uint64(at))
		binary.LittleEndian.PutUint64(pages[at+pageSize-8:], ^seed^uint64(at))
	}
}

// wrongPages counts the pages that lost what markPages wrote.
func wrongPages(pages []byte, seed uint64) (wrong uint64) {
	for at := 0; at < len(pages); at += pageSize {
		if binary.LittleEndian.Uint64(pages[at:]) != seed^uint64(at) ||
			binary.LittleEndian.Uint64(pages[at+pageSize-8:]) != ^seed^uint64(at) {
			wrong++
		}
	}
	return
}

// dirtyPages counts the pages of new memory that are not zero.
func dirtyPages(pages []byte) (dirty uint64) {
	for at := 0; at < len(pages); at += pageSize {
		if binary.LittleEndian.Uint64(pages[at:]) != 0 || binary.LittleEndian.Uint64(pages[at+pageSize/2:]) != 0 {
			dirty++
		}
	}
	return
}

var heldPages []byte
var churnStop atomic.Bool
var churnRounds, churnWrong, churnDirty atomic.Uint64

// churn keeps one buffer and takes, checks and frees others of changing size.
// Memory that the engine took back while Linux still used it shows up as wrong
// or dirty pages.
func churn(id uint64, keep, most int) {
	kept := takePages(keep)
	markPages(kept, id)
	for round := uint64(1); !churnStop.Load(); round++ {
		size := (int(round*7919%16) + 1) * most / 16 &^ (pageSize - 1)
		pages := takePages(size)
		churnDirty.Add(dirtyPages(pages))
		markPages(pages, id<<32|round)
		churnWrong.Add(wrongPages(pages, id<<32|round))
		must(syscall.Munmap(pages))
		churnWrong.Add(wrongPages(kept, id))
		churnRounds.Add(1)
		// Linux reports memory about two seconds after it became free.
		if round%8 == 0 {
			time.Sleep(time.Duration(round%5) * 700 * time.Millisecond)
		}
	}
	must(syscall.Munmap(kept))
}

func memory(req msg, out msg) {
	mib, _ := req["mib"].(float64)
	switch req["do"] {
	case "take":
		if heldPages != nil || mib <= 0 {
			out["ok"], out["error"] = false, "take needs a size, once"
			return
		}
		start := time.Now()
		heldPages = takePages(int(mib) << 20)
		markPages(heldPages, 42)
		out["milliseconds"] = time.Since(start).Milliseconds()
	case "free":
		out["wrongPages"] = wrongPages(heldPages, 42)
		if heldPages != nil {
			must(syscall.Munmap(heldPages))
			heldPages = nil
		}
	case "churn":
		churnStop.Store(false)
		for id := uint64(1); id <= 3; id++ {
			go churn(id, 64<<20, int(mib)<<20)
		}
	case "still":
		churnStop.Store(true)
	case nil:
	default:
		out["ok"], out["error"] = false, "do must be take, free, churn or still"
		return
	}
	for _, line := range strings.Split(value("/proc/meminfo"), "\n") {
		if rest, ok := strings.CutPrefix(line, "MemFree:"); ok {
			out["memFree"] = strings.TrimSpace(rest)
		}
	}
	out["module"] = balloonModule
	out["rounds"], out["churnWrong"], out["churnDirty"] = churnRounds.Load(), churnWrong.Load(), churnDirty.Load()
}
