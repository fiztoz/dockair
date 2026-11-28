//go:build linux

package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// The init-side view covers the entire VM, including its kernel and file caches.
// The pinned kernel has no PSI, so report direct reclaim, swap and OOM counters.
type memoryReport struct {
	totalKiB, availableKiB, pressure, balloonKiB uint64
}

func memoryReading() (memoryReport, error) {
	meminfo, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return memoryReport{}, err
	}
	var total, available uint64
	for _, line := range strings.Split(string(meminfo), "\n") {
		f := strings.Fields(line)
		if len(f) != 3 || f[2] != "kB" || (f[0] != "MemTotal:" && f[0] != "MemAvailable:") {
			continue
		}
		v, err := strconv.ParseUint(f[1], 10, 64)
		if err != nil {
			return memoryReport{}, err
		}
		if f[0] == "MemTotal:" {
			total = v
		} else {
			available = v
		}
	}
	if total == 0 || available > total {
		return memoryReport{}, fmt.Errorf("invalid guest memory totals")
	}
	vmstat, err := os.ReadFile("/proc/vmstat")
	if err != nil {
		return memoryReport{}, err
	}
	var pressure uint64
	var balloonKiB uint64
	var direct, oom, balloon bool
	for _, line := range strings.Split(string(vmstat), "\n") {
		f := strings.Fields(line)
		if len(f) != 2 {
			continue
		}
		switch f[0] {
		case "pgscan_direct":
			direct = true
		case "oom_kill":
			oom = true
		case "nr_balloon_pages":
			balloon = true
		case "pswpin", "pswpout":
		default:
			continue
		}
		v, err := strconv.ParseUint(f[1], 10, 64)
		if err != nil {
			return memoryReport{}, err
		}
		if f[0] == "nr_balloon_pages" {
			balloonKiB = v * uint64(os.Getpagesize()/1024)
		} else {
			pressure += v
		}
	}
	if !direct || !oom || !balloon {
		return memoryReport{}, fmt.Errorf("guest memory pressure counters unavailable")
	}
	return memoryReport{total, available, pressure, balloonKiB}, nil
}

func listenMemory() error {
	var fd int
	var err error
	for attempt := 0; attempt < 100; attempt++ {
		fd, err = unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if err = unix.Bind(fd, &unix.SockaddrVM{CID: unix.VMADDR_CID_ANY, Port: 4041}); err != nil {
		return err
	}
	if err = unix.Listen(fd, 2); err != nil {
		return err
	}
	for {
		conn, addr, err := unix.Accept4(fd, unix.SOCK_NONBLOCK|unix.SOCK_CLOEXEC)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		if peer, ok := addr.(*unix.SockaddrVM); ok && peer.CID == unix.VMADDR_CID_HOST {
			report, err := memoryReading()
			if err == nil {
				// One bounded nonblocking write. A short or missing response expires the host lease.
				_, _ = unix.Write(conn, []byte(fmt.Sprintf("DA2 %d %d %d %d\n", report.totalKiB, report.availableKiB, report.pressure, report.balloonKiB)))
			}
		}
		unix.Close(conn)
	}
}
