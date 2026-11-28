//go:build linux && dockair_init_readahead_16 && !dockair_startup_detail

package main

import (
	"fmt"
	"os"
)

func init() {
	if os.Getpid() == 1 {
		// Queue tuning is optional. Apple’s init must still start if the root
		// device layout differs or the kernel does not expose a writable queue.
		if err := setInitDiskReadahead("dockair"); err != nil {
			fmt.Fprintln(os.Stderr, "dockair init-disk read-ahead:", err)
		}
	}
}
