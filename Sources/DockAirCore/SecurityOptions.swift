import Foundation

/// Moby's `parseSecurityOpt` (daemon/daemon_unix.go) for `no-new-privileges`: bare, or with
/// `=` or `:` and a boolean. Returns whether it is enabled. Apple Container 1.7.1 cannot set
/// `NoNewPrivs` (its process configuration has no such field), so an enabled option is
/// accepted with a create warning. Seccomp, AppArmor and label options remain unsupported.
func noNewPrivileges(_ host: JSON) throws -> Bool {
    var enabled = false
    for option in host["SecurityOpt"].strings {
        if option == "no-new-privileges" {
            enabled = true
            continue
        }
        let separator: Character = option.contains("=") ? "=" : ":"
        let parts = option.split(separator: separator, maxSplits: 1, omittingEmptySubsequences: false)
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
