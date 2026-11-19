import Foundation

/// Moby's image event selector is exact. Derive additional candidates from the
/// published event only; do not normalize the selector or consult today's image store.
struct EventImageFilter: Sendable {
    private let values: Set<Data>

    init(_ selectors: [String]?) {
        // Invalid references still match literally. String equality alone would
        // incorrectly equate canonically equivalent Unicode actor IDs/attributes.
        values = Set((selectors ?? []).map { Data($0.utf8) })
    }

    func includes(_ event: JSON) -> Bool {
        guard !values.isEmpty else { return true }
        let actor = event["Actor"]
        let id = actor["ID"].string
        let name = actor["Attributes"][event["Type"] == "image" ? "name" : "image"].string
        if values.contains(Data(id.utf8)) || values.contains(Data(name.utf8)) { return true }
        return matchesRepository(id) || matchesRepository(name)
    }

    private func matchesRepository(_ raw: String) -> Bool {
        guard let repository = eventFamiliarRepository(raw) else { return false }
        return values.contains(Data(repository.utf8))
    }
}

/// ParseNormalizedNamed + FamiliarName for event observations. No default tag:
/// e.g. "sha256:<hex>" is also a syntactically valid tagged name, "sha256".
func eventFamiliarRepository(_ raw: String) -> String? {
    // Max canonical name 255 + ':' + tag 128 + '@sha512:' + 128 hex,
    // plus the optional legacy 'index.' prefix which normalization removes.
    guard !raw.isEmpty, raw.utf8.prefix(527).count <= 526,
        raw.utf8.allSatisfy({ (33...126).contains($0) })
    else { return nil }
    var name = raw[...]
    if let at = name.firstIndex(of: "@") {
        let digest = name[name.index(after: at)...].split(
            separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard digest.count == 2 else { return nil }
        let length: Int
        switch digest[0] {
        case "sha256": length = 64
        case "sha384": length = 96
        case "sha512": length = 128
        default: return nil
        }
        guard digest[1].utf8.count == length,
            digest[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        name = name[..<at]
    }
    var domain = "docker.io"
    if let slash = name.firstIndex(of: "/") {
        let first = name[..<slash]
        if first.contains(".") || first.contains(":") || first == "localhost" || first != first.lowercased() {
            domain = first == "index.docker.io" ? "docker.io" : String(first)
            name = name[name.index(after: slash)...]
        }
    }
    let path = domain == "docker.io" && !name.contains("/") ? "library/" + name : String(name)
    let qualified = domain + "/" + path
    let repository = imageRepository(qualified)
    guard repository.utf8.count <= 255,
        qualified.range(of: imageNamePattern, options: .regularExpression) != nil
    else { return nil }
    guard domain == "docker.io" else { return repository }
    let familiar = repository.dropFirst(domain.count + 1)
    if familiar.hasPrefix("library/"), !familiar.dropFirst(8).contains("/") {
        return String(familiar.dropFirst(8))
    }
    return String(familiar)
}
