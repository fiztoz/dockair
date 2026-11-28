package main

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestRewriteOnlyMarkedDirectoryBinds(t *testing.T) {
	source := "/run/virtiofs/" + strings.Repeat("a", 36)
	spec := []byte(`{"future":9007199254740993,"mounts":[
{"source":"` + source + `","destination":"/rw","type":"none","options":["bind","x-dockair.bind-ownership"],"x":true},
{"source":"` + source + `","destination":"/ro","type":"none","options":["bind","ro","x-dockair.bind-ownership"]},
{"source":"` + source + `/a","destination":"/single","type":"none","options":["bind"]},
{"source":"` + source + `","destination":"/named","type":"none","options":["bind"]}]}`)
	var modes []bool
	out, err := ownershipSpec(spec, func(s string, ro bool) (string, error) {
		if s != source {
			t.Fatal(s)
		}
		modes = append(modes, ro)
		if ro {
			return "/private/ro", nil
		}
		return "/private/rw", nil
	})
	if err != nil || len(modes) != 2 || modes[0] || !modes[1] {
		t.Fatalf("modes %v, error %v", modes, err)
	}
	var result struct {
		Future int64
		Mounts []struct {
			Source  string
			Options []string
			X       bool
		}
	}
	if err := json.Unmarshal(out, &result); err != nil {
		t.Fatal(err)
	}
	if result.Future != 9007199254740993 || len(result.Mounts) != 4 || !result.Mounts[0].X ||
		result.Mounts[0].Source != "/private/rw" || result.Mounts[1].Source != "/private/ro" ||
		result.Mounts[2].Source != source+"/a" || result.Mounts[3].Source != source ||
		strings.Join(result.Mounts[1].Options, ",") != "bind,ro,nodev,nosuid" {
		t.Fatalf("unexpected transformed OCI spec: %s", out)
	}
}

func TestRejectInvalidMarkedSourceOrUnavailableHelper(t *testing.T) {
	tag := strings.Repeat("0", 36)
	for _, source := range []string{"/tmp/" + tag, "/run/virtiofs/x/../" + tag, "/run/virtiofs/" + tag + "/file"} {
		spec := []byte(`{"mounts":[{"source":"` + source + `","options":["bind","x-dockair.bind-ownership"]}]}`)
		_, err := ownershipSpec(spec, func(string, bool) (string, error) { t.Fatal("mounted", source); return "", nil })
		if err == nil {
			t.Fatal("accepted", source)
		}
	}
	failed := errors.New("unavailable")
	out, err := ownershipSpec([]byte(`{"mounts":[{"source":"/run/virtiofs/`+tag+`","options":["bind","x-dockair.bind-ownership"]}]}`),
		func(string, bool) (string, error) { return "", failed })
	if !errors.Is(err, failed) || out != nil {
		t.Fatalf("%s, %v", out, err)
	}
}
