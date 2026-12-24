import CryptoKit
import Foundation

/// Points at which a crash leaves different evidence. Tests stop here.
enum MutationBoundary: CaseIterable { case journaled, staged, remoteCommitted, sourceRemoved, locallyCommitted }

/// Every caller holds the destination lock, so an unsettled record always
/// belongs to an operation that has ended, never to one in another process.
extension DestinationEngine {
    // MARK: Performing

    /// Uploads through the journal. The intent and the staged file's identity
    /// are durable before the request that publishes it.
    func publish(_ intent: MutationRecord, contents: URL, replacing version: String?, progress: Progress) throws -> Node {
        var record = intent
        record.state = .prepared
        record.staging = RemotePath.staging(beside: record.target)
        try catalogue.transaction { try catalogue.journal(record) }
        do {
            try onBoundary?(.journaled)
            try backend.upload(contents, to: absolute(record.target), replacing: version,
                               staging: absolute(record.staging!), progress: progress) { upload in
                record.state = .ready; record.staged = upload.entry; record.digest = upload.digest
                record.staged?.name = (record.target as NSString).lastPathComponent
                try catalogue.transaction(durable: true) { try catalogue.journal(record) }
                try onBoundary?(.staged)
            }
            try onBoundary?(.remoteCommitted)
        } catch {
            failed(record, error); throw error
        }
        return try complete(record)
    }
    /// A folder creation or a move, which has no staged content.
    func commit(_ record: MutationRecord, _ remote: () throws -> Void) throws -> Node {
        try catalogue.transaction(durable: true) { try catalogue.journal(record) }
        do {
            try onBoundary?(.staged)
            try remote()
            try onBoundary?(.remoteCommitted)
        } catch { failed(record, error); throw error }
        return try complete(record)
    }
    private func failed(_ record: MutationRecord, _ error: Error) {
        // Without a readable answer the outcome stays unknown, and the next
        // operation settles it over a new connection.
        guard let error = error as? BackendError, ![.offline, .cancelled, .invalid].contains(error.kind) else { return }
        // Backends report a collision only before they change anything.
        if error.kind == .collision { try? catalogue.transaction { try catalogue.forget(record) }; return }
        // The server refused, so whatever is at the target is not ours, even
        // if it looks the same. Only our staging file can be left.
        var refused = record; refused.state = .prepared
        try? catalogue.transaction { try catalogue.journal(refused) }
        try? settle(refused)
    }

    /// Finishes a mutation whose remote commit is proven.
    @discardableResult
    private func complete(_ record: MutationRecord) throws -> Node {
        if record.kind == .moveAndReplace { try removeSource(of: record) }
        let created = record.kind == .createFolder ? try backend.stat(absolute(record.target)) : record.staged
        let node = try catalogue.transaction(durable: true) { () -> Node in
            var node: Node
            switch record.kind {
            case .create, .createFolder:
                guard let entry = created else { throw BackendError(.internalError, "A completed upload has no recorded version.") }
                node = Node(id: record.itemID, parentID: record.parentID, path: record.target, entry: entry)
                // A listing may have found the item before this was settled.
                if let listed = try catalogue.atPath(record.target) {
                    if listed.entry.kind == entry.kind { node = listed; node.entry = entry }
                    else { try catalogue.removeTree(listed.id) }
                }
                if let creationID = record.creationID { try catalogue.setState("create:" + creationID, node.id) }
            case .replace:
                node = try require(record.itemID)
            case .move, .moveAndReplace:
                if let other = try catalogue.atPath(record.target), other.id != record.itemID { try catalogue.removeTree(other.id) }
                node = try catalogue.moveTree(record.itemID, to: record.target, parentID: record.parentID,
                                              name: (record.target as NSString).lastPathComponent)
            case .delete: throw BackendError(.internalError, "A deletion has no resulting item.")
            }
            // Report exactly the version these bytes produced. If someone has
            // already replaced it, the next listing must show that as a change.
            if let staged = record.staged { node.entry = staged }
            try catalogue.put(node)
            if record.staged == nil { try catalogue.forget(record) }
            else {
                var receipt = record
                receipt.state = .completed; receipt.itemID = node.id
                try catalogue.journal(receipt)
            }
            return node
        }
        try onBoundary?(.locallyCommitted)
        return node
    }
    /// The new name is published first, so failure here leaves both names.
    private func removeSource(of record: MutationRecord) throws {
        guard let source = record.source, let old = try entry(source) else { return }
        guard old.version == record.base, old.kind == .file else {
            // Both files hold bytes someone wrote. Keep and show both.
            try catalogue.transaction {
                if var node = try catalogue.node(record.itemID), node.entry.kind == old.kind { node.entry = old; try catalogue.put(node) }
                try catalogue.forget(record)
            }
            if let parent = try catalogue.node(record.parentID) { try? refresh(parent, exclusions: Exclusions(destination.exclusions)) }
            throw BackendError(.conflict, "Your changes were saved under the new name, but the original file also changed. Both files were kept.")
        }
        do { try backend.remove(absolute(source), kind: .file) }
        catch let error as BackendError where error.kind == .notFound {}
        catch let error as BackendError where error.kind != .offline && error.kind != .cancelled {
            throw BackendError(error.kind, "Your changes were saved under the new name, but the original file could not be removed. Both files were kept. " + error.message)
        }
        try onBoundary?(.sourceRemoved)
    }

    // MARK: Settling

    /// Resolves earlier mutations before anything depends on their outcome. A
    /// connection failure stops the caller. Any other failure stops it only if
    /// it involves the same item or paths, so one item cannot block the rest.
    /// Returns the records left unsettled, which a scan passes back as
    /// `skipping` rather than retrying them for every folder.
    @discardableResult
    func settleMutations(skipping: Set<String> = [], relevant: (MutationRecord) throws -> Bool) throws -> Set<String> {
        var unsettled = skipping
        for record in try catalogue.unsettledMutations() where !skipping.contains(record.id) {
            do { try settle(record) }
            catch let error as BackendError where error.kind != .offline && error.kind != .cancelled {
                if try relevant(record) { throw error }
                unsettled.insert(record.id)
            }
        }
        return unsettled
    }
    /// Published, but not yet catalogued under the item it belongs to.
    func unsettledTargets() throws -> Set<String> {
        Set(try catalogue.unsettledMutations().filter { $0.staged != nil }.map(\.target))
    }

    private func settle(_ record: MutationRecord) throws {
        // Removing our staging file also stops a request that the server may
        // still be working on from publishing it after we have looked.
        let removedStaging = try record.staging.map(removeStaging) ?? false
        guard record.state == .ready, try committed(record, removedStaging: removedStaging) else {
            // Not committed, or overwritten since. The ordinary version and
            // collision checks now decide, using what is on the server.
            try catalogue.transaction { try catalogue.forget(record) }
            return
        }
        try complete(record)
    }
    private func committed(_ record: MutationRecord, removedStaging: Bool) throws -> Bool {
        let creates = record.kind == .create || record.kind == .createFolder
        guard try catalogue.node(creates ? record.parentID : record.itemID) != nil else { return false }
        let current = try entry(record.target)
        switch record.kind {
        case .create, .moveAndReplace:
            // OpenSSH links the new name before it unlinks the staging file, so
            // the staging file may have survived a completed publication.
            return current?.kind == .file && current?.version == record.staged?.version
        case .replace:
            // An atomic replacement consumes the staging file. When old and new
            // versions look alike, assume the old one: uploading again is safe.
            return !removedStaging && current?.kind == .file && record.staged?.version != record.base
                && current?.version == record.staged?.version
        case .createFolder:
            // MKDIR leaves no proof of who ran it. An empty folder is the
            // requested result either way; one with contents may not be ours.
            return try current?.kind == .directory && backend.list(absolute(record.target)).isEmpty
        case .move:
            guard let source = record.source, try entry(source) == nil, let current else { return false }
            guard current.version == record.base, current.kind == (try require(record.itemID)).entry.kind else {
                // Kept until a listing shows where the item went.
                throw BackendError(.conflict, "An earlier move could not be confirmed. Refresh, then check both names on the server. Your local changes are retained.")
            }
            return true
        case .delete: return false
        }
    }
    private func removeStaging(_ path: String) throws -> Bool {
        do { try backend.remove(absolute(path), kind: .file); return true }
        catch let error as BackendError where error.kind == .notFound { return false }
    }
    /// Nil also for a symbolic link or special file, which is never ours.
    private func entry(_ path: String) throws -> RemoteEntry? {
        do { return try backend.stat(absolute(path)) }
        catch let error as BackendError where error.kind == .notFound || error.kind == .unsupported { return nil }
    }

    // MARK: Replays

    /// File Provider repeats a request when it never received our reply. Such a
    /// repeat still names the old version, and may carry newer local bytes.
    func isUnacknowledged(_ receipt: MutationRecord, version: Data?, node: Node) -> Bool {
        node.entry.version == receipt.staged?.version && receipt.base != nil && version == receipt.base.map { Data($0.utf8) }
    }
    static func digest(of url: URL, progress: Progress) throws -> Data {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            if progress.isCancelled { throw BackendError(.cancelled, "Operation cancelled.") }
            hash.update(data: data)
        }
        return Data(hash.finalize())
    }
}
