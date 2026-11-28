#!/bin/bash
# DockAir installer for the current user. The file-install path never uses
# sudo or deletes runtime data. Guided setup offers prerequisite remedies,
# services, PATH and Docker-context changes only after individual consent.
# --non-interactive disables every optional setup action. A source build
# can fetch SwiftPM dependencies; --binary PATH skips the build.
#
# Layout under <prefix>:
#   bin/dockair                -> ../libexec/dockair/current/dockair
#   libexec/dockair/receipt    the exact ownership record (what we may touch)
#   libexec/dockair/current    -> <sha256>       (atomic switch = commit)
#   libexec/dockair/<sha256>/  marker + dockair, optionally dockair-pod/
#
# Symlinks are never followed; foreign content is refused before anything
# mutates. The payload is staged in a unique (mktemp) directory and its
# sha256 verified before the receipt is replaced. Hash-named directories are
# never enumerated for deletion: only receipt-recorded versions are removed,
# after re-validating name, marker and payload hash. Staging directories are
# removed only when this invocation created them; anything else is kept.
# Must stay compatible with the stock macOS bash 3.2.
set -eu
umask 022

RECEIPT_NAME="receipt"
RECEIPT_HEADER="dockair-install-receipt v2"
MARKER_NAME="marker"
MARKER_HEADER="dockair-version v1"
POD_MARKER_HEADER="dockair-version v2"
# Sorted in the C locale; SHA256SUMS covers exactly these flat package files.
POD_FILES=(Package.resolved PodSupervisor engine_follower.py engine_images.py
  host.py loop-manager packaged_assets.py pod_inventory.py project-dns
  project_network.py replace_provider.py stream_exec.py verify.py)
POD_BINARIES=(PodSupervisor loop-manager project-dns)
LOCK_DIR_NAME="dockair.lock"
LINK_NAME="dockair"
LINK_TARGET="../libexec/dockair/current/dockair"
CURRENT_NAME="current"
HEX_WIDTH=64

usage() {
  cat <<'EOF'
Usage: ./install.sh [--prefix PATH] [--binary PATH] [--with-pod] [--check]
                    [--interactive | --terminal | --non-interactive]
                    [--uninstall] [--help]

With no options this runs "make build" in the repository and installs the
result for the current user, linking it as ~/.local/bin/dockair.

Options:
  --prefix PATH   Install under PATH instead of ~/.local.
                  Link:     PATH/bin/dockair -> ../libexec/dockair/current/dockair
                  Payload:  PATH/libexec/dockair/<sha256>/dockair
                  Receipt:  PATH/libexec/dockair/receipt
  --binary PATH   Install an already-built dockair binary; needs no Xcode.
  --with-pod      Also install the optional, prebuilt dockair-pod directory
                  alongside the binary. Run "make pod-bundle" to prepare it,
                  or supply it next to --binary PATH. Stock Apple Container
                  remains the default engine.
  --uninstall     Remove the link, current pointer, receipt and the version
                  directories the receipt records (default ~/.local), after
                  verifying this installer owns them. User data such as
                  ~/.dockair and Docker/Apple runtime configuration survive.
  --check         Report prerequisites only; no prompts, install or changes.
                  Exit 0 if ready, 1 if a required prerequisite is not ready.
  --interactive   Offer native Yes/No dialogs, even without a terminal.
  --terminal      Use terminal Yes/No prompts instead of native dialogs.
  --non-interactive
                  No dialogs or optional setup changes; safe for automation.
  --help          Show this help.

By default setup prompts only in an interactive terminal outside CI. Native
macOS dialogs are preferred, with terminal fallback when no GUI is available.
Every optional action defaults to No. Closing a dialog is not approval.
Apple Container/Docker are checked even for prebuilt installs; declining a
runtime prerequisite still allows the binary to be installed for later setup.

Upgrade: run ./install.sh again (with or without --binary). The new binary is
staged and its sha256 verified, placed in a content-addressed directory, then
the current symlink is switched atomically; that switch is the commit point,
and the previously recorded version is removed after re-validation. If the
gateway is running, restart it afterwards ("dockair stop", "dockair start").

If the DockAir gateway may still be running during an uninstall, stop it
first with "dockair stop"; uninstall never starts or stops services.
Shell PATH edits, service startup, Docker CLI installation through existing
Homebrew, and Docker context selection each require their own confirmation.
Uninstall and --non-interactive never edit shell profiles or change services.
Keep scripts/install-setup.sh alongside this installer.
EOF
}

die() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

usage_die() {
  printf 'install.sh: %s\n' "$*" >&2
  printf "Try './install.sh --help'.\n" >&2
  exit 2
}

# Single-quote a string so the result is safe to paste into any POSIX shell.
shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# ---- Argument parsing (before any check so --help works everywhere). ----
# Option values are printed back as exact one-line shell guidance and passed
# to file tools, so a value must be a plain path: never option-like, never
# carrying a newline or carriage return.
nl='
'
cr=$(printf '\r')
mode="install"
prefix=""
binary=""
with_pod=0
check_only=0
setup_mode="auto"
while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --uninstall) mode="uninstall" ;;
    --with-pod) with_pod=1 ;;
    --check) check_only=1 ;;
    --interactive) setup_mode="interactive" ;;
    --terminal) setup_mode="terminal" ;;
    --non-interactive) setup_mode="noninteractive" ;;
    --prefix|--prefix=*|--binary|--binary=*)
      opt=${1%%=*}
      val=${1#*=}
      if [ "$1" = "$opt" ]; then
        if [ $# -lt 2 ]; then usage_die "$opt requires a PATH"; fi
        val=$2
        shift
      fi
      if [ -z "$val" ]; then usage_die "$opt requires a PATH"; fi
      case "$val" in
        -*) usage_die "$opt requires a PATH, but '$val' begins with '-' and looks like an option; pass './$val' or an absolute path" ;;
        *"$nl"*|*"$cr"*) usage_die "$opt requires a PATH without newline or carriage return characters" ;;
      esac
      if [ "$opt" = "--prefix" ]; then prefix=$val; else binary=$val; fi
      ;;
    --*) usage_die "unknown option: $1" ;;
    *) usage_die "unexpected argument: $1" ;;
  esac
  shift
done
if [ "$mode" = "uninstall" ] && [ -n "$binary" ]; then
  usage_die "--binary cannot be combined with --uninstall"
fi
if [ "$mode" = "uninstall" ] && [ "$with_pod" = "1" ]; then
  usage_die "--with-pod cannot be combined with --uninstall"
fi
if [ "$mode" = "uninstall" ] && [ "$check_only" = "1" ]; then
  usage_die "--check cannot be combined with --uninstall"
fi

# ---- Host and user checks. ----
uid=$(id -u 2>/dev/null) || die "cannot run 'id -u' to determine the current user"
case "$uid" in ''|*[!0-9]*) die "cannot determine the current user id ('$uid')" ;; esac
[ "$uid" != "0" ] || die "refusing to run as root. Run ./install.sh as your normal user; it installs into your own home directory and never needs sudo."
host_os=$(uname -s 2>/dev/null) || die "cannot run 'uname -s'"
host_arch=$(uname -m 2>/dev/null) || die "cannot run 'uname -m'"
[ "$host_os" = "Darwin" ] || die "unsupported host '$host_os': DockAir requires macOS 26 or newer on Apple Silicon (arm64)."
[ "$host_arch" = "arm64" ] || die "unsupported host architecture '$host_arch': DockAir requires macOS 26 or newer on Apple Silicon (arm64)."
macos_version=$(sw_vers -productVersion 2>/dev/null) || die "cannot run 'sw_vers -productVersion'"
macos_major=${macos_version%%.*}
case "$macos_major" in ''|*[!0-9]*) die "cannot parse the macOS version ('$macos_version'): DockAir requires macOS 26 or newer." ;; esac
[ "$macos_major" -ge 26 ] || die "unsupported macOS version '$macos_version': DockAir requires macOS 26 or newer."
command -v shasum >/dev/null 2>&1 || die "'shasum' was not found on PATH but is required to verify what gets installed."
script_dir=${0%/*}
if [ "$script_dir" = "$0" ]; then script_dir="."; fi
script_dir=$(cd "$script_dir" && pwd -P) || die "cannot resolve the directory of install.sh"

# Never take paths from a manifest. Compare the complete directory listing
# and a freshly computed manifest byte-for-byte against the package format.
pod_valid() (
  local root=$1 name i=0 unsafe
  local -a entries
  export LC_ALL=C
  set -o pipefail
  [ ! -L "$root" ] && cd "$root" || return 1
  shopt -s nullglob dotglob
  entries=(*)
  [ "${#entries[@]}" -eq "$((${#POD_FILES[@]} + 1))" ] || return 1
  for name in "${entries[@]}"; do
    [ ! -L "$name" ] && [ -f "$name" ] && [ -s "$name" ] || return 1
    [ "$name" != SHA256SUMS ] || continue
    [ "$name" = "${POD_FILES[$i]:-}" ] || return 1
    i=$((i + 1))
  done
  [ "$i" -eq "${#POD_FILES[@]}" ] || return 1
  # The runtime also rejects multiply linked or group/other-writable
  # assets. Do not adopt such files as an installer-owned package.
  unsafe=$(find . \( -perm -020 -o -perm -002 -o \( -type f -links +1 \) \) -print) || return 1
  [ -z "$unsafe" ] || return 1
  for name in "${POD_BINARIES[@]}"; do
    [ -x "$name" ] || return 1
  done
  shasum -a 256 "${POD_FILES[@]}" | cmp -s - SHA256SUMS
)

if [ "$mode" = "install" ]; then
  [ -f "$script_dir/scripts/install-setup.sh" ] || die "missing scripts/install-setup.sh; keep it with install.sh"
  . "$script_dir/scripts/install-setup.sh"
  setup_from_source=1
  [ -z "$binary" ] || setup_from_source=0
  printf 'Host: Ready (macOS %s, %s)\n' "$macos_version" "$host_arch"
  if [ -n "$binary" ]; then
    [ -f "$binary" ] || die "--binary: no such file: $binary"
    [ -s "$binary" ] || die "--binary: file is empty: $binary"
  else
    [ -f "$script_dir/Makefile" ] || die "no Makefile next to install.sh ($script_dir). Run ./install.sh from the DockAir repository, or pass --binary PATH."
  fi
  if [ "$with_pod" = "1" ]; then
    case "$binary" in
      "") source_pod="$script_dir/bin/dockair-pod" ;;
      */*) source_pod="${binary%/*}/dockair-pod" ;;
      *) source_pod="./dockair-pod" ;;
    esac
    [ -d "$source_pod" ] || die "missing pod bundle '$source_pod'; run make pod-bundle or place the prebuilt dockair-pod directory alongside --binary PATH"
    pod_valid "$source_pod" || die "invalid pod bundle at '$source_pod': expected the complete, checksum-verified dockair-pod package"
    printf 'Pod bundle: Ready (%s)\n' "$source_pod"
  fi
  if [ "$check_only" = "1" ]; then
    setup_detect
    setup_report
    if setup_ready; then exit 0; else exit 1; fi
  fi
  setup_prepare
  if [ "$setup_from_source" = "1" ]; then
    command -v make >/dev/null 2>&1 || die "'make' was not found on PATH. Install Xcode, or use --binary PATH"
    command -v xcrun >/dev/null 2>&1 || die "'xcrun' was not found on PATH. Install Xcode, or use --binary PATH"
    [ "$setup_build_ready" = "1" ] || die "a usable Swift 6.2+ toolchain is required; install Xcode or use --binary PATH"
  fi
fi

# ---- Prefix resolution and symlink-traversal checks. ----
if [ -z "$prefix" ]; then
  [ -n "${HOME:-}" ] || die "HOME is not set; pass an explicit prefix with --prefix PATH"
  prefix="$HOME/.local"
fi
[ -d "$prefix" ] || mkdir -p "$prefix" || die "cannot create prefix '$prefix'"
prefix=$(cd "$prefix" && pwd -P) || die "cannot resolve prefix '$prefix'"
# Refuse to write through or remove through a symlinked path component below
# the prefix; that would redirect writes and removals outside the prefix.
check_no_symlink_components() {
  local rest=$1 current=$prefix part
  while [ -n "$rest" ]; do
    part=${rest%%/*}
    if [ "$part" = "$rest" ]; then rest=""; else rest=${rest#*/}; fi
    current="$current/$part"
    [ ! -L "$current" ] || die "refusing: '$current' is a symlink; remove it or choose a different --prefix"
  done
}
check_no_symlink_components "bin"
check_no_symlink_components "libexec"
check_no_symlink_components "libexec/dockair"
bin_dir="$prefix/bin"
libexec_root="$prefix/libexec/dockair"
link_path="$bin_dir/$LINK_NAME"
receipt_path="$libexec_root/$RECEIPT_NAME"
current_path="$libexec_root/$CURRENT_NAME"
lock_dir="$prefix/libexec/$LOCK_DIR_NAME"

# ---- Validation helpers. Nothing here mutates; every rule proves content,
# ---- never just the shape of a name. ----
hex64() {
  [ "${#1}" -eq "$HEX_WIDTH" ] || return 1
  case "$1" in *[!0-9a-f]*) return 1 ;; esac
  return 0
}
# Both version marker formats have exactly two newline-terminated lines.
marker_valid() {
  local mf=$1 want=$2 header=$3 ml1 ml2 mextra msha
  [ ! -L "$mf" ] && [ -f "$mf" ] || return 1
  { IFS= read -r ml1 || return 1; IFS= read -r ml2 || return 1; if IFS= read -r mextra || [ -n "$mextra" ]; then return 1; fi; } < "$mf"
  [ "$ml1" = "$header" ] || return 1
  case "$ml2" in sha256=*) ;; *) return 1 ;; esac
  msha=${ml2#sha256=}
  hex64 "$msha" || return 1
  if [ -n "$want" ] && [ "$msha" != "$want" ]; then return 1; fi
  return 0
}
# A receipt is exactly three lines: the header, sha256=<64 hex> (recorded
# current version) and previous=<64 hex or empty> (recorded predecessor),
# each newline-terminated and with nothing after them, terminated or not.
# On success sets receipt_sha and receipt_prev.
receipt_valid() {
  local rf=$1 rl1 rl2 rl3 rextra
  [ ! -L "$rf" ] && [ -f "$rf" ] || return 1
  { IFS= read -r rl1 || return 1; IFS= read -r rl2 || return 1; IFS= read -r rl3 || return 1; if IFS= read -r rextra || [ -n "$rextra" ]; then return 1; fi; } < "$rf"
  [ "$rl1" = "$RECEIPT_HEADER" ] || return 1
  case "$rl2" in sha256=*) ;; *) return 1 ;; esac
  receipt_sha=${rl2#sha256=}
  hex64 "$receipt_sha" || return 1
  case "$rl3" in previous=*) ;; *) return 1 ;; esac
  receipt_prev=${rl3#previous=}
  if [ -n "$receipt_prev" ]; then hex64 "$receipt_prev" || return 1; fi
  return 0
}
# The marker format distinguishes binary-only and bundled versions. The
# bundle ID binds the CLI hash to the manifest of every installed helper.
pod_version_id() {
  local binary_sha=$1 pod=$2 manifest_sum combined_sum
  manifest_sum=$(shasum -a 256 < "$pod/SHA256SUMS") || return 1
  combined_sum=$(printf '%s\nbinary=%s\npod=%s\n' "$POD_MARKER_HEADER" "$binary_sha" "${manifest_sum%% *}" | shasum -a 256) || return 1
  printf '%s\n' "${combined_sum%% *}"
}

version_dir_ok() {
  local vd=$1 vname=$2 entry sum_output computed_sha header=$MARKER_HEADER
  [ ! -L "$vd" ] && [ -d "$vd" ] || return 1
  [ ! -L "$vd/dockair" ] && [ -f "$vd/dockair" ] || return 1
  sum_output=$(shasum -a 256 < "$vd/dockair") || return 1
  computed_sha=${sum_output%% *}
  if [ -e "$vd/dockair-pod" ] || [ -L "$vd/dockair-pod" ]; then
    header=$POD_MARKER_HEADER
    pod_valid "$vd/dockair-pod" || return 1
    computed_sha=$(pod_version_id "$computed_sha" "$vd/dockair-pod") || return 1
  fi
  [ "$computed_sha" = "$vname" ] && marker_valid "$vd/$MARKER_NAME" "$vname" "$header" || return 1
  for entry in "$vd"/* "$vd"/.[!.]* "$vd"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    case "${entry##*/}" in
      "$MARKER_NAME"|dockair|dockair-pod) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

# Used only for a directory staged by this invocation or an exact version
# already verified against the receipt. Unlink only literal package paths.
remove_version_files() {
  local dir=$1
  [ ! -L "$dir" ] && [ -d "$dir" ] || return 1
  if [ -e "$dir/dockair-pod" ] || [ -L "$dir/dockair-pod" ]; then
    [ ! -L "$dir/dockair-pod" ] && [ -d "$dir/dockair-pod" ] || return 1
    (cd "$dir/dockair-pod" && rm -f SHA256SUMS "${POD_FILES[@]}") || return 1
    rmdir "$dir/dockair-pod" || return 1
  fi
  rm -f "$dir/dockair" "$dir/$MARKER_NAME"
}

# ---- Owned lock: serialize install/uninstall, cleaned up on every exit. ----
lock_held=0
stage_dir=""
receipt_dir=""
switch_dir=""
cleanup() {
  [ -z "$stage_dir" ] || { remove_version_files "$stage_dir" 2>/dev/null; rmdir "$stage_dir" 2>/dev/null; true; }
  [ -z "$receipt_dir" ] || { rm -f "$receipt_dir/receipt" 2>/dev/null; rmdir "$receipt_dir" 2>/dev/null; true; }
  [ -z "$switch_dir" ] || { rm -f "$switch_dir/link" 2>/dev/null; rmdir "$switch_dir" 2>/dev/null; true; }
  [ "$lock_held" != "1" ] || { rm -f "$lock_dir/pid" 2>/dev/null; rmdir "$lock_dir" 2>/dev/null; true; }
}
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
[ ! -L "$lock_dir" ] || die "refusing: '$lock_dir' is a symlink; remove it and retry"
mkdir -p "$prefix/libexec" || die "cannot create '$prefix/libexec'"
if mkdir "$lock_dir" 2>/dev/null; then
  lock_held=1
  printf '%s\n' "$$" > "$lock_dir/pid"
else
  die "another install/uninstall appears to be in progress (lock: $lock_dir). If no other ./install.sh is running, remove that directory and retry."
fi

# ---- Pre-flight: refuse foreign content, links and conflicting state
# ---- before anything mutates. ----
receipt_sha=""
receipt_prev=""
link_present=0
current_present=0
current_target=""
receipt_present=0
if [ -L "$link_path" ]; then
  link_target=$(readlink "$link_path") || die "cannot read link '$link_path'"
  [ "$link_target" = "$LINK_TARGET" ] || die "refusing: '$link_path' is a symlink to '$link_target' that this installer does not own. Remove it or choose a different --prefix."
  link_present=1
elif [ -e "$link_path" ]; then
  die "refusing: '$link_path' exists and is not a link managed by this installer. Move it aside or choose a different --prefix."
fi
if [ -e "$receipt_path" ] || [ -L "$receipt_path" ]; then
  if ! receipt_valid "$receipt_path"; then
    [ "$mode" != "uninstall" ] || die "refusing: '$receipt_path' is not a receipt written by this installer. Nothing was removed."
    die "refusing: '$receipt_path' exists but is not a receipt written by this installer. Inspect '$libexec_root' and remove it manually if it is yours."
  fi
  receipt_present=1
fi
if [ -e "$current_path" ] || [ -L "$current_path" ]; then
  [ -L "$current_path" ] || die "refusing: '$current_path' exists and is not a symlink. Remove it and retry."
  current_target=$(readlink "$current_path") || die "cannot read link '$current_path'"
  hex64 "$current_target" || die "refusing: '$current_path' points at '$current_target' that this installer does not own. Remove it and retry."
  current_present=1
fi
if [ "$link_present" = "1" ]; then
  [ "$receipt_present" = "1" ] || die "refusing: '$link_path' exists but no receipt was found at '$receipt_path'. Inspect '$libexec_root' and remove it manually if it is yours."
  [ "$current_present" = "1" ] || die "refusing: '$link_path' exists but '$current_path' is missing. Inspect '$libexec_root' and remove it manually if it is yours."
fi
if [ "$current_present" = "1" ]; then
  [ "$receipt_present" = "1" ] || die "refusing: '$current_path' exists but no receipt was found at '$receipt_path'. Inspect '$libexec_root' and remove it manually if it is yours."
  if [ "$current_target" != "$receipt_sha" ] && [ "$current_target" != "$receipt_prev" ]; then
    die "refusing: '$current_path' points at '$current_target' but '$receipt_path' records '$receipt_sha'. Inspect '$libexec_root' and remove it manually if it is yours."
  fi
fi
# Remember exactly what the receipt records: those names - and only those -
# are the version directories anything below may ever delete.
owned_sha=$receipt_sha
owned_prev=$receipt_prev
# Without a receipt the owned root may hold only exact version directories
# this installer wrote (marker and payload hash verified, never just their
# names) and abandoned staging directories of an interrupted run. Both are
# preserved untouched - a retry with the same source reuses the version
# directory - and anything else means this tree is not ours. Staging
# directories are never deleted here: only the exact mktemp directories this
# invocation created are cleaned up.
if [ "$mode" = "install" ] && [ "$receipt_present" = "0" ] && [ -d "$libexec_root" ]; then
  for entry in "$libexec_root"/* "$libexec_root"/.[!.]* "$libexec_root"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    entry_name=${entry##*/}
    case "$entry_name" in
      .staging.??????)
        case "${entry_name#.staging.}" in
          *[!A-Za-z0-9]*) ;;
          *) continue ;;
        esac
        ;;
    esac
    if version_dir_ok "$entry" "$entry_name"; then continue; fi
    die "refusing: '$libexec_root' already contains files but no receipt from this installer. Inspect and remove that directory manually if its contents are yours."
  done
fi

# Remove one receipt-recorded version directory - and only that. It must
# still be exactly what this installer wrote; a symlink or unexpected
# content is preserved with a warning instead.
delete_version_dir() {
  local name=$1 victim
  hex64 "$name" || return 0
  victim="$libexec_root/$name"
  [ -e "$victim" ] || [ -L "$victim" ] || return 0
  if ! version_dir_ok "$victim" "$name"; then
    printf 'install.sh: warning: leaving %s in place (not a version directory this installer wrote)\n' "$victim" >&2
    return 0
  fi
  remove_version_files "$victim" || die "cannot remove files under '$victim'"
  rmdir "$victim" 2>/dev/null || printf 'install.sh: warning: leaving %s in place (not empty)\n' "$victim" >&2
  printf 'removed version: %s\n' "$victim"
}
# Point symlink $2 at $1 without ever following a symlink at the
# destination: stage beside it in a unique directory, then rename over the
# destination with 'mv -h'. For the current pointer this rename is the commit.
symlink_atomic() {
  local target=$1 dest=$2
  switch_dir=$(mktemp -d "$libexec_root/.staging.XXXXXX") || die "cannot stage a symlink under '$libexec_root'"
  ln -s "$target" "$switch_dir/link" || die "cannot stage symlink '$target'"
  mv -hf "$switch_dir/link" "$dest" || die "cannot install the symlink at '$dest'"
  rmdir "$switch_dir" 2>/dev/null || true
  switch_dir=""
  [ "$(readlink "$dest" 2>/dev/null)" = "$target" ] || die "cannot install the symlink at '$dest'"
}

# ---- Install: locate the binary, stage and verify, commit the payload,
# ---- record it, switch current. ----
if [ "$mode" = "install" ]; then
  if [ -n "$binary" ]; then
    [ -f "$binary" ] || die "--binary: no such file: $binary"
    [ -s "$binary" ] || die "--binary: file is empty: $binary"
    source_binary=$binary
  else
    printf 'Building DockAir (make build)...\n'
    ( cd "$script_dir" && make build ) || die "build failed (make build). Fix the build output above and retry, or install a prebuilt binary with: ./install.sh --binary PATH"
    [ -f "$script_dir/bin/dockair" ] || die "build finished but '$script_dir/bin/dockair' was not produced"
    source_binary="$script_dir/bin/dockair"
  fi
  sum_output=$(shasum -a 256 < "$source_binary") || die "cannot hash '$source_binary'"
  sha=${sum_output%% *}
  hex64 "$sha" || die "unexpected shasum output while hashing '$source_binary'"
  mkdir -p "$bin_dir" "$libexec_root" || die "cannot create install directories under '$prefix'"
  # Stage the payload in a unique directory and verify the copy. The receipt
  # is only replaced after this succeeds.
  stage_dir=$(mktemp -d "$libexec_root/.staging.XXXXXX") || die "cannot stage under '$libexec_root'"
  cp "$source_binary" "$stage_dir/dockair" || die "cannot stage '$source_binary'"
  chmod 755 "$stage_dir/dockair" || die "cannot make the staged binary executable"
  stage_sum=$(shasum -a 256 < "$stage_dir/dockair") || die "cannot verify the staged binary"
  if [ "${stage_sum%% *}" != "$sha" ]; then
    die "the staged copy of '$source_binary' does not hash to $sha; nothing was installed"
  fi
  marker_header=$MARKER_HEADER
  if [ "$with_pod" = "1" ]; then
    staged_pod="$stage_dir/dockair-pod"
    mkdir "$staged_pod" || die "cannot stage the pod bundle"
    (cd "$source_pod" && cp SHA256SUMS "${POD_FILES[@]}" "$staged_pod/") || die "cannot stage the pod bundle"
    (cd "$staged_pod" && chmod 644 SHA256SUMS "${POD_FILES[@]}" && chmod 755 "${POD_BINARIES[@]}") || die "cannot set pod bundle permissions"
    pod_valid "$staged_pod" || die "the staged pod bundle failed checksum verification"
    sha=$(pod_version_id "$sha" "$staged_pod") || die "cannot compute the bundled version ID"
    hex64 "$sha" || die "unexpected pod bundle version ID"
    marker_header=$POD_MARKER_HEADER
  fi
  printf '%s\nsha256=%s\n' "$marker_header" "$sha" > "$stage_dir/$MARKER_NAME" || die "cannot write the version marker"
  version_dir="$libexec_root/$sha"
  if [ -e "$version_dir" ] || [ -L "$version_dir" ]; then
    version_dir_ok "$version_dir" "$sha" || die "refusing: '$version_dir' exists but is not a version directory written by this installer. Inspect '$libexec_root' and remove it manually if it is yours."
    remove_version_files "$stage_dir" || die "cannot clean staging"
    rmdir "$stage_dir" || die "cannot clean staging"
    stage_dir=""
  else
    mv "$stage_dir" "$version_dir" || die "cannot install '$version_dir'"
    stage_dir=""
  fi
  # Record the new state. previous= names the version being superseded so it
  # can be cleaned up exactly (and re-validated) even after a crash.
  if [ "$current_present" = "1" ] && [ "$current_target" != "$sha" ]; then
    recorded_prev=$current_target
  else
    recorded_prev=$owned_prev
  fi
  receipt_dir=$(mktemp -d "$libexec_root/.staging.XXXXXX") || die "cannot stage the receipt"
  printf '%s\nsha256=%s\nprevious=%s\n' "$RECEIPT_HEADER" "$sha" "$recorded_prev" > "$receipt_dir/receipt" || die "cannot write the receipt"
  mv -hf "$receipt_dir/receipt" "$receipt_path" || die "cannot install the receipt at '$receipt_path'"
  rmdir "$receipt_dir" 2>/dev/null || true
  receipt_dir=""
  # Commit: switch the current symlink atomically.
  symlink_atomic "$sha" "$current_path"
  if [ "$link_present" = "0" ]; then
    symlink_atomic "$LINK_TARGET" "$link_path"
  fi
  # Remove only the versions the previous receipt explicitly recorded, and
  # only if they are still exactly what this installer wrote.
  if [ -n "$owned_sha" ] && [ "$owned_sha" != "$sha" ]; then delete_version_dir "$owned_sha"; fi
  if [ -n "$owned_prev" ] && [ "$owned_prev" != "$sha" ]; then delete_version_dir "$owned_prev"; fi
  printf 'installed dockair\n'
  printf '  link:    %s\n' "$link_path"
  printf '  binary:  %s\n' "$version_dir/dockair"
  [ "$with_pod" != "1" ] || printf '  pod:     %s/dockair-pod (opt-in)\n' "$version_dir"
  printf '  receipt: %s\n' "$receipt_path"
  printf '\nTo use dockair from any directory, add the link directory to your PATH.\n'
  printf 'If you decline the guided PATH step, add this exact line to your\n'
  printf 'shell profile (for example ~/.zshrc) or current shell:\n'
  printf '  export PATH=%s:"$PATH"\n' "$(shell_quote "$bin_dir")"
  printf '\nDockAir requires the signed Apple Container system and the Docker CLI.\n'
  printf 'Both are provided separately. Apple runtime packages are not downloaded\n'
  printf 'by this installer; Docker CLI installation requires explicit approval.\n'
  printf 'For manual setup, check and start the container system before dockair:\n'
  printf '  container system status\n'
  printf '  container system start\n'
  printf '\nNote: building DockAir from source may download Swift package dependencies\n'
  printf '(SwiftPM).\n'
  printf '\nThen run:\n  dockair doctor\n  dockair start\n'
  [ "$receipt_present" != "1" ] || printf '\nThis replaced a previous install. If the gateway is running it may still\nuse the old binary; restart it to pick up the new one:\n  dockair stop\n  dockair start\n'
  setup_finish "$prefix" "$link_path"
  if ! setup_ready; then
    printf '\nDockAir is installed, but runtime setup is incomplete. Resolve the reported prerequisites and rerun this installer or dockair doctor.\n'
  fi
  exit 0
fi

# ---- Uninstall: remove only the owned link, current pointer, receipt and
# ---- the versions the receipt explicitly records. Nothing else is touched. ----
if [ "$receipt_present" = "0" ]; then
  printf 'nothing to uninstall: no DockAir install found under %s\n' "$prefix"
  exit 0
fi
printf 'Note: if the DockAir gateway is running it may still be using the\ninstalled binary. Stop it first (uninstall never starts or stops\nservices):\n  dockair stop\n\n'
if [ "$link_present" = "1" ] && [ -L "$link_path" ]; then
  rm -f "$link_path" || die "cannot remove '$link_path'"
  printf 'removed link:    %s\n' "$link_path"
fi
if [ "$current_present" = "1" ] && [ -L "$current_path" ]; then
  rm -f "$current_path" || die "cannot remove '$current_path'"
  printf 'removed current: %s\n' "$current_path"
fi
delete_version_dir "$owned_sha"
delete_version_dir "$owned_prev"
rm -f "$receipt_path" || die "cannot remove '$receipt_path'"
printf 'removed receipt: %s\n' "$receipt_path"
if ! rmdir "$libexec_root" 2>/dev/null && [ -e "$libexec_root" ]; then
  printf 'install.sh: warning: leaving %s in place (not empty)\n' "$libexec_root" >&2
fi
printf '\nuninstalled dockair from %s\n' "$prefix"
printf 'User data (for example ~/.dockair) and Docker/Apple runtime configuration were preserved.\n'
printf 'If you added an export PATH line for this prefix to a shell profile, remove it there.\n'
exit 0
