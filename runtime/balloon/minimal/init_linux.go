// A diagnostic Linux PID 1. The initramfs contains this one static binary.
package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

// Assigned only in the optional working-set instrumented build.
var measureBeforeRelease func([]byte) error
var workingSetReport func(string, map[string]any) error

// Parse Linux files whose lines start with a counter name and an integer.
func counters(path string) (map[string]uint64, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	out := make(map[string]uint64)
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) > 1 {
			if n, err := strconv.ParseUint(f[1], 10, 64); err == nil {
				out[strings.TrimSuffix(f[0], ":")] = n
			}
		}
	}
	return out, nil
}

func report(phase string) (map[string]any, error) {
	mem, err := counters("/proc/meminfo")
	if err != nil {
		return nil, err
	}
	vm, err := counters("/proc/vmstat")
	if err != nil {
		return nil, err
	}
	status, err := counters("/proc/self/status")
	if err != nil {
		return nil, err
	}
	for _, key := range []string{"nr_balloon_pages", "pgscan_direct", "oom_kill"} {
		if _, ok := vm[key]; !ok {
			return nil, fmt.Errorf("required vmstat counter missing: %s", key)
		}
	}
	page := uint64(os.Getpagesize())
	return map[string]any{
		"phase": phase, "guestPageSize": page, "guestPID1RSSKiB": status["VmRSS"],
		"guestOOMKills": vm["oom_kill"], "guestBalloonKiB": vm["nr_balloon_pages"] * page / 1024,
		"guestDirectReclaim": vm["pgscan_direct"], "guestTotalKiB": mem["MemTotal"],
		"guestAvailableKiB": mem["MemAvailable"], "guestFreeKiB": mem["MemFree"],
		"guestUnreclaimableSlabKiB": mem["SUnreclaim"], "guestReclaimableSlabKiB": mem["SReclaimable"],
		"guestCachedKiB": mem["Cached"], "guestAnonKiB": mem["AnonPages"], "guestPageTablesKiB": mem["PageTables"],
		"guestKernelStackKiB": mem["KernelStack"],
	}, nil
}

// Fill and verify every word, including words on different host pages. Fresh
// anonymous zero pages or repeated byte patterns can understate the host charge.
func visit(data []byte, check bool) error {
	x := uint64(0xacf2e8d913facb27)
	for pos := 0; pos < len(data); pos += 8 {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		if !check {
			binary.LittleEndian.PutUint64(data[pos:pos+8], x)
		} else if binary.LittleEndian.Uint64(data[pos:pos+8]) != x {
			return fmt.Errorf("memory mismatch at %d", pos)
		}
	}
	return nil
}

func processCount() (int, error) {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return 0, err
	}
	count := 0
	for _, entry := range entries {
		if _, err := strconv.Atoi(entry.Name()); err == nil {
			if _, err := os.Readlink("/proc/" + entry.Name() + "/exe"); err == nil {
				count++
			}
		}
	}
	return count, nil
}

func run() error {
	runtime.GOMAXPROCS(1)
	if os.Getpid() != 1 {
		return fmt.Errorf("this executable must be Linux PID 1")
	}
	for _, fs := range []struct{ kind, path string }{{"proc", "/proc"}, {"devtmpfs", "/dev"}} {
		if err := syscall.Mount(fs.kind, fs.path, fs.kind, 0, ""); err != nil && err != syscall.EBUSY {
			return err
		}
	}
	port, err := os.OpenFile("/dev/hvc0", os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer port.Close()
	// Do not echo the host's commands into the JSON response channel.
	var tty syscall.Termios
	if _, _, err := syscall.Syscall(syscall.SYS_IOCTL, port.Fd(), syscall.TCGETS, uintptr(unsafe.Pointer(&tty))); err != 0 {
		return err
	}
	tty.Lflag &^= syscall.ECHO
	if _, _, err := syscall.Syscall(syscall.SYS_IOCTL, port.Fd(), syscall.TCSETS, uintptr(unsafe.Pointer(&tty))); err != 0 {
		return err
	}
	write := json.NewEncoder(port)
	ready, err := report("ready")
	if err != nil {
		return err
	}
	count, err := processCount()
	if err != nil || count != 1 {
		return fmt.Errorf("expected a single userspace process, counted %d: %v", count, err)
	}
	ready["guestUserspaceProcesses"] = count
	ready["guestPID"] = os.Getpid()
	if err := write.Encode(ready); err != nil {
		return err
	}
	var held []byte
	input := bufio.NewScanner(port)
	for input.Scan() {
		fields := strings.Fields(input.Text())
		if len(fields) == 0 {
			continue
		}
		phase := fields[0]
		var burstMiB int
		switch phase {
		case "sample":
			if len(fields) != 2 {
				return fmt.Errorf("sample requires phase name")
			}
			phase = fields[1]
		case "hold", "burst":
			if len(fields) != 2 || held != nil {
				return fmt.Errorf("%s requires a size and a fresh allocation", phase)
			}
			burstMiB, err = strconv.Atoi(fields[1])
			if err != nil || burstMiB < 1 || burstMiB > 256 {
				return fmt.Errorf("invalid allocation size")
			}
			held, err = syscall.Mmap(-1, 0, burstMiB<<20, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_PRIVATE|syscall.MAP_ANON)
			if err != nil {
				return err
			}
			if err := visit(held, false); err != nil {
				return err
			}
			if err := visit(held, true); err != nil {
				return err
			}
			if phase == "hold" {
				break
			}
			fallthrough
		case "release":
			if held == nil || (phase == "release" && len(fields) != 1) {
				return fmt.Errorf("no matching held allocation")
			}
			if measureBeforeRelease != nil && phase == "release" {
				if err := measureBeforeRelease(held); err != nil {
					return err
				}
			}
			if err := syscall.Munmap(held); err != nil {
				return err
			}
			held = nil
		default:
			return fmt.Errorf("unrecognized command %q", phase)
		}
		row, err := report(phase)
		if err != nil {
			return err
		}
		if burstMiB != 0 {
			row["burstMiB"] = burstMiB
		}
		if phase == "hold" || phase == "burst" || phase == "release" {
			row["verified"] = true
		}
		if workingSetReport != nil {
			if err := workingSetReport(phase, row); err != nil {
				return err
			}
		}
		if err := write.Encode(row); err != nil {
			return err
		}
	}
	return input.Err()
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "minimal guest: %v\n", err)
	}
	os.Exit(1)
}
