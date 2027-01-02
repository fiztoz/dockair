.PHONY: build desktop-app desktop-app-developer-id pod-bundle test check-syntax test-scripts test-native test-phase2 test-k8s check format clean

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

desktop-app-developer-id: DESKTOP_DIR = bin/developer-id
desktop-app: DESKTOP_DIR = bin
desktop-app desktop-app-developer-id:
	$(SWIFT) build -c release -j $(JOBS) --disable-automatic-resolution --product dockair-desktop
	mkdir -p "$(DESKTOP_DIR)"
	/bin/bash scripts/release/build-desktop-app.sh .build/release/dockair-desktop \
		"$$(awk '/^public let dockAirVersion = / {gsub(/"/, "", $$5); print $$5}' Sources/DockAirCore/Version.swift)" \
		"$(DESKTOP_DIR)/DockAir.app" $(if $(filter desktop-app-developer-id,$@),--developer-id)

pod-bundle: build
	/usr/bin/python3 -B runtime/pod/build_bundle.py

# -j limits the compiler, not Swift Testing. Bound simultaneous fixtures while
# retaining each test's own parallel clients. Explicit scheduling (including CI) wins.
WIDTH_FLAG := --experimental-maximum-parallelization-width
ifeq ($(filter --parallel --no-parallel $(WIDTH_FLAG) $(WIDTH_FLAG)=%,$(SWIFT_TEST_FLAGS)),)
TEST_SCHEDULE = $(if $(findstring $(WIDTH_FLAG),$(shell $(SWIFT) test --help-hidden)),$(WIDTH_FLAG) 8,--no-parallel)
endif
RUN_TESTS = $(SWIFT) test -j $(JOBS) $(TEST_SCHEDULE) $(SWIFT_TEST_FLAGS) $(if $(FILTER),--filter "$(FILTER)")

test:
	$(RUN_TESTS)

# --check is parse-only in Node, but can execute scripts in compatibility runtimes.
# Refuse those runtimes before enumerating any repository entry points.
check-syntax:
	@for script in install.sh scripts/*.sh; do /bin/bash -n "$$script" || exit; done
	"$(NODE)" -e 'if (process.versions.bun || process.release.name !== "node" || process.versions.node.split(".")[0] !== "26") { console.error("Syntax checks require Node.js 26"); process.exit(1); }'
	git ls-files -z -- '*.js' '*.mjs' '*.cjs' | xargs -0 -n1 "$(NODE)" --check

# Existing Node.js 26 regressions plus new TypeScript/Bun tests.
# Neither suite needs packages, native VMs or a running builder.
test-scripts: check-syntax
	"$(NODE)" --test scripts/tests/*.test.mjs
	"$(BUN)" test scripts/tests/*.test.ts

test-native:
	FILTER="$(FILTER)" ./scripts/verify-native.sh

# Named Phase 2 native cases, one sequential pass each; needs a started service
# and cached images. The script owns its private profile root and cleans only that.
test-phase2:
	./scripts/verify-phase2.sh

# Opt in explicitly: pulls images and creates one temporary Apple cluster VM.
test-k8s:
	"$(BUN)" scripts/verify-kubernetes.ts

check: test-scripts
	$(SWIFT) format lint --strict --recursive Sources Tests Package.swift
	$(RUN_TESTS)

format:
	$(SWIFT) format format --in-place --recursive Sources Tests Package.swift

clean:
	$(SWIFT) package clean
	rm -rf bin
