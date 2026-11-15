import Containerization
import Foundation

/// The bounds DockAir accepts for a stop timeout, from the `t` query or `StopTimeout`.
let stopTimeoutRange: ClosedRange<Int64> = 0...3600

/// Moby validates `StopSignal` with `signal.ParseSignal` when the container is
/// created (v26.1.0 `daemon/container.go` line 252). Apple's parser accepts the
/// same spellings (any case, optional `SIG`, or a number), and its stop path
/// sends the stored signal when a request names none, so it must parse here.
/// Moby accepts any `StopTimeout`, with a negative value waiting forever;
/// DockAir keeps the bounds of its `t` query instead.
func validateStopSettings(_ q: JSON) throws {
    let signal = q["StopSignal"].string
    if !signal.isEmpty, (try? Containerization.Signal(signal)) == nil {
        throw invalid("invalid signal: \(signal)")
    }
    if q["StopTimeout"] != .null, !stopTimeoutRange.contains(q["StopTimeout"].int) {
        throw unsupported("stop timeouts outside \(stopTimeoutRange.lowerBound)–\(stopTimeoutRange.upperBound) seconds")
    }
}

/// Moby's stop and restart wait for the request's `t`, else the container's
/// `StopTimeout`, else 10 seconds (`container.StopTimeout`, `daemon/stop.go`).
func stopTimeout(_ request: Request, config: JSON) throws -> Int32 {
    let raw = request.value("t")
    let seconds = raw.isEmpty ? (config["StopTimeout"] == .null ? 10 : config["StopTimeout"].int) : Int64(raw)
    guard let seconds, stopTimeoutRange.contains(seconds) else {
        throw invalid("stop timeout must be 0–3600 seconds")
    }
    return Int32(seconds)
}
