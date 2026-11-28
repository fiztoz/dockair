package main

import (
	"bytes"
	"encoding/binary"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func query(name string, typ uint16) []byte {
	q := []byte{0x3a, 0xf7, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}
	for _, part := range strings.Split(name, ".") {
		q = append(q, byte(len(part)))
		q = append(q, part...)
	}
	q = append(q, 0)
	q = binary.BigEndian.AppendUint16(q, typ)
	return binary.BigEndian.AppendUint16(q, 1)
}

func TestLocalAnswers(t *testing.T) {
	ip := netip.MustParseAddr("192.168.123.2")
	s := resolver{records: map[string][]netip.Addr{"api": {ip}, "private.example": {}}, upstream: "invalid upstream"}
	a := s.answer(query("Api", 1), "udp")
	if a[3] != 0x80 || binary.BigEndian.Uint16(a[6:8]) != 1 || !bytes.Equal(a[len(a)-4:], ip.AsSlice()) {
		t.Fatalf("A = %x", a)
	}
	for _, tt := range []struct {
		name  string
		typ   uint16
		rcode byte
	}{
		{"api", 28, 0}, {"private.example", 1, 3}, {"missing", 1, 3}, {"unknown.example", 1, 2},
	} {
		a := s.answer(query(tt.name, tt.typ), "tcp")
		if a[3]&15 != tt.rcode || binary.BigEndian.Uint16(a[6:8]) != 0 {
			t.Fatalf("%s type %d = %x", tt.name, tt.typ, a)
		}
	}
}

func TestLiveOwnerUpdatesOnOpenDNSConnection(t *testing.T) {
	// Darwin limits Unix socket path length, so keep the temporary name short.
	dir, err := os.MkdirTemp("", "dns-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	path := filepath.Join(dir, "control")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	s := resolver{}
	go s.serveControl(listener)
	client, server := net.Pipe()
	defer client.Close()
	go s.serveTCP(server)

	check := func(name, want string) {
		t.Helper()
		if err := writeFrame(client, query(name, 1)); err != nil {
			t.Fatal(err)
		}
		a, err := readFrame(client)
		if err != nil {
			t.Fatal(err)
		}
		if want == "" {
			if a[3]&15 != 3 || binary.BigEndian.Uint16(a[6:8]) != 0 {
				t.Fatalf("%s should be absent: %x", name, a)
			}
		} else if a[3]&15 != 0 || binary.BigEndian.Uint16(a[6:8]) != 1 ||
			!bytes.Equal(a[len(a)-4:], netip.MustParseAddr(want).AsSlice()) {
			t.Fatalf("%s should resolve to %s: %x", name, want, a)
		}
	}
	initial := `{"db":["192.168.1.2"]}`
	joined := `{"db":["192.168.1.2"],"api":["192.168.1.3"],"private.example":[]}`
	for _, table := range []string{initial, joined, joined, initial} {
		if err := sendRecords(path, strings.NewReader(table)); err != nil {
			t.Fatal(err)
		}
		if err := s.replaceRecords(strings.NewReader(`{"db":["::1"]}`)); err == nil {
			t.Fatal("accepted a partial invalid update")
		}
		check("db", "192.168.1.2")
		if table == joined {
			check("api", "192.168.1.3")
			check("private.example", "")
		} else {
			check("api", "")
		}
	}
}

func TestTCPLargeAnswerAndUDPTruncation(t *testing.T) {
	ips := make([]netip.Addr, 70)
	for i := range ips {
		ips[i] = netip.AddrFrom4([4]byte{192, 168, 99, byte(i + 2)})
	}
	s := resolver{records: map[string][]netip.Addr{"replicas": ips}}
	q := query("replicas", 1)
	a := s.answer(q, "udp")
	if len(a) > 512 || a[2]&2 == 0 {
		t.Fatalf("UDP truncation %d %x", len(a), a[:12])
	}
	client, server := net.Pipe()
	defer client.Close()
	go s.serveTCP(server)
	for i := 0; i < 2; i++ {
		if err := writeFrame(client, q); err != nil {
			t.Fatal(err)
		}
		a, err := readFrame(client)
		if err != nil {
			t.Fatal(err)
		}
		if len(a) <= 512 || a[2]&2 != 0 || binary.BigEndian.Uint16(a[6:8]) != 70 {
			t.Fatalf("TCP result %d %x", len(a), a[:12])
		}
	}
}

func TestRejectMalformedNames(t *testing.T) {
	q := query("api", 1)
	s := resolver{}
	for _, n := range [][]byte{{0xc0, 12, 0, 1, 0, 1}, {3, 'a', '.', 'b', 0, 0, 1, 0, 1}, {63, 'x'}} {
		a := s.answer(append(append([]byte(nil), q[:12]...), n...), "udp")
		if len(a) != 12 || a[3] != 1 {
			t.Fatalf("response %x", a)
		}
	}
}

func TestExternalForwarding(t *testing.T) {
	external := resolver{records: map[string][]netip.Addr{"outside.example": {netip.MustParseAddr("203.0.113.17")}}}
	q := query("outside.example", 1)
	want := external.answer(q, "tcp")
	t.Run("UDP", func(t *testing.T) {
		server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer server.Close()
		go external.serveUDP(server)
		s := resolver{upstream: server.LocalAddr().String()}
		if got := s.answer(q, "udp"); !bytes.Equal(got, want) {
			t.Fatalf("reply %x, want %x", got, want)
		}
	})
	t.Run("TCP", func(t *testing.T) {
		server, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer server.Close()
		server.SetDeadline(time.Now().Add(3 * time.Second))
		go func() {
			if peer, err := server.Accept(); err == nil {
				external.serveTCP(peer)
			}
		}()
		s := resolver{upstream: server.Addr().String()}
		if got := s.answer(q, "tcp"); !bytes.Equal(got, want) {
			t.Fatalf("reply %x, want %x", got, want)
		}
	})
}
