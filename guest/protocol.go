package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"time"
)

type request struct {
	Op        string `json:"op"`
	Container string `json:"container,omitempty"`
	Path      string `json:"path,omitempty"`
	To        string `json:"to,omitempty"`
	Data      []byte `json:"data,omitempty"`
}

type channel interface {
	io.Reader
	io.Writer
	SetReadDeadline(time.Time) error
	SetWriteDeadline(time.Time) error
}

const frameTimeout = 30 * time.Second

func recv(c channel, initialized bool) (req request, err error) {
	deadline := time.Now().Add(frameTimeout)
	if initialized {
		deadline = time.Time{}
	}
	if err = c.SetReadDeadline(deadline); err != nil {
		return
	}
	var size [4]byte
	if _, err = io.ReadFull(c, size[:1]); err != nil {
		return
	}
	if err = c.SetReadDeadline(time.Now().Add(frameTimeout)); err != nil {
		return
	}
	if _, err = io.ReadFull(c, size[1:]); err != nil {
		return
	}
	n := binary.BigEndian.Uint32(size[:])
	if n == 0 || n > maxFrame {
		return req, errors.New("invalid frame length")
	}
	body := make([]byte, n)
	if _, err = io.ReadFull(c, body); err != nil {
		return
	}
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err = decoder.Decode(&req); err != nil {
		return
	}
	if decoder.Decode(new(any)) != io.EOF {
		return req, errors.New("trailing JSON payload")
	}
	return
}

func reply(c channel, cause error) error {
	result := struct {
		OK    bool   `json:"ok"`
		Error string `json:"error,omitempty"`
	}{OK: cause == nil}
	if cause != nil {
		result.Error = cause.Error()
	}
	body, err := json.Marshal(result)
	if err != nil {
		return err
	}
	frame := binary.BigEndian.AppendUint32(nil, uint32(len(body)))
	if err := c.SetWriteDeadline(time.Now().Add(frameTimeout)); err != nil {
		return err
	}
	_, err = io.Copy(c, bytes.NewReader(append(frame, body...)))
	return err
}

func serve(c channel, m *mirror, selectRoot func(string) (*os.File, error)) {
	initialized := false
	for {
		req, err := recv(c, initialized)
		if err == io.EOF {
			return
		}
		if err == nil {
			switch {
			case !initialized:
				if req.Op != "begin" || !validPath(req.Container) || strings.Contains(req.Container, "/") || req.Path != "" || req.To != "" || req.Data != nil {
					err = errors.New("expected begin with native container ID")
				} else {
					var root *os.File
					root, err = selectRoot(req.Container)
					if err == nil {
						err = m.begin(root)
						root.Close()
					}
					initialized = err == nil
				}
			case req.Container != "" || (req.Op != "rename" && req.To != "") || (req.Op != "put" && req.Data != nil):
				err = errors.New("unexpected operation fields")
			default:
				err = m.apply(req)
			}
		}
		if reply(c, err) != nil || err != nil {
			return
		}
	}
}
