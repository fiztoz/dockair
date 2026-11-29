import Foundation

/// The pod supervisor exposes only the optional debugger capability and the SDK's
/// explicit unconfined seccomp mode. Stock containers use their own option parser.
func validateEnginePodSecurity(_ host: JSON) throws {
    for cap in host["CapAdd"].strings where !["SYS_PTRACE", "CAP_SYS_PTRACE"].contains(cap.uppercased()) {
        throw unsupported("capability \(cap) in an Engine-managed pod")
    }
    for option in host["SecurityOpt"].strings where !["seccomp=unconfined", "seccomp:unconfined"].contains(option) {
        throw unsupported("security option \(option) in an Engine-managed pod")
    }
    if !host["CapDrop"].strings.isEmpty { throw unsupported("dropping capabilities in an Engine-managed pod") }
}

/// Moby's `parseSecurityOpt` (daemon/daemon_unix.go) for `no-new-privileges`: bare, or with
/// `=` or `:` and a boolean. Returns whether it is enabled. Apple Container 1.7.1 cannot set
/// `NoNewPrivs` (its process configuration has no such field), so an enabled option is
/// accepted with a create warning. Options that restate the stock guest are accepted: it uses
/// no SELinux process labels, installs no seccomp filter (`Seccomp: 0`) and its kernel has no
/// AppArmor. Dev Container images and Features for Go, Rust and C++ ask for exactly those.
/// Profiles DockAir cannot apply stay refused.
func noNewPrivileges(_ host: JSON) throws -> Bool {
    var enabled = false
    for option in host["SecurityOpt"].strings {
        if option == "no-new-privileges" {
            enabled = true
            continue
        }
        let separator: Character = option.contains("=") ? "=" : ":"
        let parts = option.split(separator: separator, maxSplits: 1, omittingEmptySubsequences: false)
        if [["label", "disable"], ["seccomp", "unconfined"], ["apparmor", "unconfined"]].contains(parts) {
            continue
        }
        guard parts.count == 2, parts[0] == "no-new-privileges" else { throw unsupported("security option \(option)") }
        // Go's `strconv.ParseBool`.
        switch parts[1] {
        case "1", "t", "T", "TRUE", "true", "True": enabled = true
        case "0", "f", "F", "FALSE", "false", "False": enabled = false
        default: throw invalid("invalid --security-opt 2: \"\(option)\"")
        }
    }
    return enabled
}

let noNewPrivilegesWarning =
    "Apple Container 1.7.1 does not enforce no-new-privileges; setuid programs can still gain privileges inside this container's VM"
