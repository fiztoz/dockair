import Foundation

/// Verify the exact stopped followers that the supervisor will retain while an owner VM is replaced.
/// A Compose create can stage a follower successor after it renames the new owner but before it starts it.
func replacementFollowers(
    owner: String, view: JSON, receipts: [String: JSON], candidate: JSON? = nil, selectedToStop: Set<String> = []
) throws -> [String: String] {
    let live = view["engineContainerIDs"].stringMap
    guard let current = live[owner], let project = receipts[current]?["project"].optionalString else {
        throw conflict("the current namespace owner is missing")
    }
    let names = view["replaceableOwnerGroups"][owner].strings
    guard !names.isEmpty || view["replaceableOwners"].strings.contains(owner) else {
        throw conflict("stop the owner's namespace followers before replacing its VM")
    }
    var followers: [String: String] = [:]
    for name in names {
        guard let id = live[name], let receipt = receipts[id], receipt["project"] == .string(project),
            receipt["service"] == .string(name),
            receipt["member"]["namespaceOwner"] == .string(owner), !receipt["removingFollower"].bool,
            candidate != nil || !receipt["removed"].bool,
            ["created", "exited"].contains(view["members"][name]["state"].string) || selectedToStop.contains(id)
        else { throw conflict("the owner's namespace followers must be stopped and identifiable") }
        followers[name] = id
    }
    guard selectedToStop.isEmpty || selectedToStop == Set(followers.values) else {
        throw conflict("select all services sharing this network namespace to recreate its owner")
    }
    if let candidate, candidate["ownerFollowers"].stringMap != followers {
        throw conflict("the owner's namespace followers changed during replacement")
    }
    for (id, row) in receipts
    where row["project"] == .string(project) && row["service"].string != owner
        && row["member"]["namespaceOwner"].string == owner
        && !row["removed"].bool && followers[row["service"].string] != id
    {
        guard let candidate, let previous = followers[row["service"].string], row["replaces"] == .string(previous),
            row["boundOwnerID"] == candidate["id"]
        else { throw conflict("finish the pending namespace follower change before replacing its owner") }
    }
    return followers
}
