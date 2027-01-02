import Foundation
import Testing

@testable import DockAirCore

@Suite struct KubernetesDashboardParsingTests {
    private let validUID: String = "11111111-1111-4111-8111-111111111111"

    private func podJSON(
        name: String = "web-0",
        uid: String? = "11111111-1111-4111-8111-111111111111",
        namespace: String = "default",
        phase: String = "Running",
        containers: [[String: String]] = [
            ["name": "app", "image": "nginx:1.27"],
            ["name": "sidecar", "image": "envoyproxy/envoy:v1.31"],
        ]
    ) -> [String: Any] {
        var metadata: [String: Any] = [
            "name": name,
            "namespace": namespace,
        ]
        if let uid {
            metadata["uid"] = uid
        }
        return [
            "kind": "Pod",
            "metadata": metadata,
            "spec": ["containers": containers],
            "status": ["phase": phase],
        ]
    }

    private func encodeList(_ items: Any) throws -> Data {
        let payload: [String: Any] = [
            "kind": "List",
            "items": items,
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    @Test func acceptsLongMirrorPodNamesButRejectsUnsafeComponents() throws {
        let mirror = "kube-controller-manager-dockair-k8s-" + validUID
        let data = try encodeList([podJSON(name: mirror)])
        let rows = try Kubernetes.DashboardRow.parse(data, kind: .pods, namespace: "default")
        #expect(rows.first?.name == mirror)
        for name in ["--help", "a/b", "foo..bar", "foo.-bar", String(repeating: "a", count: 254)] {
            let bad = try encodeList([podJSON(name: name)])
            #expect(throws: APIError.self) {
                try Kubernetes.DashboardRow.parse(bad, kind: .pods, namespace: "default")
            }
        }
        let longContainer = try encodeList([podJSON(containers: [["name": mirror]])])
        #expect(throws: APIError.self) {
            try Kubernetes.DashboardRow.parse(longContainer, kind: .pods, namespace: "default")
        }
    }

    @Test func parsesRunningPodAndContainerNames() throws {
        let data: Data = try encodeList([podJSON(uid: validUID)])
        let rows: [Kubernetes.DashboardRow] = try Kubernetes.DashboardRow.parse(
            data,
            kind: .pods,
            namespace: "default"
        )

        #expect(rows.count == 1)
        #expect(rows[0].name == "web-0")
        #expect(rows[0].namespace == "default")
        #expect(rows[0].status == "Running")
        #expect(rows[0].containers == ["app", "sidecar"])
    }

    @Test func rejectsNamespaceMismatch() throws {
        let data: Data = try encodeList([podJSON(uid: validUID, namespace: "kube-system")])

        #expect(throws: APIError.self) {
            _ = try Kubernetes.DashboardRow.parse(data, kind: .pods, namespace: "default")
        }
    }

    @Test func rejectsMissingUID() throws {
        let data: Data = try encodeList([podJSON(uid: nil)])

        #expect(throws: APIError.self) {
            _ = try Kubernetes.DashboardRow.parse(data, kind: .pods, namespace: "default")
        }
    }

    @Test func rejectsDuplicateUID() throws {
        let data: Data = try encodeList([
            podJSON(name: "web-0", uid: validUID),
            podJSON(name: "web-1", uid: validUID),
        ])

        #expect(throws: APIError.self) {
            _ = try Kubernetes.DashboardRow.parse(data, kind: .pods, namespace: "default")
        }
    }

    @Test func rejectsMalformedList() throws {
        let data: Data = try encodeList("not-an-array")

        #expect(throws: APIError.self) {
            _ = try Kubernetes.DashboardRow.parse(data, kind: .pods, namespace: "default")
        }
    }
}
