import Foundation

public struct ScanResult: Codable, Sendable {
    public var itemCount: Int
    public var changed: Bool
    public var complete: Bool
    public var warnings: [String]
    public var date: Date
}

/// Short, per-directory interprocess locks serialize listing+commit with
/// mutations. A whole-tree crawl never monopolizes the destination lock.
public final class DestinationEngine {
    public let destination: Destination
    public let catalogue: Catalogue
    private let storage: Storage
    let backend: RemoteBackend
    private var root: String?
    /// Lets tests stop at an exact point, as a crash would.
    var onBoundary: ((MutationBoundary) throws -> Void)?

    public init(destination: Destination, storage: Storage, backend: RemoteBackend) throws {
        self.destination = destination; self.storage = storage; self.backend = backend
        self.catalogue = try storage.catalogue(destination)
    }
    private func locked<T>(_ progress: Progress, _ body: () throws -> T) throws -> T {
        try storage.withLock(destination.id.uuidString, progress: progress) { try body() }
    }
    func absolute(_ path: String) throws -> String {
        try requireActiveConfiguration()
        if root == nil { root = try backend.canonicalRoot(destination.root) }
        return try RemotePath.absolute(root: root!, relative: path)
    }
    public func disconnect() { backend.disconnect(); root = nil }
    private func requireActiveConfiguration() throws {
        let current = try storage.destination(destination.id)
        guard !current.paused else { throw BackendError(.offline, "Syncing is paused. Resume this destination to connect.") }
        guard current.backend == destination.backend, current.root == destination.root,
              current.exclusions == destination.exclusions else {
            throw BackendError(.cancelled, "Destination settings changed. Refresh with the current configuration.")
        }
    }
    public func scan(progress: Progress = Progress(totalUnitCount: -1), minimumAge: TimeInterval = 0) throws -> ScanResult {
        try requireActiveConfiguration()
        backend.prepare(progress: progress)
        return try storage.withLock(destination.id.uuidString + "-scan", progress: progress) {
            if minimumAge > 0, let last = try catalogue.state("lastScan"), let time = Double(last), Date().timeIntervalSince1970 - time < minimumAge {
                if let encoded = try catalogue.state("lastScanResult"), let data = encoded.data(using: .utf8) {
                    var cached = try JSONDecoder().decode(ScanResult.self, from: data)
                    cached.changed = false; cached.itemCount = try catalogue.count(); return cached
                }
                return ScanResult(itemCount: try catalogue.count(), changed: false,
                                  complete: false, warnings: [], date: Date(timeIntervalSince1970: time))
            }
            return try performScan(progress: progress)
        }
    }
    private func performScan(progress: Progress) throws -> ScanResult {
        let start = try catalogue.anchor(), exclusions = Exclusions(destination.exclusions)
        var queue = [Node.rootID], position = 0, warnings = [String](), unsettled = Set<String>()
        while position < queue.count {
            if progress.isCancelled { throw BackendError(.cancelled, "Catalogue refresh cancelled.") }
            let id = queue[position]; position += 1
            do {
                try locked(progress) {
                    // Otherwise a renamed or created item would be catalogued
                    // as an unrelated one, losing its identity in Finder.
                    unsettled = try settleMutations(skipping: unsettled) { _ in false }
                    guard let parent = try catalogue.node(id) else { return }
                    try refresh(parent, exclusions: exclusions)
                    queue.append(contentsOf: try catalogue.children(parent.id).filter { $0.entry.kind == .directory }.map(\.id))
                }
                progress.completedUnitCount += 1
            } catch let error as BackendError where error.kind == .offline || error.kind == .cancelled || (position == 1 && (error.kind == .permission || error.kind == .notFound)) {
                disconnect(); throw error
            } catch {
                // Preserve an unreadable branch; never publish it as deleted.
                if warnings.count < 20 { warnings.append(error.localizedDescription) }
            }
        }
        let result = ScanResult(itemCount: try catalogue.count(), changed: try catalogue.anchor() != start,
                                complete: warnings.isEmpty, warnings: warnings, date: Date())
        try catalogue.transaction {
            try catalogue.setState("lastScan", String(result.date.timeIntervalSince1970))
            try catalogue.setState("lastScanResult", String(decoding: JSONEncoder().encode(result), as: UTF8.self))
            if result.complete { try catalogue.setState("initialScanComplete", "true") }
        }
        return result
    }
    /// Caller holds the destination lock, so listing and commit are atomic
    /// with respect to every other catalogue writer.
    func refresh(_ directory: Node, exclusions: Exclusions) throws {
        let unsettled = try unsettledTargets()
        let entries = try backend.list(absolute(directory.path)).filter {
            !$0.name.hasPrefix(RemotePath.stagingPrefix) && !unsettled.contains(RemotePath.append(directory.path, $0.name))
        }
        try catalogue.reconcile(parent: directory, entries: entries, exclusions: exclusions)
    }
    public func download(_ id: String, to url: URL, progress: Progress) throws -> Node {
        try requireActiveConfiguration()
        backend.prepare(progress: progress)
        guard let node = try catalogue.node(id) else { throw BackendError(.notFound, "Item not found in the offline catalogue.") }
        do {
            // Downloads use their own connection and need no catalogue writer
            // lock. A version check binds the returned metadata to the bytes.
            let path = try absolute(node.path), before = try backend.stat(path)
            try backend.download(path, to: url, progress: progress)
            let after = try backend.stat(path)
            guard before == after else { try? FileManager.default.removeItem(at: url); throw BackendError(.conflict, "The remote file changed during download.") }
            return try locked(progress) {
                guard var current = try catalogue.node(id), current.path == node.path else {
                    try? FileManager.default.removeItem(at: url)
                    throw BackendError(.conflict, "The item moved during download. Retry to use its current location.")
                }
                // Another operation may have published while this one waited
                // for the lock. Its metadata is newer than ours: keep it, and
                // return these bytes only if they are that same version.
                if current.entry != node.entry {
                    guard current.entry.version == after.version else {
                        try? FileManager.default.removeItem(at: url)
                        throw BackendError(.conflict, "A newer version was found during download. Retry to fetch it.")
                    }
                    return current
                }
                current.entry = after
                try catalogue.transaction { try catalogue.put(current) }
                return current
            }
        } catch { disconnect(); throw error }
    }
    func require(_ id: String) throws -> Node {
        guard let node = try catalogue.node(id) else { throw BackendError(.notFound, "Item not found.") }; return node
    }
    private func validate(_ path: String, kind: NodeKind) throws {
        guard !Exclusions(destination.exclusions).excludes(path, kind: kind) else {
            throw BackendError(.permission, "This directory is excluded from syncing. Change the destination's exclusions to include it.")
        }
    }
    private func verify(_ node: Node, version: Data?) throws {
        if let version, version != node.contentVersion { throw BackendError(.conflict, "This item has a newer remote version. Your local changes are retained.") }
        let current = try backend.stat(absolute(node.path))
        guard current.version == node.entry.version, current.kind == node.entry.kind else {
            var updated = node; updated.entry = current
            try catalogue.transaction { try catalogue.put(updated) }
            throw BackendError(.conflict, "This item changed remotely. Your local changes are retained.")
        }
    }
    private func occupant(parentID: String, name: String, except id: String?) throws -> Node? {
        let matches = try catalogue.children(parentID).filter {
            $0.id != id && $0.entry.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        return matches.first { Data($0.entry.name.utf8) == Data(name.utf8) } ?? matches.first
    }
    private func collision(parentID: String, name: String, except id: String? = nil) throws {
        if let item = try occupant(parentID: parentID, name: name, except: id) {
            throw BackendError(.collision, "An item with this name already exists.", collidingItem: item)
        }
    }
    /// The server can hold a name that no scan has seen yet. Catalogue that
    /// folder so the colliding item has a stable identity Finder can use. A
    /// listing reports the server's own spelling, unlike a stat of our path.
    private func identifyingCollision(in parent: Node, name: String, except id: String? = nil, _ body: () throws -> Node) throws -> Node {
        do { return try body() }
        catch let error as BackendError where error.kind == .collision && error.collidingItem == nil {
            // Failing to identify the item must not hide the collision itself.
            try? refresh(parent, exclusions: Exclusions(destination.exclusions))
            let item = try? occupant(parentID: parent.id, name: name, except: id)
            throw BackendError(.collision, error.message, collidingItem: item)
        }
    }
    public func create(parentID: String, name: String, kind: NodeKind, contents: URL?, creationID: String,
                       progress: Progress) throws -> Node {
        backend.prepare(progress: progress)
        return try locked(progress) {
            try requireActiveConfiguration()
            guard backend.capabilities.contains(.write) else { throw BackendError(.permission, "This destination is read-only.") }
            try RemotePath.validateName(name)
            let parent = try require(parentID), path = RemotePath.append(parent.path, name)
            guard parent.entry.kind == .directory else { throw BackendError(.invalid, "The parent must be a folder.") }
            try validate(path, kind: kind)
            try settleMutations { $0.creationID == creationID || $0.touches([path]) }
            // File Provider replays this same identifier after a crash. Reuse
            // a committed completion receipt rather than uploading it again.
            if let stored = try catalogue.state("create:" + creationID), let existing = try catalogue.node(stored),
               let node = try replayed(existing, contents: contents, progress: progress) { return node }
            try collision(parentID: parentID, name: name)
            var record = MutationRecord(kind: kind == .file ? .create : .createFolder, state: .ready, itemID: UUID().uuidString, parentID: parentID, target: path)
            record.creationID = creationID
            return try identifyingCollision(in: parent, name: name) {
                if kind == .directory { return try commit(record) { try backend.createDirectory(absolute(path)) } }
                guard let contents else { throw BackendError(.invalid, "The file has no contents to upload.") }
                return try publish(record, contents: contents, replacing: nil, progress: progress)
            }
        }
    }
    /// The creation already succeeded, but the local file may have been edited
    /// before File Provider repeated it. Never report bytes as saved that the
    /// server does not have. Nil if the file is gone and must be created again.
    private func replayed(_ existing: Node, contents: URL?, progress: Progress) throws -> Node? {
        guard let contents, let receipt = try catalogue.completedMutation(of: existing.id) else { return existing }
        let current = existing.entry.version == receipt.staged?.version
        if current, try Self.digest(of: contents, progress: progress) == receipt.digest { return existing }
        do {
            guard current else { throw BackendError(.conflict, "This item has a newer remote version.") }
            try verify(existing, version: nil)
        } catch let error as BackendError where error.kind == .notFound {
            try catalogue.transaction { try catalogue.removeTree(existing.id) }; return nil
        } catch let error as BackendError where error.kind == .conflict {
            throw BackendError(.collision, "Another version of this file was saved to the destination. Both versions are retained.",
                               collidingItem: try catalogue.node(existing.id))
        }
        return try replaceContents(of: existing, with: contents, progress: progress)
    }
    private func replaceContents(of node: Node, with contents: URL, progress: Progress) throws -> Node {
        let record = MutationRecord(kind: .replace, state: .ready, itemID: node.id, parentID: node.parentID, target: node.path, base: node.entry.version)
        return try publish(record, contents: contents, replacing: node.entry.version, progress: progress)
    }
    public func modify(id: String, version: Data?, name: String?, parentID: String?, contents: URL?,
                       tags: Data?, changeTags: Bool, favoriteRank: Int64?, changeFavorite: Bool,
                       lastUsed: Date?, changeLastUsed: Bool, progress: Progress) throws -> Node {
        backend.prepare(progress: progress)
        return try locked(progress) {
            var node = try require(id), version = version, contents = contents
            if contents != nil || name != nil || parentID != nil {
                try requireActiveConfiguration()
                let requested = try RemotePath.append(require(parentID ?? node.parentID).path, name ?? node.entry.name)
                try settleMutations { $0.itemID == id || $0.touches([node.path, requested]) }
                node = try require(id)
                if let receipt = try catalogue.completedMutation(of: id) {
                    if isUnacknowledged(receipt, version: version, node: node) {
                        version = node.contentVersion
                        if let pending = contents, try Self.digest(of: pending, progress: progress) == receipt.digest { contents = nil }
                    } else if version == node.contentVersion {
                        // Naming our result as its base acknowledges it.
                        try catalogue.transaction { try catalogue.forget(receipt) }
                    }
                }
                guard id != Node.rootID else { throw BackendError(.permission, "This item is read-only.") }
                if contents != nil, !backend.capabilities.contains(.write) { throw BackendError(.permission, "This destination cannot upload files.") }
                if (name != nil || parentID != nil), !backend.capabilities.contains(.move) { throw BackendError(.permission, "This destination cannot move items.") }
                try verify(node, version: version)
                let newName = name ?? node.entry.name, newParent = try require(parentID ?? node.parentID)
                try RemotePath.validateName(newName)
                guard newParent.entry.kind == .directory else { throw BackendError(.invalid, "The parent must be a folder.") }
                let newPath = RemotePath.append(newParent.path, newName)
                guard !newPath.hasPrefix(node.path + "/") else { throw BackendError(.invalid, "A folder cannot contain itself.") }
                try validate(newPath, kind: node.entry.kind)
                try collision(parentID: newParent.id, name: newName, except: id)
                if contents != nil, node.entry.kind != .file { throw BackendError(.invalid, "Cannot upload file contents to a folder.") }
                if newPath != node.path {
                    var record = MutationRecord(kind: contents == nil ? .move : .moveAndReplace, state: .ready, itemID: id,
                                                parentID: newParent.id, target: newPath, base: node.entry.version)
                    record.source = node.path
                    node = try identifyingCollision(in: newParent, name: newName, except: id) {
                        // Publish new bytes under their new extension first.
                        // Readers must never see new-format bytes under the
                        // old extension (or old bytes under the new one).
                        if let contents { return try publish(record, contents: contents, replacing: nil, progress: progress) }
                        return try commit(record) { try backend.move(absolute(node.path), to: absolute(newPath)) }
                    }
                } else if let contents {
                    node = try replaceContents(of: node, with: contents, progress: progress)
                }
            }
            if changeTags { node.tagData = tags }
            if changeFavorite { node.favoriteRank = favoriteRank }
            if changeLastUsed { node.lastUsed = lastUsed }
            try catalogue.transaction { try catalogue.put(node) }
            return node
        }
    }
    public func delete(id: String, version: Data?, progress: Progress = Progress(totalUnitCount: 1)) throws {
        backend.prepare(progress: progress)
        try locked(progress) {
            try requireActiveConfiguration()
            guard backend.capabilities.contains(.delete), id != Node.rootID else { throw BackendError(.permission, "This item cannot be deleted.") }
            try settleMutations { record in
                try record.itemID == id || (catalogue.node(id).map { record.touches([$0.path]) } ?? false)
            }
            guard let node = try catalogue.node(id) else { return } // idempotent replay
            // An interrupted deletion already passed these checks. Its missing
            // children and changed folder times are its own doing.
            let resuming = try catalogue.interruptedDeletion(of: id) != nil
            do {
                if resuming { _ = try backend.stat(absolute(node.path)) } else { try verify(node, version: version) }
            } catch let error as BackendError where error.kind == .notFound {
                try catalogue.transaction { try catalogue.removeTree(id) }; return
            }
            var plan = [Node]()
            func collect(_ item: Node) throws {
                if item.entry.kind == .directory {
                    let remote = Set(try backend.list(absolute(item.path)).map(\.name))
                    let local = try catalogue.children(item.id), names = Set(local.map { $0.entry.name })
                    guard remote == names || (resuming && remote.isSubset(of: names)) else {
                        throw BackendError(.conflict, "The folder has changed remotely. Refresh before deleting it.")
                    }
                    for child in local where remote.contains(child.entry.name) { try collect(child) }
                }
                if !(resuming && item.entry.kind == .directory) { try verify(item, version: item.contentVersion) }
                plan.append(item)
            }
            do {
                try collect(node)
                if node.entry.kind == .directory, !resuming {
                    let record = MutationRecord(kind: .delete, state: .deleting, itemID: id, parentID: node.parentID, target: node.path, base: node.entry.version)
                    try catalogue.transaction(durable: true) { try catalogue.journal(record) }
                }
                for item in plan {
                    if progress.isCancelled { throw BackendError(.cancelled, "Deletion cancelled.") }
                    // Deleting children changes their parent's directory
                    // mtime; files are rechecked, directories use safe RMDIR.
                    if item.entry.kind == .file { try verify(item, version: item.contentVersion) }
                    try backend.remove(absolute(item.path), kind: item.entry.kind)
                    try onBoundary?(.remoteCommitted)
                    // Record each step, so that a later failure cannot leave
                    // deleted children in the catalogue.
                    try catalogue.transaction { try catalogue.removeTree(item.id) }
                }
            } catch let error as BackendError where error.kind == .notFound && node.entry.kind == .directory {
                // Finder would read "not found" as the whole folder being gone.
                throw BackendError(.conflict, "The folder changed remotely while it was being deleted. Refresh, then delete it again.")
            }
            try onBoundary?(.locallyCommitted)
        }
    }
}
