// project-dns runs once per project network namespace. Its loopback-only
// listener sees one workload's namespace, including any network_mode sharers.
package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"time"
)

type resolver struct {
	// An empty address list marks a name owned by a disjoint project network.
	mu       sync.RWMutex
	records  map[string][]netip.Addr
	upstream string
}

// The first and only question begins immediately after the header, so there
// is no earlier domain name for a compression pointer to refer to.
func question(q []byte) (name string, end int, ok bool) {
	if len(q) < 12 || q[2]&0xf8 != 0 || binary.BigEndian.Uint16(q[4:6]) != 1 {
		return "", 0, false
	}
	var labels []string
	for pos := 12; pos < len(q) && pos-12 < 255; {
		n := int(q[pos])
		pos++
		if n == 0 {
			return strings.Join(labels, "."), pos + 4, pos+4 <= len(q)
		}
		if n > 63 || pos+n > len(q) {
			break
		}
		for _, b := range q[pos : pos+n] {
			if !(b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' || b == '_' || b == '-') {
				return "", 0, false
			}
		}
		labels = append(labels, strings.ToLower(string(q[pos:pos+n])))
		pos += n
	}
	return "", 0, false
}

func (s *resolver) answer(q []byte, transport string) []byte {
	if len(q) < 12 || q[2]&0x80 != 0 {
		return nil
	}
	name, end, ok := question(q)
	if !ok {
		return []byte{q[0], q[1], 0x80, 1, 0, 0, 0, 0, 0, 0, 0, 0} // FORMERR
	}
	a := append([]byte(nil), q[:end]...)
	a[2] = 0x84 | (q[2] & 1) // QR, AA and original RD.
	a[3] = 0
	if s.upstream != "" {
		a[3] = 0x80 // RA
	}
	clear(a[6:12])
	s.mu.RLock()
	ips, local := s.records[name]
	s.mu.RUnlock()
	if !local && s.upstream != "" && strings.Contains(name, ".") {
		reply, err := s.forward(q, transport)
		if err == nil {
			return reply
		}
		a[2] &^= 4
		a[3] |= 2 // SERVFAIL
		return a
	}
	if len(ips) == 0 {
		a[3] |= 3 // NXDOMAIN
		return a
	}
	if binary.BigEndian.Uint16(q[end-2:end]) != 1 || binary.BigEndian.Uint16(q[end-4:end-2]) != 1 {
		return a // NODATA (including AAAA for local IPv4 names).
	}
	for i, ip := range ips {
		if len(a)+16 > 65535 || transport == "udp" && len(a)+16 > 512 {
			a[2] |= 2 // TC: retry over TCP.
			break
		}
		// Pointer to the original question name, A, IN, one-second TTL, four bytes of RDATA.
		a = append(a, 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4)
		addr := ip.As4()
		a = append(a, addr[:]...)
		binary.BigEndian.PutUint16(a[6:8], uint16(i+1))
	}
	return a
}

func readFrame(c net.Conn) ([]byte, error) {
	var size [2]byte
	if _, err := io.ReadFull(c, size[:]); err != nil {
		return nil, err
	}
	msg := make([]byte, binary.BigEndian.Uint16(size[:]))
	_, err := io.ReadFull(c, msg)
	return msg, err
}

func writeFrame(c net.Conn, msg []byte) error {
	data := binary.BigEndian.AppendUint16(nil, uint16(len(msg)))
	_, err := c.Write(append(data, msg...))
	return err
}

func (s *resolver) forward(q []byte, transport string) ([]byte, error) {
	c, err := net.DialTimeout(transport+"4", s.upstream, 2*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(2 * time.Second))
	var reply []byte
	if transport == "tcp" {
		if err := writeFrame(c, q); err != nil {
			return nil, err
		}
		reply, err = readFrame(c)
	} else {
		if _, err := c.Write(q); err != nil {
			return nil, err
		}
		reply = make([]byte, 65535)
		var n int
		n, err = c.Read(reply)
		reply = reply[:n]
	}
	if err != nil {
		return nil, err
	}
	if len(reply) < 12 || reply[2]&0x80 == 0 || reply[0] != q[0] || reply[1] != q[1] {
		return nil, errors.New("invalid DNS upstream response")
	}
	return reply, nil
}

func (s *resolver) serveTCP(c net.Conn) {
	defer c.Close()
	for {
		c.SetDeadline(time.Now().Add(10 * time.Second))
		q, err := readFrame(c)
		if err != nil {
			return
		}
		a := s.answer(q, "tcp")
		if len(a) == 0 || writeFrame(c, a) != nil {
			return
		}
	}
}

func (s *resolver) serveUDP(c *net.UDPConn) error {
	slots := make(chan struct{}, 64)
	buf := make([]byte, 65535)
	for {
		n, addr, err := c.ReadFromUDPAddrPort(buf)
		if err != nil {
			return err
		}
		select {
		case slots <- struct{}{}:
			q := append([]byte(nil), buf[:n]...)
			go func(source netip.AddrPort) {
				defer func() { <-slots }()
				if a := s.answer(q, "udp"); len(a) > 0 {
					c.WriteToUDPAddrPort(a, source)
				}
			}(addr)
		default:
			// An overloaded UDP resolver drops new datagrams; clients retry.
		}
	}
}

func run(args []string) error {
	if len(args) != 1 {
		return errors.New("expected an IPv4 upstream, empty for an isolated namespace, or --update")
	}
	if args[0] == "--update" {
		return sendRecords(controlPath, os.Stdin)
	}
	var s resolver
	if err := s.replaceRecords(os.Stdin); err != nil {
		return err
	}
	if args[0] != "" {
		ip, err := netip.ParseAddr(args[0])
		if err != nil || !ip.Is4() || ip.IsLoopback() {
			return errors.New("invalid DNS upstream")
		}
		s.upstream = net.JoinHostPort(ip.String(), "53")
	}
	const listen = "127.0.0.11:53"
	udp, err := net.ListenUDP("udp4", net.UDPAddrFromAddrPort(netip.MustParseAddrPort(listen)))
	if err != nil {
		return err
	}
	defer udp.Close()
	tcp, err := net.Listen("tcp4", listen)
	if err != nil {
		return err
	}
	defer tcp.Close()
	control, err := net.Listen("unix", controlPath)
	if err != nil {
		return err
	}
	defer control.Close()
	if err := os.Chmod(controlPath, 0600); err != nil {
		return err
	}
	go s.serveControl(control)
	fmt.Println("project-dns ready")
	go func() {
		if err := s.serveUDP(udp); err != nil {
			log.Fatal(err)
		}
	}()
	slots := make(chan struct{}, 64)
	for {
		c, err := tcp.Accept()
		if err != nil {
			return err
		}
		select {
		case slots <- struct{}{}:
			go func() {
				defer func() { <-slots }()
				s.serveTCP(c)
			}()
		default:
			c.Close()
		}
	}
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		log.Fatal(err)
	}
}
