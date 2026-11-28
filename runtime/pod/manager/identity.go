package main

import (
	"bytes"
	"errors"
	"strconv"
)

const maxSlot = 1<<20 - 1 // Linux MINORBITS.

func validToken(token string) bool {
	if len(token) != 24 {
		return false
	}
	for _, c := range token {
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

func parseSlot(value string) (int, error) {
	n, err := strconv.Atoi(value)
	if err != nil || n < 0 || n > maxSlot || strconv.Itoa(n) != value {
		return 0, errors.New("invalid loop slot")
	}
	return n, nil
}

// These fields match struct loop_info64 in Linux's uapi/linux/loop.h.
type loopInfo struct {
	Device, Inode, Rdevice, Offset, SizeLimit uint64
	Number, EncryptType, KeySize, Flags       uint32
	Name, CryptName                           [64]byte
	EncryptKey                                [32]byte
	Init                                      [2]uint64
}

type backingID struct {
	token string
	dev   uint64
	inode uint64
}

func (id backingID) tag() string { return "dockair:" + id.token }

// At most one slot may refer to this backing or carry its generation tag.
// Reject a partial match: either the staged file changed or a foreign user
// attached that file independently.
func (id backingID) matches(info loopInfo) (bool, error) {
	tag := string(bytes.TrimRight(info.Name[:], "\x00"))
	tagMatches := tag == id.tag()
	fileMatches := info.Device == id.dev && info.Inode == id.inode
	if tagMatches != fileMatches {
		return false, errors.New("loop backing identity or ownership tag changed")
	}
	if fileMatches && (info.Offset != 0 || info.SizeLimit != 0 || info.EncryptType != 0 || info.Flags != 0) {
		return false, errors.New("owned loop geometry or flags changed")
	}
	return fileMatches, nil
}
