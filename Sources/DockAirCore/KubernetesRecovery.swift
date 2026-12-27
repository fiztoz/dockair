import ContainerResource
import Darwin
import Foundation

extension KubernetesRuntime {
    /// Apple updates the control plane's own kubelet config on an address change, not a
    /// separate worker's. Preserve all other fields (including credentials) inside the VM.
    static let updateWorkerServer = #"""
        set -eu
        file=/etc/kubernetes/kubelet.conf
        test -f "$file" && test ! -L "$file" || exit 41
        command -v awk >/dev/null || exit 42
        command -v mktemp >/dev/null || exit 43
        umask 077
        tmp=$(mktemp /etc/kubernetes/.dockair-worker.XXXXXX) || exit 44
        trap 'rm -f "$tmp"' EXIT
        awk -v allowed="$1" -v new="$2" '
            $1 == "server:" {
                if (++count != 1 || NF != 2) exit 45
                if (!index(" " allowed " ", " " $2 " ")) exit 46
                sub(/https:\/\/[^[:space:]]+/, new)
            }
            { print }
            END { if (count != 1) exit 47 }
        ' "$file" > "$tmp"
        # The receipt forgets the old address once this script succeeds. A power loss must not bring
        # that address back, so flush the new file before the rename and its directory after.
        sync "$tmp" || exit 48
        mv -f "$tmp" "$file" || exit 48
        sync /etc/kubernetes/ || exit 48
        # A previous attempt may have completed the rename but not the restart.
        # Apple allows exec before systemd's bus is available. Wait for the unit, not a fixed delay.
        attempts=0
        until [ "$(systemctl show -p LoadState --value kubelet 2>/dev/null)" = loaded ]; do
            attempts=$((attempts+1))
            [ "$attempts" -lt 20 ] || exit 49
            sleep 1
        done
        systemctl restart kubelet || exit 50
        """#
}

extension Kubernetes {
    /// A full restart spans two boots. Keep the wait for the API outside the store lock.
    /// Never contact the old address: DHCP may already have given it to a different VM.
    func resumeWorker(_ name: String, _ record: Record) async throws {
        let deadline = ContinuousClock.now + readyTimeout
        while true {
            try Task.checkCancellation()
            let live = try await runtime.inventory()
            guard record.owned(live), live.nodes[record.id]?.status == .running else {
                throw conflict("control plane stopped or changed during restart of \(name)")
            }
            if let ip = live.nodes[record.id]?.address, let server = apiServer(ip) {
                // The admin kubeconfig verifies the cluster CA and the new serving certificate.
                let ready = ["get", "--raw=/readyz", "--server=" + server]
                if (try? await runtime.kubectl(ready, nil, record.id, record.root)) == Data("ok".utf8) {
                    try await exclusive {
                        try await self.finishWorkerBoot(name, record, ip: ip, server: server)
                    }
                    return
                }
            }
            guard ContinuousClock.now < deadline else {
                throw APIError(504, "control plane API not ready; retry dockair k8s start \(name)")
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func apiServer(_ address: String) -> String? {
        var ip = in_addr()
        guard !address.contains("\0"), inet_pton(AF_INET, address, &ip) == 1 else { return nil }
        return "https://\(address):6443"
    }

    private func finishWorkerBoot(_ name: String, _ original: Record, ip: String, server: String) async throws {
        var records = try load()
        guard var record = records[name], record.uuid == original.uuid, record.identity == original.identity,
            record.controlAddress != nil
        else { throw conflict("cluster changed while starting \(name)") }
        guard var addresses = record.recoveryAddresses else { return }  // Another start finished.
        func checkedWorker() async throws -> RuntimeStatus {
            let live = try await runtime.inventory()
            guard record.owned(live), live.nodes[record.id]?.status == .running,
                live.nodes[record.id]?.address == ip, let status = live.nodes[record.workerID]?.status,
                status == .stopped || status == .running
            else { throw conflict("cluster changed during worker recovery for \(name)") }
            return status
        }

        _ = try await checkedWorker()
        // Journal the verified destination before either consumer can switch to it.
        if !addresses.contains(ip) {
            addresses.append(ip)
            record.recoveryAddresses = addresses
            records[name] = record
            try save(records)
        }
        let allowed = addresses.compactMap(apiServer)
        guard allowed.count == addresses.count else { throw conflict("invalid saved control-plane address") }
        if allowed.count > 1 {
            try await repairServiceProxy(record, server: server, allowedServers: allowed)
        }
        if try await checkedWorker() == .stopped {
            try await runtime.start(record.workerID)
        }
        if allowed.count > 1 {
            guard try await checkedWorker() == .running else { throw conflict("worker failed to boot") }
            try await runtime.updateWorker(record.workerID, record.root, allowed, server)
        }
        record.controlAddress = ip
        record.recoveryAddresses = nil
        records[name] = record
        try save(records)
    }
}
