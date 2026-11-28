package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"path"
	"slices"
	"strings"
)

const ownershipOption = "x-dockair.bind-ownership"

// Keep unknown OCI fields and raw numeric values intact. Only the source and
// options of directory binds marked by the gateway belong to this launcher.
func ownershipSpec(data []byte, prepare func(source string, readOnly bool) (string, error)) ([]byte, error) {
	type object = map[string]json.RawMessage
	var spec object
	if err := json.Unmarshal(data, &spec); err != nil {
		return nil, err
	}
	var mounts []object
	if spec["mounts"] == nil {
		return nil, nil
	}
	if err := json.Unmarshal(spec["mounts"], &mounts); err != nil {
		return nil, err
	}
	changed := false
	for _, mount := range mounts {
		var options []string
		if raw := mount["options"]; raw != nil {
			if err := json.Unmarshal(raw, &options); err != nil {
				return nil, err
			}
		}
		if !slices.Contains(options, ownershipOption) {
			continue
		}
		var source string
		if err := json.Unmarshal(mount["source"], &source); err != nil {
			return nil, err
		}
		tag := path.Base(source)
		if _, err := hex.DecodeString(tag); err != nil || len(tag) != 36 || strings.ToLower(tag) != tag ||
			source != "/run/virtiofs/"+tag || !slices.Contains(options, "bind") {
			return nil, errors.New("ownership marker requires a direct VirtioFS directory bind")
		}
		view, err := prepare(source, slices.Contains(options, "ro"))
		if err != nil {
			return nil, err
		}
		options = slices.DeleteFunc(options, func(option string) bool { return option == ownershipOption })
		// Explicitly carry security flags through stock vmexec's final bind remount.
		for _, flag := range []string{"nodev", "nosuid"} {
			if !slices.Contains(options, flag) {
				options = append(options, flag)
			}
		}
		mount["options"], _ = json.Marshal(options)
		mount["source"], _ = json.Marshal(view)
		changed = true
	}
	if !changed {
		return nil, nil
	}
	var err error
	if spec["mounts"], err = json.Marshal(mounts); err != nil {
		return nil, err
	}
	return json.Marshal(spec)
}
