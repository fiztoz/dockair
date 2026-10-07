.PHONY: build test test-native check format clean

# Full Xcode includes Swift Testing; do not change the user's global xcode-select.
DEVELOPER_DIR ?= $(shell if test -d /Applications/Xcode.app/Contents/Developer; then echo /Applications/Xcode.app/Contents/Developer; else xcode-select -p; fi)
export DEVELOPER_DIR
SWIFT ?= xcrun swift
JOBS ?= 8

build:
	$(SWIFT) build -c release -j $(JOBS)
	mkdir -p bin
	cp .build/release/dockair bin/.dockair.new
	mv -f bin/.dockair.new bin/dockair

test:
	$(SWIFT) test -j $(JOBS) $(if $(FILTER),--filter "$(FILTER)")

test-native:
	FILTER="$(FILTER)" ./scripts/verify-native.sh

check:
	$(SWIFT) format lint --strict --recursive Sources Tests Package.swift
	$(SWIFT) test -j $(JOBS) $(if $(FILTER),--filter "$(FILTER)")

format:
	$(SWIFT) format format --in-place --recursive Sources Tests Package.swift

clean:
	$(SWIFT) package clean
	rm -rf bin
