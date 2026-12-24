//go:build linux

package main

import "testing"

func TestPageChecksNoticeEveryLoss(t *testing.T) {
	pages := make([]byte, 8*pageSize)
	if dirty := dirtyPages(pages); dirty != 0 {
		t.Fatalf("%d new pages are dirty", dirty)
	}
	markPages(pages, 7)
	if wrong := wrongPages(pages, 7); wrong != 0 {
		t.Fatalf("%d marked pages are wrong", wrong)
	}
	if dirty := dirtyPages(pages); dirty != 8 {
		t.Fatalf("%d of 8 marked pages count as dirty", dirty)
	}
	// A page the engine took back reads as zeros. One with another page's
	// contents, or another buffer's, is as wrong.
	clear(pages[2*pageSize : 3*pageSize])
	copy(pages[4*pageSize:5*pageSize], pages[5*pageSize:6*pageSize])
	pages[7*pageSize-1] ^= 1
	if wrong := wrongPages(pages, 7); wrong != 3 {
		t.Fatalf("noticed %d of 3 wrong pages", wrong)
	}
	if wrong := wrongPages(pages, 8); wrong != 8 {
		t.Fatalf("%d of 8 pages differ under another seed", wrong)
	}
}
