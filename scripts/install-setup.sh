# Guided prerequisite setup for DockAir's installer: detect what is missing,
# report it, offer individually approved fixes, and (after the install) offer
# the PATH, gateway and Docker-context steps one at a time.
#
# This file is meant to be SOURCED from bash 3.2 (the stock macOS shell). It
# has no top-level side effects: only function definitions and default values
# for its input variables. Anything that runs a command, prompts the user or
# touches a file happens inside a function, and only after that function's own
# confirmation rules allow it. Every command that may legitimately fail is
# guarded, so sourcing is safe inside scripts that run with 'set -eu'.
#
# Public input variables (set by the sourcing script before calling):
#   setup_mode          auto | interactive | terminal | noninteractive
#                       (default auto)
#   setup_from_source   1 = build from this checkout, 0 = prebuilt binary
#                       (default 1)
#   uid                 current user id (id -u)
#
# Optional override (default matches the Makefile's DEVELOPER_DIR selection):
#   setup_xcode_developer   full-Xcode developer directory to prefer
#
# Public functions:
#   setup_detect    populate the readiness variables below (read-only probes)
#   setup_report    print statuses plus actionable next steps
#   setup_prepare   detect+report BEFORE any prompt, then perform only
#                   individually approved fixes, then detect+report again.
#                   Always returns 0, even when fixes are declined.
#   setup_ready     succeed iff build, runtime and Docker are all ready
#   setup_confirm TITLE MESSAGE
#                   succeed only on an explicit yes; the default is No
#   setup_finish PREFIX INSTALLED_BINARY
#                   offer the shell PATH step, then the gateway start, then
#                   the Docker context step, each on its own. Nothing is
#                   promised as ready when a step is declined.
#
# Readiness outputs of setup_detect:
#   setup_build_ready / setup_build_status / setup_build_detail
#   setup_runtime_ready / setup_runtime_status / setup_runtime_detail
#   setup_docker_ready / setup_docker_status / setup_docker_detail
#   setup_compose_status / setup_buildx_status   optional client plugins
#   setup_container_bin        absolute path of the compatible container CLI
#   setup_container_version    its version (e.g. 1.7.1)
#
# Statuses are exactly Ready, Missing, Incompatible and Stopped. Reports only
# carry statuses, versions, paths and commands; environment values (which may
# hold credentials) are never echoed.
#
# Confirmation rules:
#   noninteractive  never prompts, never acts
#   terminal        prompts on /dev/tty only, and only with a controlling tty
#   interactive     native dialog allowed even without a tty
#   auto            prompts only when stdin and stdout are ttys and CI is
#                   unset or "false"
#   A native dialog (osascript, title/prompt as argv to a static AppleScript,
#   default and cancel are both No) is preferred whenever osascript exists and
#   "launchctl print gui/$uid" succeeds. A cancelled or failing native dialog
#   is a refusal and never falls back to another prompt; the terminal prompt
#   is used only when the native dialog is unavailable, and it accepts only
#   the exact answers y and yes.

: "${setup_mode:=auto}"
: "${setup_from_source:=1}"
: "${setup_xcode_developer:=/Applications/Xcode.app/Contents/Developer}"

setup_build_ready=0
setup_build_status="Missing"
setup_build_detail=""
setup_runtime_ready=0
setup_runtime_status="Missing"
setup_runtime_detail=""
setup_docker_ready=0
setup_docker_status="Missing"
setup_docker_detail=""
setup_compose_status="Not checked"
setup_buildx_status="Not checked"
setup_container_bin=""
setup_container_version=""

# True when NAME is an executable on PATH.
_setup_have() {
  command -v "$1" >/dev/null 2>&1
}

# Echo the first N.N[.N] token found in the arguments; fail when none.
_setup_first_version() {
  local text="$*" word mid
  text=${text//[!0-9.]/ }
  for word in $text; do
    case $word in
      [0-9]*.[0-9]*)
        case ${word%%.*} in ''|*[!0-9]*) continue ;; esac
        mid=${word#*.}
        case ${mid%%.*} in ''|*[!0-9]*) continue ;; esac
        printf '%s\n' "$word"
        return 0
        ;;
    esac
  done
  return 1
}

# Single-quote a string so the result is safe to paste into any POSIX shell.
_setup_shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Echo the version from an explicit "Swift version X.Y[.Z]" token in the
# arguments; fail when there is no such token. Real toolchains print
# "swift-driver version: 1.127 Apple Swift version 6.2 (...)" where the first
# numeric token is the swift-driver version, so only the explicit
# "Swift version" token counts as the Swift version.
_setup_swift_version() {
  local out
  out=$(printf '%s\n' "$*" | sed -n 's/.*Swift version \([0-9][0-9]*\.[0-9][0-9]*\(\.[0-9][0-9]*\)\{0,1\}\).*/\1/p') || out=""
  out=${out%%$'\n'*}
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
  return 0
}

# True when $1 is exactly 1.7.N: three numeric components, minor 7.
_setup_container_version_ok() {
  local v=$1 major mid minor patch
  case $v in
    *.*.*)
      major=${v%%.*}
      mid=${v#*.}
      minor=${mid%%.*}
      patch=${v#*.*.}
      if [ "$major" = "1" ] && [ "$minor" = "7" ]; then
        case $patch in ''|*[!0-9]*) ;; *) return 0 ;; esac
      fi
      ;;
  esac
  return 1
}

# ---- Detection ----------------------------------------------------------

_setup_detect_build() {
  local dev swift_out v major mid minor
  if [ "${setup_from_source:-1}" != "1" ]; then
    setup_build_ready=1
    setup_build_status="Ready"
    setup_build_detail="prebuilt binary: no build toolchain needed"
    return 0
  fi
  if ! _setup_have make; then
    setup_build_status="Missing"
    setup_build_detail="make not found; install Xcode from https://developer.apple.com/xcode/"
    return 0
  fi
  if ! _setup_have xcrun; then
    setup_build_status="Missing"
    setup_build_detail="xcrun not found; install Xcode from https://developer.apple.com/xcode/"
    return 0
  fi
  # Same DEVELOPER_DIR selection as the Makefile: honor a preset, prefer a
  # full Xcode install, otherwise ask xcode-select.
  dev=${DEVELOPER_DIR:-}
  if [ -z "$dev" ]; then
    if [ -d "$setup_xcode_developer" ]; then
      dev=$setup_xcode_developer
    elif _setup_have xcode-select; then
      dev=$(xcode-select -p) || dev=""
    fi
  fi
  swift_out=$(DEVELOPER_DIR="$dev" xcrun swift --version) || swift_out=""
  v=$(_setup_swift_version "$swift_out") || v=""
  if [ -z "$v" ]; then
    setup_build_status="Incompatible"
    setup_build_detail="no usable Swift toolchain found; install Xcode with Swift 6.2 or newer from https://developer.apple.com/xcode/"
    return 0
  fi
  major=${v%%.*}
  mid=${v#*.}
  minor=${mid%%.*}
  case "$major$minor" in ''|*[!0-9]*)
    setup_build_status="Incompatible"
    setup_build_detail="cannot parse the Swift version; install Xcode with Swift 6.2 or newer from https://developer.apple.com/xcode/"
    return 0
    ;;
  esac
  if [ "$((10#$major))" -gt 6 ] || { [ "$((10#$major))" -eq 6 ] && [ "$((10#$minor))" -ge 2 ]; }; then
    setup_build_ready=1
    setup_build_status="Ready"
    setup_build_detail="Swift $v via xcrun"
  else
    setup_build_status="Incompatible"
    setup_build_detail="Swift $v found; DockAir needs Swift 6.2 or newer (https://developer.apple.com/xcode/)"
  fi
  return 0
}

_setup_detect_runtime() {
  local ver_out v state server_v line prev status_out rc
  setup_container_bin=""
  setup_container_version=""
  if ! _setup_have container; then
    setup_runtime_status="Missing"
    setup_runtime_detail="container CLI not found; install Apple Container 1.7.x from https://github.com/apple/container/releases/tag/1.7.1"
    return 0
  fi
  setup_container_bin=$(command -v container) || setup_container_bin=""
  ver_out=$(container --version) || ver_out=""
  v=$(_setup_first_version "$ver_out") || v=""
  if [ -z "$v" ]; then
    setup_runtime_status="Incompatible"
    setup_runtime_detail="container --version reported no usable version; DockAir requires Apple Container 1.7.x (https://github.com/apple/container/releases/tag/1.7.1)"
    return 0
  fi
  setup_container_version=$v
  # Only 1.7.N is supported: exactly two dots, minor 7, all-digit patch.
  if ! _setup_container_version_ok "$v"; then
    setup_runtime_status="Incompatible"
    setup_runtime_detail="container $v found; DockAir requires Apple Container 1.7.x (https://github.com/apple/container/releases/tag/1.7.1)"
    return 0
  fi
  # Readiness is only probed after the CLI version is known compatible. The
  # running service must also report a supported server.version: a mismatched
  # (or, while running, missing) server version is Incompatible, never
  # Stopped, so an incompatible service is never offered a start.
  rc=0
  status_out=$(container system status) || rc=$?
  state=""
  server_v=""
  prev=""
  for line in $status_out; do
    if [ -z "$state" ] && [ "$prev" = "status" ]; then state=$line; fi
    if [ -z "$server_v" ] && [ "$prev" = "server.version" ]; then server_v=$line; fi
    prev=$line
  done
  if [ -n "$server_v" ] && ! _setup_container_version_ok "$server_v"; then
    setup_runtime_status="Incompatible"
    setup_runtime_detail="container $v CLI found but its service reports server version $server_v; DockAir requires Apple Container 1.7.x (https://github.com/apple/container/releases/tag/1.7.1)"
    return 0
  fi
  if [ "$rc" = "0" ] && [ "$state" = "running" ]; then
    if [ -z "$server_v" ]; then
      setup_runtime_status="Incompatible"
      setup_runtime_detail="container $v CLI found but its service did not report a server version; DockAir requires Apple Container 1.7.x (https://github.com/apple/container/releases/tag/1.7.1)"
      return 0
    fi
    setup_runtime_ready=1
    setup_runtime_status="Ready"
    setup_runtime_detail="Apple Container $v"
  else
    setup_runtime_status="Stopped"
    setup_runtime_detail="Apple Container $v is installed but its service is not running; start it with: container system start --disable-kernel-install --timeout 30"
  fi
  return 0
}

_setup_detect_docker() {
  if ! _setup_have docker; then
    setup_docker_status="Missing"
    setup_docker_detail="docker CLI not found; install it (for example 'brew install docker' if you use Homebrew) or install the Docker CLI manually"
    return 0
  fi
  if docker --version >/dev/null; then
    setup_docker_ready=1
    setup_docker_status="Ready"
    setup_docker_detail="docker CLI found"
  else
    setup_docker_status="Incompatible"
    setup_docker_detail="docker --version failed; reinstall the Docker CLI"
  fi
  return 0
}

# Plugin discovery follows the caller's Docker CLI configuration. Version commands
# work before an engine starts. Keep plugin diagnostics out of setup_ready so a
# developer using only the Engine API can still install and run the gateway.
_setup_plugin_status() {
  if [ "$setup_docker_ready" != 1 ]; then
    printf '%s\n' 'Not checked (Docker CLI unavailable)'
  elif docker "$1" version >/dev/null 2>&1; then
    printf '%s\n' 'Ready'
  else
    printf "Unavailable (run 'docker %s version' and see docs/INSTALLATION.md for plugin setup)\n" "$1"
  fi
}

setup_detect() {
  setup_build_ready=0
  setup_build_status="Missing"
  setup_build_detail=""
  setup_runtime_ready=0
  setup_runtime_status="Missing"
  setup_runtime_detail=""
  setup_docker_ready=0
  setup_docker_status="Missing"
  setup_docker_detail=""
  _setup_detect_build
  _setup_detect_runtime
  _setup_detect_docker
  setup_compose_status=$(_setup_plugin_status compose)
  setup_buildx_status=$(_setup_plugin_status buildx)
  return 0
}

setup_report() {
  printf 'DockAir setup prerequisites:\n'
  printf '  build toolchain: %s (%s)\n' "$setup_build_status" "$setup_build_detail"
  printf '  Apple Container: %s (%s)\n' "$setup_runtime_status" "$setup_runtime_detail"
  printf '  Docker CLI:      %s (%s)\n' "$setup_docker_status" "$setup_docker_detail"
  printf '  Compose plugin:  %s\n' "$setup_compose_status"
  printf '  Buildx plugin:   %s\n' "$setup_buildx_status"
  return 0
}

# ---- Confirmation -------------------------------------------------------

setup_confirm() {
  case ${setup_mode:-auto} in
    noninteractive) return 1 ;;
    terminal)
      if _setup_confirm_tty "$1" "$2"; then return 0; fi
      return 1
      ;;
    interactive) ;;
    auto)
      if [ ! -t 0 ] || [ ! -t 1 ]; then return 1; fi
      case ${CI:-} in ''|false) ;; *) return 1 ;; esac
      ;;
    *) return 1 ;;
  esac
  if _setup_native_available; then
    # A cancelled or failing native dialog is a refusal; never re-prompt.
    if _setup_confirm_native "$1" "$2"; then return 0; fi
    return 1
  fi
  if _setup_confirm_tty "$1" "$2"; then return 0; fi
  return 1
}

_setup_native_available() {
  # Do not send an ordinary SSH install's prompts to an unattended desktop.
  if [ "${setup_mode:-auto}" = "auto" ] && [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ]; then
    return 1
  fi
  _setup_have osascript || return 1
  _setup_have launchctl || return 1
  case ${uid:-} in ''|*[!0-9]*) return 1 ;; esac
  launchctl print "gui/${uid}" >/dev/null || return 1
  return 0
}

_setup_confirm_native() {
  local answer
  # Title and prompt travel as argv to a static AppleScript, so they can never
  # be interpreted as script source. Both the default button and the cancel
  # button are No: only an explicit Yes click succeeds.
  answer=$(osascript - "$1" "$2" <<'APPLESCRIPT'
on run argv
  set reply to display dialog (item 2 of argv) with title (item 1 of argv) buttons {"No", "Yes"} default button "No" cancel button "No" giving up after 120
  if gave up of reply then return "No"
  return button returned of reply
end run
APPLESCRIPT
) || return 1
  [ "$answer" = "Yes" ] || return 1
  return 0
}

_setup_confirm_tty() {
  local answer=""
  # /dev/tty only, and only when a controlling terminal exists. The strict
  # answers are exactly y and yes; everything else, including an empty reply,
  # is a No.
  if ! { printf '%s\n%s [y/N] ' "$1" "$2" >/dev/tty && IFS= read -r answer </dev/tty; } 2>/dev/null; then
    return 1
  fi
  case $answer in y|yes) return 0 ;; esac
  return 1
}

# ---- Guided setup -------------------------------------------------------

setup_prepare() {
  setup_detect
  setup_report
  # Every fix is offered on its own; a declined fix simply does not happen.
  case $setup_runtime_status in
    Missing|Incompatible)
      if setup_confirm "Apple Container 1.7.x required" \
        "DockAir needs the signed Apple Container 1.7.x CLI. Open https://github.com/apple/container/releases/tag/1.7.1 in your browser? Nothing is downloaded or installed automatically; rerun setup after installing."; then
        if _setup_have open && open "https://github.com/apple/container/releases/tag/1.7.1"; then
          printf 'setup: opened https://github.com/apple/container/releases/tag/1.7.1 in your browser; install Apple Container 1.7.x there, then rerun this setup.\n'
        else
          printf 'setup: could not open a browser; visit https://github.com/apple/container/releases/tag/1.7.1 manually, install Apple Container 1.7.x there, then rerun this setup.\n'
        fi
      fi
      ;;
    Stopped)
      if setup_confirm "Start the Apple Container service" \
        "Apple Container $setup_container_version is installed but its service is not running. Start it with 'container system start --disable-kernel-install --timeout 30'? This performs no kernel download and no reset."; then
        container system start --disable-kernel-install --timeout 30 || true
        setup_detect # recheck after the approved action
      fi
      ;;
  esac
  if [ "$setup_docker_status" = "Missing" ] && _setup_have brew; then
    if setup_confirm "Install the Docker CLI" \
      "Run 'brew install docker' to install the Docker CLI and its dependencies? Homebrew downloads from the network and may also update Homebrew itself; this setup never bootstraps or updates Homebrew automatically and sudo is never used."; then
      brew install docker || true
      setup_detect # recheck after the approved action
    fi
  fi
  if [ "${setup_from_source:-1}" = "1" ] && [ "$setup_build_ready" != "1" ]; then
    if setup_confirm "Xcode required" \
      "Building DockAir from this checkout needs Xcode with Swift 6.2 or newer. Open https://developer.apple.com/xcode/ in your browser? Nothing is installed automatically."; then
      if _setup_have open && open "https://developer.apple.com/xcode/"; then
        printf 'setup: opened https://developer.apple.com/xcode/ in your browser; install Xcode with Swift 6.2+, then rerun this setup.\n'
      else
        printf 'setup: could not open a browser; visit https://developer.apple.com/xcode/ manually, install Xcode with Swift 6.2+, then rerun this setup.\n'
      fi
    fi
  fi
  setup_detect
  setup_report
  return 0
}

setup_ready() {
  [ "${setup_build_ready:-0}" = "1" ] &&
    [ "${setup_runtime_ready:-0}" = "1" ] &&
    [ "${setup_docker_ready:-0}" = "1" ]
}

# ---- Post-install steps -------------------------------------------------

# True when $1 is an exact PATH segment (not a prefix of one).
_setup_path_has() {
  local rest=${PATH:-} seg last=""
  while :; do
    case $rest in
      *:*) seg=${rest%%:*}; rest=${rest#*:} ;;
      *) seg=$rest; rest=; last=1 ;;
    esac
    [ "$seg" = "$1" ] && return 0
    [ -n "$last" ] && return 1
  done
}

# Append a marked PATH export block to $1 once. Refuses symlinked or foreign
# files; never rewrites or removes existing content. The edit is a single
# temp-file write plus one rename, with a unique private backup of the current
# file kept first (its path is left in setup_profile_backup and the backup
# survives any later edit failure). Returns 0 when the block was added, 2 when
# the exact intended complete block was already present (idempotence) and 1 on
# refusal or failure. Marker lines without the exact intended complete block
# are a conflict: refused with manual guidance, never edited and never
# reported as added.
_setup_profile_add() {
  local profile=$1 bin=$2 content block tmp mode owner
  setup_profile_backup=""
  [ -n "${HOME:-}" ] && [ -d "$HOME" ] || return 1
  if [ -L "$HOME" ]; then
    printf 'setup: refusing: %s is a symlink\n' "$HOME"
    return 1
  fi
  if [ -L "$profile" ]; then
    printf 'setup: refusing: %s is a symlink\n' "$profile"
    return 1
  fi
  if [ -e "$profile" ]; then
    if [ ! -f "$profile" ]; then
      printf 'setup: refusing: %s is not a regular file\n' "$profile"
      return 1
    fi
    owner=$(stat -f %u "$profile") || return 1
    if [ "$owner" != "${uid:-}" ]; then
      printf 'setup: refusing: %s is not owned by the current user\n' "$profile"
      return 1
    fi
  fi
  # Marker idempotency: only the exact intended complete block counts.
  content=$(cat "$profile" 2>/dev/null) || content=""
  block=$(printf '# >>> dockair setup: PATH >>>\nexport PATH=%s:"$PATH"\n# <<< dockair setup: PATH <<<' "$(_setup_shell_quote "$bin")")
  case $content in
    *"$block"*)
      return 2
      ;;
  esac
  case $content in
    *"# >>> dockair setup: PATH >>>"*|*"# <<< dockair setup: PATH <<<"*)
      printf 'setup: refusing: %s carries dockair PATH marker lines but not the expected complete block; fix it manually to exactly:\n%s\n' "$profile" "$block"
      return 1
      ;;
  esac
  # Unique, private backup of the current file before any change. mktemp
  # never overwrites or moves anything, so earlier backups and any existing
  # files or directories at similar names are always kept; the new backup
  # also survives a later edit failure.
  if [ -e "$profile" ]; then
    tmp=$(mktemp "${profile}.dockair-backup.XXXXXX") || return 1
    if cat "$profile" >"$tmp" && chmod 600 "$tmp"; then
      setup_profile_backup=$tmp
    else
      rm -f "$tmp"
      return 1
    fi
  fi
  # Atomic append: one temp file, one rename. Existing bytes are preserved
  # exactly; a separator newline is added only when the file lacks one.
  tmp=$(mktemp "$HOME/.dockair-profile.XXXXXX") || return 1
  if [ -f "$profile" ]; then
    if ! cat "$profile" >"$tmp"; then rm -f "$tmp"; return 1; fi
    if [ -s "$profile" ] && [ -n "$(tail -c 1 "$profile")" ]; then
      printf '\n' >>"$tmp" || { rm -f "$tmp"; return 1; }
    fi
    mode=$(stat -f %Lp "$profile" 2>/dev/null) || mode=""
  else
    mode=600
  fi
  if ! printf '# >>> dockair setup: PATH >>>\nexport PATH=%s:"$PATH"\n# <<< dockair setup: PATH <<<\n' \
    "$(_setup_shell_quote "$bin")" >>"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod "${mode:-600}" "$tmp" || { rm -f "$tmp"; return 1; }
  if ! mv -f "$tmp" "$profile"; then rm -f "$tmp"; return 1; fi
  return 0
}

_setup_finish_path() {
  local bin=$1/bin profile quote result=0
  quote=$(_setup_shell_quote "$bin")
  if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
    printf 'setup: HOME is not a directory; add the bin directory to PATH yourself:\n  export PATH=%s:"$PATH"\n' "$quote"
    return 0
  fi
  if _setup_path_has "$bin"; then
    printf 'setup: %s is already on PATH; shell profile unchanged.\n' "$bin"
    return 0
  fi
  case ${SHELL:-} in
    */zsh|zsh) profile=$HOME/.zshrc ;;
    */bash|bash) profile=$HOME/.bash_profile ;;
    *)
      printf 'setup: unsupported shell (%s); add the bin directory to PATH yourself:\n  export PATH=%s:"$PATH"\n' "${SHELL:-unset}" "$quote"
      return 0
      ;;
  esac
  if ! setup_confirm "Add dockair to your PATH" \
    "Add $bin to PATH in $profile? This takes effect in new terminals only; this setup never sources your profile."; then
    printf 'setup: PATH change declined; add it yourself in %s:\n  export PATH=%s:"$PATH"\n' "$profile" "$quote"
    return 0
  fi
  _setup_profile_add "$profile" "$bin" || result=$?
  case $result in
    0)
      if [ -n "$setup_profile_backup" ]; then
        printf 'setup: added %s to PATH in %s (backup: %s). Open a new terminal to use dockair; this setup never sources your profile.\n' "$bin" "$profile" "$setup_profile_backup"
      else
        printf 'setup: added %s to PATH in %s. Open a new terminal to use dockair; this setup never sources your profile.\n' "$bin" "$profile"
      fi
      ;;
    2)
      printf 'setup: PATH block already present in %s; profile unchanged.\n' "$profile"
      ;;
    *)
      printf 'setup: could not edit %s; add it yourself:\n  export PATH=%s:"$PATH"\n' "$profile" "$quote"
      ;;
  esac
  return 0
}

# Run the installed binary without ambient DOCKAIR_* redirection.
_setup_gateway_run() {
  (
    unset DOCKAIR_HOME DOCKAIR_SOCKET DOCKAIR_CONTAINER DOCKAIR_INIT_IMAGE DOCKAIR_BUILDKIT_SOCKET
    "$@"
  )
}

_setup_gateway_ready() {
  _setup_gateway_run "$1" status --data-dir "$HOME/.dockair" --socket "$HOME/.dockair/docker.sock" >/dev/null 2>&1
}

_setup_finish_gateway() {
  local installed=$1
  if [ "${setup_runtime_ready:-0}" != "1" ]; then
    printf 'setup: gateway not started (Apple Container runtime is not ready).\n'
    return 0
  fi
  case $installed in
    /*) ;;
    *)
      printf 'setup: gateway not started (installed binary path is not absolute).\n'
      return 0
      ;;
  esac
  if [ ! -x "$installed" ]; then
    printf 'setup: gateway not started (%s is not executable).\n' "$installed"
    return 0
  fi
  if [ -z "$setup_container_bin" ]; then
    printf 'setup: gateway not started (no compatible container CLI resolved).\n'
    return 0
  fi
  if _setup_gateway_ready "$installed"; then
    printf 'setup: gateway already running; nothing was changed.\n'
    return 0
  fi
  if ! setup_confirm "Start the DockAir gateway" \
    "Start the DockAir gateway now ($installed) with data directory $HOME/.dockair?"; then
    printf 'setup: gateway start declined; start it later with: dockair start\n'
    return 0
  fi
  # Explicit flags on every call keep ambient DOCKAIR_* from redirecting it.
  if _setup_gateway_run "$installed" start --data-dir "$HOME/.dockair" \
    --socket "$HOME/.dockair/docker.sock" --container-bin "$setup_container_bin"; then
    printf 'setup: gateway started.\n'
  else
    printf 'setup: the gateway did not start; see %s/daemon.log and run: dockair doctor\n' "$HOME/.dockair"
  fi
  return 0
}

# Docker commands run with the selection/TLS/API environment cleared and the
# config directory passed explicitly, so a custom DOCKER_CONFIG is preserved
# without ever echoing any DOCKER_* value.
_setup_docker() {
  local config=${DOCKER_CONFIG:-${HOME:-}/.docker}
  (
    unset DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_API_VERSION
    docker --config "$config" "$@"
  )
}

_setup_finish_context() {
  local expected existing warning=""
  if [ "${setup_mode:-auto}" = "noninteractive" ]; then
    printf 'setup: Docker context declined; nothing was created or changed. DOCKER_HOST or DOCKER_CONTEXT in your environment select the daemon instead, and this setup never edits your shell environment.\n'
    return 0
  fi
  if [ "${setup_docker_ready:-0}" != "1" ]; then
    printf 'setup: Docker context unchanged (Docker CLI is not ready).\n'
    return 0
  fi
  if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
    printf 'setup: Docker context unchanged (HOME is not a directory).\n'
    return 0
  fi
  expected="unix://$HOME/.dockair/docker.sock"
  if ! _setup_gateway_ready "$1"; then
    warning=" The DockAir gateway is not ready. Docker commands using this context will fail until you start it with dockair start."
  fi
  # Inspect first (read-only) so the consent names the exact action and a
  # mismatched existing context is never repointed. The inspect result is an
  # untrusted endpoint that may carry credentials, and raw CLI errors may
  # echo it: neither is ever printed.
  existing=$(_setup_docker context inspect dockair --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || existing=""
  if [ -n "$existing" ] && [ "$existing" != "$expected" ]; then
    printf 'setup: a Docker context named dockair already exists but points elsewhere; it was left unchanged.\n'
    return 0
  fi
  if [ -n "$existing" ]; then
    if ! setup_confirm "Select the DockAir Docker context" \
      "Select the existing Docker context 'dockair' ($expected)? Selecting it changes which daemon your docker commands use.$warning DOCKER_HOST or DOCKER_CONTEXT in your environment always override this selection, and this setup never edits your shell environment."; then
      printf 'setup: Docker context declined; nothing was created or changed. DOCKER_HOST or DOCKER_CONTEXT in your environment select the daemon instead, and this setup never edits your shell environment.\n'
      return 0
    fi
    if _setup_docker context use dockair 2>/dev/null; then
      printf 'setup: selected the existing Docker context dockair.\n'
    else
      printf 'setup: failed to select the Docker context dockair.\n'
    fi
    return 0
  fi
  if ! setup_confirm "Create the DockAir Docker context" \
    "Create and select a Docker context named 'dockair' pointing at $expected? Selecting it changes which daemon your docker commands use.$warning DOCKER_HOST or DOCKER_CONTEXT in your environment always override this selection, and this setup never edits your shell environment."; then
    printf 'setup: Docker context declined; nothing was created or changed. DOCKER_HOST or DOCKER_CONTEXT in your environment select the daemon instead, and this setup never edits your shell environment.\n'
    return 0
  fi
  if _setup_docker context create dockair --description "DockAir Swift gateway" --docker "host=unix://$HOME/.dockair/docker.sock" 2>/dev/null &&
    _setup_docker context use dockair 2>/dev/null; then
    printf 'setup: created and selected the Docker context dockair. DOCKER_HOST or DOCKER_CONTEXT in your environment override this selection, and this setup never edits your shell environment.\n'
  else
    printf 'setup: failed to create or select the Docker context dockair.\n'
  fi
  return 0
}

setup_finish() {
  local prefix=${1-} installed=${2-}
  if [ -z "$prefix" ]; then
    printf 'setup: no install prefix given.\n'
    return 1
  fi
  setup_detect
  _setup_finish_path "$prefix"
  _setup_finish_gateway "$installed"
  _setup_finish_context "$installed"
  printf 'setup: finished. Run "dockair doctor" to check the result.\n'
  return 0
}
