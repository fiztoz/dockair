package main

import (
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func newTestMirror(t *testing.T) (string, *os.File, *mirror) {
	t.Helper()
	root := t.TempDir()
	f, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	m := new(mirror)
	if err := m.begin(f); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { m.dir.Close() })
	return filepath.Join(root, mirrorName), f, m
}

func TestReconnectClearsDeepestSupportedDirectory(t *testing.T) {
	directory, root, m := newTestMirror(t)
	var deepest string
	for depth := 0; depth < 64; depth++ {
		deepest = filepath.Join(deepest, "d")
		if err := m.apply(request{Op: "mkdir", Path: deepest}); err != nil {
			t.Fatal(err)
		}
	}
	if err := m.apply(request{Op: "mkdir", Path: deepest + "/extra"}); err == nil {
		t.Fatal("accepted a 65-component path")
	}
	// A workload can write inside the mirror independently. Stop before changing
	// such an entry if it exceeds the traversal bound, including on subtree removal.
	extra := filepath.Join(directory, deepest, "extra")
	if err := os.WriteFile(extra, []byte("guest"), 0644); err != nil {
		t.Fatal(err)
	}
	for _, reset := range []func() error{
		func() error { return m.begin(root) },
		func() error { return m.apply(request{Op: "remove", Path: deepest}) },
	} {
		if err := reset(); err == nil || !strings.Contains(err.Error(), "too deep") {
			t.Fatalf("expected traversal depth error, got %v", err)
		}
	}
	if err := os.Remove(extra); err != nil {
		t.Fatal(err)
	}
	if err := m.begin(root); err != nil {
		t.Fatal("reconnect with legal 64-component directory:", err)
	}
	if entries, err := os.ReadDir(directory); err != nil || len(entries) != 0 {
		t.Fatal("reconnect did not clear the mirror", entries, err)
	}
}

func TestMirrorOperationsStayInsideWorkload(t *testing.T) {
	mir, root, m := newTestMirror(t)
	outside := filepath.Join(t.TempDir(), "host-source")
	if err := os.WriteFile(outside, []byte("source"), 0644); err != nil {
		t.Fatal(err)
	}
	act := func(r request) {
		t.Helper()
		if err := m.apply(r); err != nil {
			t.Fatal(err)
		}
	}
	act(request{Op: "mkdir", Path: "sub"})
	act(request{Op: "put", Path: "sub/file.tmp", Data: []byte("hello")})
	act(request{Op: "rename", Path: "sub/file.tmp", To: "sub/file"})
	act(request{Op: "put", Path: "sub/file", Data: []byte("replacement")})
	content, err := os.ReadFile(filepath.Join(mir, "sub/file"))
	if err != nil || string(content) != "replacement" {
		t.Fatalf("content %q: %v", content, err)
	}
	if err := os.Symlink(filepath.Dir(outside), filepath.Join(mir, "link")); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"link/host-source", "link", "../bad", "/tmp/bad", "sub//bad", "sub/./bad"} {
		if err := m.apply(request{Op: "put", Path: name, Data: []byte("bad")}); err == nil {
			t.Fatal("accepted", name)
		}
	}
	if err := os.Link(outside, filepath.Join(mir, "hardlink")); err != nil {
		t.Fatal(err)
	}
	act(request{Op: "put", Path: "hardlink", Data: []byte("mirror")})
	act(request{Op: "remove", Path: "sub"})
	if _, err := os.Stat(filepath.Join(mir, "sub")); !os.IsNotExist(err) {
		t.Fatal("subtree survived removal")
	}
	if err := m.begin(root); err != nil {
		t.Fatal(err)
	}
	if names, err := os.ReadDir(mir); err != nil || len(names) != 0 {
		t.Fatal("reset failed", names, err)
	}
	if content, err := os.ReadFile(outside); err != nil || string(content) != "source" {
		t.Fatal("source changed")
	}
}

func TestMirrorOwnershipAndBounds(t *testing.T) {
	dir, root, m := newTestMirror(t)
	if err := new(mirror).begin(root); err == nil {
		t.Fatal("took over an existing directory")
	}
	if err := os.Rename(dir, dir+"-old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(dir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := m.begin(root); err == nil {
		t.Fatal("accepted replacement mirror")
	}
	if err := m.apply(request{Op: "put", Path: "big", Data: make([]byte, maxFile+1)}); err == nil {
		t.Fatal("accepted oversized file")
	}
}

func TestReceiverFramesAndReconnect(t *testing.T) {
	root := t.TempDir()
	m := new(mirror)
	defer func() {
		if m.dir != nil {
			m.dir.Close()
		}
	}()
	for i := 0; i < 2; i++ {
		host, guest := net.Pipe()
		done := make(chan struct{})
		go func() {
			defer close(done)
			defer guest.Close()
			serve(guest, m, func(id string) (*os.File, error) { return os.Open(root) })
		}()
		send := func(r request, wantOK bool) {
			t.Helper()
			body, err := json.Marshal(r)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := host.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(body))), body...)); err != nil {
				t.Fatal(err)
			}
			var size uint32
			if err := binary.Read(host, binary.BigEndian, &size); err != nil {
				t.Fatal(err)
			}
			resp := make([]byte, size)
			if _, err := io.ReadFull(host, resp); err != nil {
				t.Fatal(err)
			}
			var reply struct{ OK bool }
			if err := json.Unmarshal(resp, &reply); err != nil || reply.OK != wantOK {
				t.Fatalf("bad reply %s", resp)
			}
		}
		send(request{Op: "begin", Container: "web"}, true)
		send(request{Op: "put", Path: "hello", Data: []byte("world")}, true)
		send(request{Op: "remove", Path: "../forbidden"}, false)
		host.Close()
		<-done
	}
}
