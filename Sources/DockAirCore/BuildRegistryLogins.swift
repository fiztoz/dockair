import ContainerizationOCI
import Foundation

/// An image to pull before a classic build, with the client's login if one is meant for it.
struct BuildPull: Sendable {
    /// What the builder asks Apple's image service for. That can find another image for `alpine` than for
    /// `docker.io/library/alpine:latest`.
    let name: String
    let reference: String
    let platform: String
    let login: DockerRegistryCredentials?
}

/// The registry logins a client sends with a classic build in `X-Registry-Config`.
///
/// Docker clients send every saved login, because the build may need any of them. Like Moby
/// (v26.1.0 daemon/images/image_builder.go:151 `pullForBuilder`), DockAir reads only the one that
/// belongs to an image's registry, so a login for another registry can neither fail a build nor
/// leave the gateway.
struct BuildRegistryLogins {
    private let logins: [String: JSON]
    var isEmpty: Bool { logins.isEmpty }

    init(_ request: Request) throws {
        guard try DockerRegistryCredentials.header(request) == nil else {
            throw unsupported("X-Registry-Auth for a build; Docker clients send X-Registry-Config")
        }
        guard let header = request.headers["x-registry-config"], !header.isEmpty else {
            logins = [:]
            return
        }
        switch try DockerRegistryCredentials.decodeHeader(header, limit: maxHeaderBytes) {
        case .object(let logins): self.logins = logins
        case .null: logins = [:]  // Docker's Go client sends this if the program gave it no logins.
        default: throw invalid("invalid registry configuration header")
        }
    }

    func login(for reference: String) throws -> DockerRegistryCredentials? {
        try entry(for: reference).map { try DockerRegistryCredentials.parse(.object($0)) } ?? nil
    }

    /// Moby's `ResolveAuthConfig` (v26.1.0 registry/auth.go:143). Docker Hub has one key. Another
    /// registry's key is its name, or an address with that host.
    private func entry(for reference: String) -> [String: JSON]? {
        guard let domain = try? Reference.parse(reference).domain else { return nil }
        func host(_ key: String) -> Substring? {
            key.replacing(/^https?:\/\//, with: "").split(separator: "/", omittingEmptySubsequences: false).first
        }
        let entry: JSON?
        if ["docker.io", "index.docker.io"].contains(domain) {
            entry = logins["https://index.docker.io/v1/"]
        } else {
            entry = logins[domain] ?? logins.sorted { $0.key < $1.key }.first { host($0.key) == domain[...] }?.value
        }
        guard case .object(var fields) = entry else { return nil }
        // The key chose the registry. The entry can repeat it in a form that is no registry address.
        fields = fields.filter { $0.key.lowercased() != "serveraddress" }
        fields["serveraddress"] = .string(domain)
        return fields
    }

    /// What to pull before Apple's builder starts. The builder asks Apple's image service for its
    /// images, and that service knows only its own logins, but it uses a stored image first.
    ///
    /// Empty if no image has a login: the builder then pulls by itself. With `refresh` (`--pull`) the
    /// builder would fetch every image again without the login, so DockAir pulls all of them.
    func pulls(for images: [BuildImage], refresh: Bool, runtime: any ContainerRuntime) async throws -> [BuildPull] {
        var pulls: [BuildPull] = []
        var seen: Set<BuildImage> = []
        for image in images where (refresh || !image.mounted) && seen.insert(image).inserted {
            // Each lookup asks Apple's service. The client may have left.
            try Task.checkCancellation()
            // The shim asks for an image as the Dockerfile names it, but BuildKit asks for a mounted one by its
            // full name (dockerfile2llb/convert.go `resolveBaseImage`).
            let name = image.mounted ? (try? canonicalImageReference(image.name)) ?? image.name : image.name
            // The builder reports a name or a platform that means nothing.
            guard let reference = try? runtime.normalizeImageReference(name),
                let platform = try? Platform(from: image.platform), refresh || entry(for: reference) != nil
            else { continue }
            // Like Moby, look for the image first: a stored one needs no login, not even a valid one.
            if !refresh, let stored = try? await runtime.image(reference), holds(stored, platform) { continue }
            pulls.append(
                BuildPull(
                    name: name, reference: reference, platform: image.platform, login: try login(for: reference)))
        }
        guard pulls.contains(where: { $0.login != nil }) else { return [] }
        return refresh ? pulls : pulls.filter { $0.login != nil }
    }

    private func holds(_ image: JSON, _ platform: Platform) -> Bool {
        image["variants"].array.map { $0["platform"] }.contains {
            let variant = $0["variant"].string
            return platform
                == Platform(
                    arch: $0["architecture"].string, os: $0["os"].string, variant: variant.isEmpty ? nil : variant)
        }
    }
}
