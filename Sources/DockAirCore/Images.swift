import Darwin
import Foundation

extension Gateway {
    func listImages(_ request: Request) async throws -> Response {
        let filters = try request.filters(["reference", "label", "dangling"])
        let images = try await runtime.images().filter { image in
            matches(filters["dangling"], { ["1", "true"].contains($0) == imageIsDangling(image) })
                && matches(filters["reference"], { fnmatch($0, image["configuration"]["name"].string, 0) == 0 })
                && matchesLabels((imageVariant(image) ?? .null)["config"]["config"]["Labels"], filters["label"])
        }
        return try Response(json: .array(images.map(imageSummary)))
    }
    func imageReference(_ reference: String) async throws -> String {
        try checkReference(reference)
        let digest = reference.hasPrefix("sha256:") ? String(reference.dropFirst(7)) : reference
        if (12...64).contains(digest.count) && digest.allSatisfy({ "0123456789abcdef".contains($0) }) {
            let images = try await runtime.images().filter {
                $0["configuration"]["descriptor"]["digest"].string.hasPrefix("sha256:" + digest)
            }
            let digests = Set(images.map { $0["configuration"]["descriptor"]["digest"].string })
            if digests.count > 1 { throw conflict("ambiguous image ID") }
            guard let image = images.first else { throw missing("image", reference) }
            return image["configuration"]["name"].string
        }
        return reference
    }
    func pullImage(_ request: Request) throws -> Response {
        try checkRegistryAuth(request)
        if !request.value("fromSrc").isEmpty { throw unsupported("image import; use container image load") }
        var ref = request.value("fromImage")
        let tag = request.value("tag")
        if !tag.isEmpty { ref += (tag.hasPrefix("sha256:") ? "@" : ":") + tag }
        try checkReference(ref)
        _ = try nativePlatform(request.value("platform"))
        let reference = ref
        let runtime = runtime
        return Response(contentType: "application/json") { output in
            do {
                try await output.json(["status": .string("Pulling \(reference) with Apple Container")])
                try await runtime.pull(reference, platform: request.value("platform")) { progress in
                    try? await output.json(progress.docker)
                }
                await self.emit("image", "pull", reference)
                try await output.json(["id": "image", "status": "Pull complete"])
                try await output.json(["status": .string("Downloaded \(reference)")])
            } catch {
                try? await output.json([
                    "error": .string(String(describing: error)),
                    "errorDetail": ["message": .string(String(describing: error))],
                ])
            }
        }
    }
    func imageRoute(_ request: Request, tail: String) async throws -> Response {
        var tail = tail
        var action = ""
        for suffix in ["/json", "/tag", "/push", "/get", "/history"] where tail.hasSuffix(suffix) {
            tail = String(tail.dropLast(suffix.count))
            action = String(suffix.dropFirst())
            break
        }
        if action == "get" {
            guard request.method == "GET" else { throw unsupported("image operation \(request.method) get") }
            // Validate the query before resolving the name to native work.
            return try await saveImages(request, name: tail)
        }
        if action == "history" {
            guard request.method == "GET" else { throw unsupported("image operation \(request.method) history") }
            return try await imageHistory(request, name: tail)
        }
        let ref = try await imageReference(tail)
        switch request.method + " " + action {
        case "GET json":
            return try Response(json: imageInspect(await runtime.image(ref), platform: request.value("platform")))
        case "POST tag":
            let target = request.value("repo") + ":" + (request.value("tag").isEmpty ? "latest" : request.value("tag"))
            try checkReference(request.value("repo"))
            try checkReference(target)
            try await runtime.tag(ref, target: target)
            emit("image", "tag", target)
            return Response(201)
        case "DELETE ":
            // Match Docker's in-use protection even though the native image API deletes by reference.
            let image = try await runtime.image(ref)
            let digest = image["configuration"]["descriptor"]["digest"].string
            if !request.flag("force"),
                try await runtime.containers().contains(where: {
                    $0["configuration"]["image"]["descriptor"]["digest"].string == digest
                })
            {
                throw conflict("image is in use by a container; use --force to remove its reference")
            }
            try await runtime.deleteImage(ref)
            emit("image", "delete", ref)
            return try Response(json: [["Untagged": .string(ref)]])
        case "POST push":
            try checkRegistryAuth(request)
            let tag = request.value("tag")
            let reference = tag.isEmpty ? ref : imageRepository(ref) + ":" + tag
            let runtime = runtime
            try checkReference(reference)
            return Response(contentType: "application/json") { output in
                do {
                    try await output.json(["status": .string("Pushing \(reference)")])
                    try await runtime.push(reference)
                    await self.emit("image", "push", reference)
                    try await output.json(["status": .string("Pushed \(reference)")])
                } catch {
                    try? await output.json([
                        "error": .string(String(describing: error)),
                        "errorDetail": ["message": .string(String(describing: error))],
                    ])
                }
            }
        default: throw unsupported("image operation \(request.method) \(action)")
        }
    }
}
