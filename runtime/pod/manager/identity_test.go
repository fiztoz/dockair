package main

import "testing"

func TestTokenAndSlot(t *testing.T) {
	if !validToken("cafebabecafebabecafebabe") {
		t.Fatal("valid incarnation was rejected")
	}
	for _, token := range []string{"", "CAFEbabecafebabecafebabe", "../data", "cafebabecafebabecafebabe.ext4"} {
		if validToken(token) {
			t.Fatalf("accepted invalid incarnation %q", token)
		}
	}
	if n, err := parseSlot("1048575"); n != maxSlot || err != nil {
		t.Fatal("largest representable minor was rejected")
	}
	for _, slot := range []string{"", "+1", "07", "-1", "1048576", "0\n"} {
		if _, err := parseSlot(slot); err == nil {
			t.Fatalf("accepted invalid slot %q", slot)
		}
	}
}

func TestMappingMustMatchTagAndBacking(t *testing.T) {
	id := backingID{token: "cafebabecafebabecafebabe", dev: 23, inode: 45}
	owned := loopInfo{Device: id.dev, Inode: id.inode}
	copy(owned.Name[:], id.tag())
	if ok, err := id.matches(owned); !ok || err != nil {
		t.Fatal("existing owned slot was not recognized")
	}
	if ok, err := id.matches(loopInfo{Device: 12, Inode: 34}); ok || err != nil {
		t.Fatal("unrelated slot should be ignored")
	}
	for _, mutate := range []func(*loopInfo){
		func(i *loopInfo) { i.Inode++ },
		func(i *loopInfo) { i.Device++ },
		func(i *loopInfo) { i.Name[0] = 'x' },
		func(i *loopInfo) { i.Flags = 4 },
		func(i *loopInfo) { i.Offset = 1024 },
	} {
		info := owned
		mutate(&info)
		if ok, err := id.matches(info); ok || err == nil {
			t.Fatal("accepted changed ownership or geometry")
		}
	}
}
