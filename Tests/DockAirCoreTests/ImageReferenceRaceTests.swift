import ContainerizationError
import Testing

@testable import DockAirCore

private actor Attempts {
    var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

@Test func imageReferenceRacesResolveAgainWithinABudget() async throws {
    let mismatch = ContainerizationError(.invalidState, message: "descriptor mismatch: expected A, got B")
    let resolved = Attempts()
    let value = try await retryingImageReferenceRace {
        if await resolved.next() < 3 { throw mismatch }
        return "resolved"
    }
    #expect(value == "resolved")
    #expect(await resolved.count == 3)
    let exhausted = Attempts()
    let error = await #expect(throws: ContainerizationError.self) {
        try await retryingImageReferenceRace(attempts: 2) {
            _ = await exhausted.next()
            throw mismatch
        }
    }
    #expect(error?.message == mismatch.message)
    #expect(await exhausted.count == 2)
    let others: [any Error] = [
        ContainerizationError(.invalidState, message: "container is stopping"),
        ContainerizationError(.notFound, message: "descriptor mismatch: expected A, got B"),
        APIError(409, "descriptor mismatch: expected A, got B"),
    ]
    for other in others {
        let single = Attempts()
        await #expect(throws: (any Error).self) {
            try await retryingImageReferenceRace {
                _ = await single.next()
                throw other
            }
        }
        #expect(await single.count == 1, "\(other)")
    }
}
