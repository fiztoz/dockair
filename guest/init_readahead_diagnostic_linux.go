//go:build linux && dockair_startup_detail

package main

import (
	"fmt"
	"os"
)

// Linux passes unrecognized, non-dotted NAME=value kernel arguments to PID 1.
// The diagnostic control leaves the kernel setting untouched.
func init() {
	const key = "DOCKAIR_DIAGNOSTIC_INIT_READAHEAD_KIB"
	value, selected := os.LookupEnv(key)
	if !selected || os.Getpid() != 1 {
		return
	}
	if value != "16" {
		fmt.Fprintln(os.Stderr, "dockair diagnostic: expected 16 KiB init-disk read-ahead")
		os.Exit(1)
	}
	if err := os.Unsetenv(key); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := setInitDiskReadahead("dockair diagnostic"); err != nil {
		fmt.Fprintln(os.Stderr, "dockair diagnostic init-disk read-ahead:", err)
		os.Exit(1)
	}
}
