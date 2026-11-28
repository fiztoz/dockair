package main

import (
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"time"
)

// This pathname belongs to the DNS helper's writable root. Applications that
// share its network namespace have separate root filesystems.
const controlPath = "/.dockair-project-dns.sock"
const maxTableBytes = 8 << 20

func readRecords(r io.Reader) (map[string][]netip.Addr, error) {
	decoder := json.NewDecoder(io.LimitReader(r, maxTableBytes+1))
	var records map[string][]netip.Addr
	if err := decoder.Decode(&records); err != nil {
		return nil, err
	}
	if records == nil || decoder.InputOffset() > maxTableBytes {
		return nil, errors.New("invalid or oversized DNS table")
	}
	for _, ips := range records {
		for _, ip := range ips {
			if !ip.Is4() {
				return nil, errors.New("expected an IPv4 address in the DNS table")
			}
		}
	}
	return records, nil
}

func (s *resolver) replaceRecords(r io.Reader) error {
	records, err := readRecords(r)
	if err != nil {
		return err
	}
	s.mu.Lock()
	s.records = records
	s.mu.Unlock()
	return nil
}

func (s *resolver) serveControl(listener net.Listener) {
	for {
		c, err := listener.Accept()
		if err != nil {
			return
		}
		c.SetDeadline(time.Now().Add(10 * time.Second))
		var message string
		if err := s.replaceRecords(c); err != nil {
			message = err.Error()
		}
		json.NewEncoder(c).Encode(message)
		c.Close()
	}
}

func sendRecords(path string, r io.Reader) error {
	records, err := readRecords(r)
	if err != nil {
		return err
	}
	c, err := net.DialTimeout("unix", path, 5*time.Second)
	if err != nil {
		return err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(10 * time.Second))
	if err := json.NewEncoder(c).Encode(records); err != nil {
		return err
	}
	var message string
	if err := json.NewDecoder(c).Decode(&message); err != nil {
		return err
	}
	if message != "" {
		return errors.New(message)
	}
	return nil
}
