package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

const stockVMExec = "/sbin/vmexec.stock"

func main() {
	if err := run(); err != nil {
		// vminitd reads launch errors on fd 5. Closing fd 3 on exit releases
		// its wait for the PID notification even when no workload was launched.
		fmt.Fprintf(os.NewFile(5, "vmexec-error"), "DockAir bind ownership: %v", err)
		os.Exit(1)
	}
}

func run() error {
	if len(os.Args) == 4 && os.Args[1] == "run" && os.Args[2] == "--bundle-path" {
		bundle := os.Args[3]
		if filepath.Dir(bundle) != "/run/container" || filepath.Clean(bundle) != bundle {
			return errors.New("unexpected OCI bundle location")
		}
		if err := prepareBundle(bundle); err != nil {
			return err
		}
	}
	// Exec, signals, PID/console handshake and workload namespace setup are
	// implemented by the original pinned binary.
	return unix.Exec(stockVMExec, os.Args, os.Environ())
}

func prepareBundle(bundle string) error {
	filename := filepath.Join(bundle, "config.json")
	data, err := os.ReadFile(filename)
	if err != nil {
		return err
	}
	// vminit recursively removes the bundle when the workload exits. A FUSE
	// mount must never live under it: vminit may already have killed the
	// daemon, making any lookup return ENOTCONN and preventing teardown.
	// This separate private tmpfs directory disappears with the workload VM.
	var staging string
	views := make(map[string]string)
	var helpers []*exec.Cmd
	committed := false
	defer func() {
		if !committed {
			for _, view := range views {
				_ = unix.Unmount(view, unix.MNT_DETACH)
			}
			for _, cmd := range helpers {
				_ = cmd.Process.Kill()
			}
			if staging != "" {
				for _, view := range views {
					_ = os.Remove(view)
				}
				_ = os.Remove(staging)
			}
		}
	}()
	fixed, err := ownershipSpec(data, func(source string, readOnly bool) (string, error) {
		mode := "rw"
		if readOnly {
			mode = "ro"
		}
		key := filepath.Base(source) + "-" + mode
		if view := views[key]; view != "" {
			return view, nil
		}
		if staging == "" {
			var err error
			if staging, err = os.MkdirTemp("/run", "dockair-bind-"); err != nil {
				return "", err
			}
		}
		view := filepath.Join(staging, key)
		if err := os.Mkdir(view, 0700); err != nil {
			return "", err
		}
		views[key] = view
		cmd, err := startView(source, view, readOnly)
		if err != nil {
			return "", err
		}
		helpers = append(helpers, cmd)
		return view, nil
	})
	if err != nil || fixed == nil {
		return err
	}
	tmp, err := os.CreateTemp(bundle, ".ownership-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(fixed)
	closeErr := tmp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err := os.Rename(tmp.Name(), filename); err != nil {
		return err
	}
	committed = true
	return nil
}

func startView(source, view string, readOnly bool) (*exec.Cmd, error) {
	info, err := os.Lstat(source)
	if err != nil || !info.IsDir() {
		return nil, fmt.Errorf("invalid share root %q", source)
	}
	args := []string{source, view}
	if readOnly {
		args = append([]string{"--read-only"}, args...)
	}
	cmd := exec.Command("/sbin/dockair-bindfs", args...)
	cmd.SysProcAttr = &unix.SysProcAttr{Setsid: true}
	// Never leave the handshake pipes, terminal or workload stdio open in
	// the long-running filesystem daemon. ExtraFiles replaces inherited
	// descriptors 3, 4 and 5 in the child alone.
	null, err := os.OpenFile("/dev/null", os.O_RDWR, 0)
	if err != nil {
		return nil, err
	}
	defer null.Close()
	cmd.ExtraFiles = []*os.File{null, null, null}
	console, err := os.OpenFile("/dev/console", os.O_WRONLY|unix.O_NOCTTY, 0)
	if err == nil {
		defer console.Close()
		cmd.Stderr = console
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	// A statfs can itself wait for a FUSE response. Killing the helper on an
	// independent timer also releases that syscall if its dispatcher hangs.
	expired := make(chan struct{})
	timeout := time.AfterFunc(10*time.Second, func() {
		close(expired)
		_ = cmd.Process.Kill()
	})
	defer timeout.Stop()
	retry := time.NewTicker(10 * time.Millisecond)
	defer retry.Stop()
	for {
		select {
		case err := <-done:
			return nil, fmt.Errorf("filesystem helper stopped before mounting %s (%v)", source, err)
		case <-expired:
			return nil, fmt.Errorf("timed out mounting ownership view for %s", source)
		case <-retry.C:
			var fs unix.Statfs_t
			if unix.Statfs(view, &fs) == nil && fs.Type == unix.FUSE_SUPER_MAGIC && timeout.Stop() {
				return cmd, nil
			}
		}
	}
}
