# Slim vmexec for the opt-in guest

The build uses Apple's Containerization 0.54.0 at
`baf212e5a8e432e539beee325050aa26443a154d`. It keeps Apple's five
`vmexec` source files and builds their cgroup, Linux syscall, OS, error and
OCI runtime support. The separate Apple PID 1 still provides the guest RPC
server. The OCI bundle source gets one explicit import for the OS module's
`POSIXError.fromErrno()` extension. The original OCI spec decoder, process
launch, inherited file descriptors and namespace setup execute the same code.
[Pinned Apple helper](https://github.com/apple/containerization/tree/baf212e5a8e432e539beee325050aa26443a154d/vminitd/Sources/vmexec) · [Slim link manifest](Package.swift)

## Build on Apple Silicon

Run from the DockAir checkout. The build reads git objects from
`.build/checkouts` or from a directory supplied with `--checkouts`. It
exports each library at the revision in Apple's `vminitd/Package.resolved`,
independently of the working tree in each checkout.

| Cached repository | Revision used |
|---|---|
| swift-argument-parser | `6a52f3251125d74daf04fcbd5e6f08a75d074382` |
| swift-log | `a878e7f8f46cfc0e1125e565b5c08e7d5272dc9a` |
| swift-system | `50688cacbd41d547e9eb9f7a213542340b7c442b` |

The benchmark used the Swift.org Swift 6.3 release compiler, the static
Linux SDK pinned by Apple's guest Makefile, and the host macOS 26.5 SDK for
SwiftPM's manifest compiler. These commands extract the developer tools
inside the build directory. Use a fresh directory for extraction.

```sh
study="$PWD/.build/vmexec-study"
mkdir -p "$study/sdks"
curl --fail --location --output "$study/swift.pkg" \
  https://download.swift.org/swift-6.3-release/xcode/swift-6.3-RELEASE/swift-6.3-RELEASE-osx.pkg
curl --fail --location --output "$study/static-sdk.tar.gz" \
  https://download.swift.org/swift-6.3-release/static-sdk/swift-6.3-RELEASE/swift-6.3-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
(cd "$study" && shasum -a 256 -c <<'CHECKSUMS'
fde42bff2e187da88f72033987be9613df1065e0ba5a629bc2c3c19688d09cbd  swift.pkg
d2078b69bdeb5c31202c10e9d8a11d6f66f82938b51a4b75f032ccb35c4c286c  static-sdk.tar.gz
CHECKSUMS
)
pkgutil --check-signature "$study/swift.pkg"
pkgutil --expand-full "$study/swift.pkg" "$study/compiler"
tar -xzf "$study/static-sdk.tar.gz" -C "$study/sdks"
compiler="$study/compiler/swift-6.3-RELEASE-osx-package.pkg/Payload/usr/bin/swift"
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk \
  SWIFTPM_MODULECACHE_OVERRIDE="$study/modules" CLANG_MODULE_CACHE_PATH="$study/modules" \
  python3 runtime/balloon/vmexec/build.py --swift "$compiler" \
    --swift-sdks-path "$study/sdks" --output "$study/vmexec"
```

The compiler package used for the recorded build was signed by Swift Open
Source (`V9AUD2URP3`). The release link targets `aarch64-swift-linux-musl`
and uses Apple's `-Xlinker -s` strip option. Both the shipped and slim helper
are static, stripped AArch64 ELFs. Both contain compiler revision
`b6f042d451`. The shipped ELF records LLD 21 revision `944ef77b00`; the
host cross-linker used for the slim ELF records LLD 21 revision `b6f042d451`.
[Apple guest build settings](https://github.com/apple/containerization/blob/baf212e5a8e432e539beee325050aa26443a154d/vminitd/Makefile)

| Recorded helper | Size | SHA-256 |
|---|---:|---|
| Shipped | 87,354,416 B | `adf985ee87cacb48673ec7b733d1beeb9f87ecc3422af487c0b0c794bfba70f9` |
| Slim | 59,014,080 B | `6366d6b2c579eeb9fa8aab3cd368bcbec9d6b4e0b8cc834e3332cb6f3b1856b3` |

Package a new diagnostic archive with
`python3 guest/build-image.py --startup-detail --vmexec "$study/vmexec" --output "$study/slim-init.tar"`.
Pass this archive explicitly to the private VZ benchmark. Stock Apple
Container remains DockAir's default. [Benchmark results](../../../docs/IDLE_MEMORY.md)

## Compare alternating workers

Run the native benchmark sequentially with `--cycle-idle-seconds 300,300,1800`,
`--mode balloon --prewarm --init-readahead-kib 16 --footprint-detail` and
the matching guest archive for each arm. Each worker exits before the next
one starts. Supply each pair to the comparison in launch order, published
then slim. The four-worker study in this checkout uses these directories.

```sh
base=.build/dockair-balloon
series="$base/vmexec-alternating"
python3 runtime/balloon/vmexec/compare.py \
  "$series/01-published" "$series/02-slim" \
  "$series/03-published" "$series/04-slim" \
  --historical "$base/workload-repeated-16k-300-300-1800" "$base/vmexec-study/slim-300-300-1800" \
  --output "$series/alternating-comparison.json"
```

The replay checks each worker's private-disk identity, complete sample
sequence and recovery against its native summary. It records the gap as
slim minus published at the beginning and end of the long hold. The endpoint
is the median of the final ten worker samples. A complete hold followed by
an unqualified recovery still contributes its observed footprint. For
example, a balloon already at zero before the fixed-time burst leaves
`recoveryVerified` false even if the guest successfully allocates 96 MiB.
The earlier pair is reported separately from the range of fresh endpoints.
