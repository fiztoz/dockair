import Testing

@testable import DockAirCore

@Test func dockerGroupAddAcceptsNumericGroups() throws {
    let host: JSON = ["GroupAdd": ["0", "4242", "4343", "04242", "2147483647"]]
    try validateCreate(["Image": "node:22-alpine", "User": "node", "HostConfig": host])
    #expect(try supplementalGroupIDs(host) == [0, 4242, 4343, 2_147_483_647])
    #expect(try supplementalGroupIDs([:]).isEmpty)
}

@Test func dockerGroupAddValidatesTypesRangeAndNames() {
    for (value, status) in [
        ("4242", 400), ([4242], 400), ([""], 400), (["-1"], 400), (["2147483648"], 400),
        (["4242", "staff"], 501),
    ] as [(JSON, Int)] {
        do {
            try validateCreate(["Image": "node:22-alpine", "HostConfig": ["GroupAdd": value]])
            Issue.record("accepted invalid or unsupported group list: \(value)")
        } catch let error as APIError {
            #expect(error.status == status)
        } catch {
            Issue.record("unexpected validation error: \(error)")
        }
    }
}
