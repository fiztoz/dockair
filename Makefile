.PHONY: build test test-scripts test-native check format clean

# Full Xcode includes Swift Testing; do not change the user's global xcode-select.
DEVELOPER_DIR ?= $(shell if test -d /Applications/Xcode.app/Contents/Developer; then echo /Applications/Xcode.app/Contents/Developer; else xcode-select -p; fi)
export DEVELOPER_DIR
SWIFT ?= xcrun swift
NODE ?= node
BUN ?= bun
JOBS ?= 8

build:
	$(SWIFT) build -c release -j $(JOBS)
	mkdir -p bin
	cp .build/release/dockair bin/.dockair.new
	mv -f bin/.dockair.new bin/dockair

test:
	$(SWIFT) test -j $(JOBS) $(if $(FILTER),--filter "$(FILTER)")

# Offline client/evidence regressions; no npm packages or native VMs required.
test-scripts:
	NODE="$(NODE)" $(BUN) test ./scripts/tests

test-native:
	FILTER="$(FILTER)" ./scripts/verify-native.sh

check: test-scripts
	$(SWIFT) format lint --strict --recursive Sources Tests Package.swift
	$(SWIFT) test -j $(JOBS) $(if $(FILTER),--filter "$(FILTER)")

format:
	$(SWIFT) format format --in-place --recursive Sources Tests Package.swift

clean:
	$(SWIFT) package clean
	rm -rf bin
