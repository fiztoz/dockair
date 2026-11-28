//go:build linux && dockair_track_working_set

package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"slices"
	"unsafe"
)

// Linux 6.18.56 balloon_page_insert() marks the returned page PageOffline.
// kpageflags exposes that state without reserving it exclusively for balloons.
const (
	kpfNoPage  = uint64(1) << 20
	kpfOffline = uint64(1) << 23
)

type offlineCount struct {
	Tracked int `json:"trackedOfflinePages"`
	Global  int `json:"globalOfflinePages"`
	Pages   int `json:"trackedPages"`
}

// The contents of tracked stay private to PID 1. The protocol returns counts.
var tracked []uint64
var whileHeld offlineCount

func init() {
	measureBeforeRelease = saveAllocationFrames
	workingSetReport = addOfflineCount
}

func saveAllocationFrames(mapping []byte) error {
	page := os.Getpagesize()
	if len(mapping) == 0 || len(mapping)%page != 0 {
		return fmt.Errorf("allocation must contain whole pages")
	}
	pm, err := os.Open("/proc/self/pagemap")
	if err != nil {
		return err
	}
	defer pm.Close()
	count := len(mapping) / page
	raw := make([]byte, count*8)
	base := uintptr(unsafe.Pointer(&mapping[0]))
	if base%uintptr(page) != 0 {
		return fmt.Errorf("allocation is not page-aligned")
	}
	offset := int64(base/uintptr(page)) * 8
	if _, err = pm.ReadAt(raw, offset); err != nil {
		return err
	}
	tracked = make([]uint64, count)
	for i := range tracked {
		entry := binary.LittleEndian.Uint64(raw[i*8:])
		frame := entry & ((1 << 55) - 1)
		if entry&(1<<63) == 0 || entry&(1<<62) != 0 || frame == 0 {
			return fmt.Errorf("working-set page absent, swapped or PFN hidden by kernel")
		}
		tracked[i] = frame
	}
	slices.Sort(tracked)
	for i := 1; i < count; i++ {
		if tracked[i-1] == tracked[i] {
			return fmt.Errorf("working set contains shared physical frames")
		}
	}
	whileHeld, err = countOffline()
	if err == nil && whileHeld.Tracked != 0 {
		return fmt.Errorf("a still-mapped working-set page already reported offline")
	}
	return err
}

func countOffline() (offlineCount, error) {
	result := offlineCount{Pages: len(tracked)}
	flags, err := os.Open("/proc/kpageflags")
	if err != nil {
		return result, err
	}
	defer flags.Close()
	buf := make([]byte, 64<<10)
	var pfn uint64
	var next int
	for {
		n, err := flags.Read(buf)
		if n%8 != 0 {
			return result, fmt.Errorf("partial kpageflags entry")
		}
		for offset := 0; offset < n; offset += 8 {
			value := binary.LittleEndian.Uint64(buf[offset:])
			offline := value&kpfOffline != 0
			if offline {
				result.Global++
			}
			if next < len(tracked) && tracked[next] == pfn {
				if value&kpfNoPage != 0 {
					return result, fmt.Errorf("working-set frame is absent from physical memory")
				}
				if offline {
					result.Tracked++
				}
				next++
			}
			pfn++
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return result, err
		}
		if n == 0 {
			return result, io.ErrNoProgress
		}
	}
	if next != len(tracked) {
		return result, fmt.Errorf("kpageflags ended before all working-set frames were accounted for")
	}
	return result, nil
}

func addOfflineCount(phase string, row map[string]any) error {
	switch phase {
	case "release":
		row["workingSetBeforeUnmap"] = whileHeld
	case "tracked-soak", "tracked-restore":
		result, err := countOffline()
		if err != nil {
			return err
		}
		row["workingSet"] = result
	}
	return nil
}
