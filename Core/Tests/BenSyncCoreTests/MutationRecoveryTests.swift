import Foundation
import Testing
@testable import BenSyncCore

private struct Crash: Error {}

/// Stops an engine at a boundary the way a crash would: the connection is gone,
/// nothing after that point runs, and a new engine opens the same storage.
private struct RecoveryFixture {
    let base: EngineFixture
    var backend: MemoryBackend { base.backend }
    var catalogue: Catalogue { base.engine.catalogue }
    init() throws { base = try EngineFixture() }

    func engine() throws -> DestinationEngine {
        try DestinationEngine(destination: base.engine.destination, storage: base.storage, backend: backend)
    }
    func crash(at boundary: MutationBoundary, _ body: (DestinationEngine) throws -> Void) throws {
        let engine = try engine(); var crashed = false
        engine.onBoundary = { reached in
            guard reached == boundary else { return }
            crashed = true; backend.offline = true; throw Crash()
        }
        do { try body(engine); Issue.record("The operation did not reach \(boundary).") }
        catch is Crash {}
        #expect(crashed)
        backend.offline = false
    }
    func item(_ path: String) throws -> Node { try #require(try catalogue.atPath(path)) }
    func text(_ path: String) -> String? { backend.bytes["/remote/" + path].map { String(decoding: $0, as: UTF8.self) } }
    var remoteFiles: [String] { backend.entries.keys.filter { $0 != "/remote" }.map { String($0.dropFirst("/remote/".count)) }.sorted() }
    func expectSettled(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try catalogue.unsettledMutations().isEmpty, sourceLocation: sourceLocation)
        #expect(backend.downloads.isEmpty, sourceLocation: sourceLocation)
    }
}
private func create(_ engine: DestinationEngine, _ name: String, _ contents: URL?, id: String = "operation") throws -> Node {
    try engine.create(parentID: Node.rootID, name: name, kind: contents == nil ? .directory : .file, contents: contents,
                      creationID: id, progress: Progress(totalUnitCount: -1))
}
private func modify(_ engine: DestinationEngine, _ node: Node, name: String? = nil, parentID: String? = nil, contents: URL? = nil) throws -> Node {
    try engine.modify(id: node.id, version: node.contentVersion, name: name, parentID: parentID, contents: contents,
                      tags: nil, changeTags: false, favoriteRank: nil, changeFavorite: false,
                      lastUsed: nil, changeLastUsed: false, progress: Progress(totalUnitCount: -1))
}
private let uploadBoundaries: [MutationBoundary] = [.journaled, .staged, .remoteCommitted, .locallyCommitted]
/// Boundaries after which the server has the change, so nothing is sent again.
private func committed(_ boundary: MutationBoundary) -> Bool { ![.journaled, .staged].contains(boundary) }

@Suite("Mutation recovery after a crash")
struct MutationRecoveryTests {
    @Test(arguments: uploadBoundaries, [false, true]) func interruptedCreationIsFinishedOnce(boundary: MutationBoundary, scanFirst: Bool) throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "created bytes")
        try f.crash(at: boundary) { _ = try create($0, "new.txt", local) }
        let uploads = f.backend.uploads.count, engine = try f.engine()
        if scanFirst { _ = try engine.scan() }
        let listed = try f.catalogue.atPath("new.txt")
        #expect((listed != nil) == (boundary == .locallyCommitted || (scanFirst && committed(boundary))))
        let node = try create(engine, "new.txt", local)
        #expect(listed == nil || listed == node)
        #expect(f.backend.uploads.count == uploads + (committed(boundary) ? 0 : 1))
        #expect(f.remoteFiles == ["new.txt"])
        #expect(f.text("new.txt") == "created bytes")
        #expect(try f.catalogue.count() == 1)
        try f.expectSettled()
    }

    @Test(arguments: uploadBoundaries, [false, true]) func interruptedReplacementIsFinishedOnce(boundary: MutationBoundary, scanFirst: Bool) throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "edited bytes")
        f.backend.addFile("/remote/notes.txt", text: "base")
        _ = try f.base.engine.scan(); let old = try f.item("notes.txt")
        try f.crash(at: boundary) { _ = try modify($0, old, contents: local) }
        let uploads = f.backend.uploads.count, engine = try f.engine()
        if scanFirst { _ = try engine.scan() }
        let node = try modify(engine, old, contents: local)
        #expect(node.id == old.id)
        #expect(node.contentVersion != old.contentVersion)
        #expect(f.backend.uploads.count == uploads + (committed(boundary) ? 0 : 1))
        #expect(f.remoteFiles == ["notes.txt"])
        #expect(f.text("notes.txt") == "edited bytes")
        try f.expectSettled()
    }

    @Test(arguments: MutationBoundary.allCases, [false, true]) func interruptedRenameWithNewContentsLeavesOneName(boundary: MutationBoundary, scanFirst: Bool) throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "new format")
        f.backend.addFile("/remote/document.txt", text: "old format")
        _ = try f.base.engine.scan(); let old = try f.item("document.txt")
        try f.crash(at: boundary) { _ = try modify($0, old, name: "document.json", contents: local) }
        let uploads = f.backend.uploads.count, engine = try f.engine()
        if scanFirst { _ = try engine.scan(); #expect(try f.catalogue.node(old.id) != nil) }
        let node = try modify(engine, old, name: "document.json", contents: local)
        #expect(node.id == old.id)
        #expect(node.path == "document.json")
        #expect(f.backend.uploads.count == uploads + (committed(boundary) ? 0 : 1))
        #expect(f.remoteFiles == ["document.json"])
        #expect(f.text("document.json") == "new format")
        #expect(try f.catalogue.count() == 1)
        try f.expectSettled()
    }

    @Test(arguments: [MutationBoundary.staged, .remoteCommitted, .locallyCommitted], [false, true])
    func interruptedMovesAndFoldersKeepTheirIdentity(boundary: MutationBoundary, scanFirst: Bool) throws {
        let f = try RecoveryFixture()
        f.backend.addDirectory("/remote/old"); f.backend.addFile("/remote/old/child.txt", text: "child")
        _ = try f.base.engine.scan(); let folder = try f.item("old"), child = try f.item("old/child.txt")
        try f.crash(at: boundary) { _ = try modify($0, folder, name: "renamed") }
        var engine = try f.engine()
        if scanFirst { _ = try engine.scan() }
        #expect(try modify(engine, folder, name: "renamed").id == folder.id)
        #expect(try f.item("renamed/child.txt").id == child.id)
        #expect(f.backend.moves.count == 1)
        try f.crash(at: boundary) { _ = try create($0, "added", nil) }
        engine = try f.engine()
        if scanFirst { _ = try engine.scan() }
        let added = try create(engine, "added", nil)
        #expect(try f.item("added") == added)
        #expect(f.remoteFiles == ["added", "renamed", "renamed/child.txt"])
        try f.expectSettled()
    }

    @Test(arguments: [MutationBoundary.remoteCommitted, .locallyCommitted]) func replayWithNewerLocalBytesIsNeverReportedAsSaved(boundary: MutationBoundary) throws {
        let f = try RecoveryFixture(), first = try f.base.directory.write("first", "first save"), second = try f.base.directory.write("second", "second save")
        try f.crash(at: boundary) { _ = try create($0, "new.txt", first) }
        let created = try create(try f.engine(), "new.txt", second)
        #expect(f.text("new.txt") == "second save")
        try f.crash(at: boundary) { _ = try modify($0, created, contents: first) }
        let edited = try modify(try f.engine(), created, contents: second)
        #expect(edited.id == created.id)
        #expect(f.text("new.txt") == "second save")
        #expect(f.remoteFiles == ["new.txt"])
        try f.expectSettled()
    }

    @Test(arguments: [MutationBoundary.staged, .remoteCommitted, .locallyCommitted], [false, true])
    func anotherWritersVersionSurvivesEveryReplay(boundary: MutationBoundary, scanFirst: Bool) throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "local bytes")
        f.backend.addFile("/remote/notes.txt", text: "base")
        _ = try f.base.engine.scan(); let old = try f.item("notes.txt")
        try f.crash(at: boundary) { _ = try modify($0, old, contents: local) }
        f.backend.addFile("/remote/notes.txt", text: "other writer", version: "other")
        var engine = try f.engine()
        if scanFirst { _ = try engine.scan() }
        expectBackendError(.conflict) { _ = try modify(engine, old, contents: local) }
        #expect(f.text("notes.txt") == "other writer")
        #expect(try f.item("notes.txt").entry.version == "other")

        try f.crash(at: boundary) { _ = try create($0, "new.txt", local) }
        f.backend.addFile("/remote/new.txt", text: "other creator", version: "other")
        engine = try f.engine()
        if scanFirst { _ = try engine.scan() }
        // Before the local commit nothing was promised, so this is an ordinary
        // collision. Afterwards the item is known and simply has a new version.
        if boundary == .locallyCommitted, !scanFirst { _ = try create(engine, "new.txt", local) }
        else {
            do { _ = try create(engine, "new.txt", local); Issue.record("Expected a collision.") }
            catch let error as BackendError { #expect(error.kind == .collision); #expect(error.collidingItem?.path == "new.txt") }
        }
        #expect(f.text("new.txt") == "other creator")
        #expect(f.remoteFiles == ["new.txt", "notes.txt"])
        #expect(try Data(contentsOf: local) == Data("local bytes".utf8))
        try f.expectSettled()
    }

    @Test func fileDeletedByAnotherWriterIsRecreatedOnlyForNewerBytes() throws {
        let f = try RecoveryFixture(), first = try f.base.directory.write("first", "first save"), second = try f.base.directory.write("second", "second save")
        try f.crash(at: .locallyCommitted) { _ = try create($0, "new.txt", first) }
        try f.backend.remove("/remote/new.txt", kind: .file)
        _ = try create(try f.engine(), "new.txt", second)
        #expect(f.text("new.txt") == "second save")
        #expect(try f.catalogue.count() == 1)
    }

    @Test func changedOriginalIsKeptBesideTheRenamedUpload() throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "new format")
        f.backend.addFile("/remote/document.txt", text: "old format")
        _ = try f.base.engine.scan(); let old = try f.item("document.txt")
        try f.crash(at: .remoteCommitted) { _ = try modify($0, old, name: "document.json", contents: local) }
        f.backend.addFile("/remote/document.txt", text: "other writer", version: "other")
        let engine = try f.engine()
        for _ in 0..<2 { expectBackendError(.conflict) { _ = try modify(engine, old, name: "document.json", contents: local) } }
        #expect(f.backend.uploads.count == 1)
        #expect(f.text("document.txt") == "other writer")
        #expect(f.text("document.json") == "new format")
        #expect(try f.item("document.txt").id == old.id)
        #expect(try f.item("document.json").id != old.id)
        try f.expectSettled()
    }

    @Test func undeletableOriginalNeitherRepeatsUploadsNorBlocksOtherItems() throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "new format")
        f.backend.addDirectory("/remote/folder")
        f.backend.addFile("/remote/document.txt", text: "old format"); f.backend.addFile("/remote/other.txt", text: "other")
        _ = try f.base.engine.scan(); let old = try f.item("document.txt"), other = try f.item("other.txt")
        f.backend.removeFailures["/remote/document.txt"] = BackendError(.permission, "Fixture source is not removable.")
        for _ in 0..<3 { expectBackendError(.permission) { _ = try modify(try f.engine(), old, name: "document.json", contents: local) } }
        #expect(f.backend.uploads == ["/remote/document.json"])
        #expect(try modify(try f.engine(), other, name: "moved.txt").id == other.id)
        // Listed as a separate item, the upload would lose its identity.
        #expect(try f.engine().scan().complete)
        #expect(try f.catalogue.atPath("document.json") == nil)
        #expect(try f.item("document.txt").id == old.id)
        f.backend.removeFailures = [:]
        #expect(try modify(try f.engine(), old, name: "document.json", contents: local).id == old.id)
        #expect(f.backend.uploads.count == 1)
        #expect(f.remoteFiles == ["document.json", "folder", "moved.txt"])
        try f.expectSettled()
    }

    @Test func refusedPublicationIsNeverMistakenForOurs() throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "local bytes")
        // Another client wins the race with a file that looks exactly the same.
        let engine = try f.engine()
        engine.onBoundary = { boundary in
            guard boundary == .staged else { return }
            f.backend.addFile("/remote/new.txt", text: "other bytes", version: "uploaded-1")
            throw BackendError(.internalError, "Fixture refused the rename.")
        }
        expectBackendError(.internalError) { _ = try create(engine, "new.txt", local) }
        try f.expectSettled()
        expectBackendError(.collision) { _ = try create(try f.engine(), "new.txt", local) }
        #expect(f.text("new.txt") == "other bytes")
        #expect(f.remoteFiles == ["new.txt"])
    }

    @Test func folderWithUnknownContentsIsNotAdopted() throws {
        let f = try RecoveryFixture()
        try f.crash(at: .staged) { _ = try create($0, "folder", nil) }
        f.backend.addDirectory("/remote/folder"); f.backend.addFile("/remote/folder/theirs.txt", text: "theirs")
        expectBackendError(.collision) { _ = try create(try f.engine(), "folder", nil) }
        #expect(f.text("folder/theirs.txt") == "theirs")
        try f.expectSettled()
    }

    @Test func unprovenMoveIsReportedUntilAListingResolvesIt() throws {
        let f = try RecoveryFixture()
        f.backend.addFile("/remote/old.txt", text: "bytes"); f.backend.addFile("/remote/other.txt", text: "other")
        _ = try f.base.engine.scan(); let node = try f.item("old.txt"), other = try f.item("other.txt")
        try f.crash(at: .remoteCommitted) { _ = try modify($0, node, name: "new.txt") }
        f.backend.addFile("/remote/new.txt", text: "changed since", version: "other")
        let engine = try f.engine()
        for _ in 0..<2 { expectBackendError(.conflict) { _ = try modify(engine, node, name: "new.txt") } }
        #expect(try modify(engine, other, name: "moved.txt").id == other.id)
        _ = try engine.scan()
        #expect(try f.catalogue.node(node.id) == nil)
        #expect(try f.item("new.txt").entry.version == "other")
        _ = try engine.scan()
        try f.expectSettled()
    }

    @Test func interruptedFolderDeletionResumesWithoutTouchingUnseenFiles() throws {
        let f = try RecoveryFixture()
        f.backend.addDirectory("/remote/folder"); f.backend.addDirectory("/remote/folder/nested")
        for name in ["a", "b", "nested/c"] { f.backend.addFile("/remote/folder/" + name, text: name) }
        _ = try f.base.engine.scan(); let folder = try f.item("folder")
        func delete(_ engine: DestinationEngine) throws { try engine.delete(id: folder.id, version: folder.contentVersion) }
        try f.crash(at: .remoteCommitted, delete)
        #expect(f.backend.removals.count == 1)
        // Removing a child changes the times of the folders above it.
        for path in ["/remote/folder", "/remote/folder/nested"] { f.backend.entries[path]?.version = "touched" }
        #expect(try f.catalogue.node(folder.id) != nil)
        f.backend.addFile("/remote/folder/unseen", text: "unseen")
        expectBackendError(.conflict) { try delete(try f.engine()) }
        #expect(f.backend.removals.count == 1)
        #expect(f.text("folder/unseen") == "unseen")
        f.backend.entries["/remote/folder/unseen"] = nil; f.backend.bytes["/remote/folder/unseen"] = nil
        try delete(try f.engine())
        #expect(f.remoteFiles.isEmpty)
        #expect(try f.catalogue.count() == 0)
        #expect(try f.catalogue.interruptedDeletion(of: folder.id) == nil)
        try delete(try f.engine())
    }

    @Test func missingDescendantIsNotReportedAsAMissingFolder() throws {
        let f = try RecoveryFixture()
        f.backend.addDirectory("/remote/folder"); f.backend.addFile("/remote/folder/a", text: "a"); f.backend.addFile("/remote/folder/b", text: "b")
        _ = try f.base.engine.scan(); let folder = try f.item("folder")
        f.backend.statHook = { if $0 == "/remote/folder/a" { throw BackendError(.notFound, "Fixture vanished.") } }
        expectBackendError(.conflict) { try f.engine().delete(id: folder.id, version: folder.contentVersion) }
        #expect(try f.catalogue.node(folder.id) != nil)
        #expect(f.backend.entries["/remote/folder"] != nil)
    }

    @Test func unreadableRecordsFallBackToOrdinaryChecks() throws {
        let f = try RecoveryFixture(), local = try f.base.directory.write("local", "local bytes")
        try f.crash(at: .remoteCommitted) { _ = try create($0, "new.txt", local) }
        try f.catalogue.execute("UPDATE operations SET payload='{\"kind\":\"unknown\"'")
        expectBackendError(.collision) { _ = try create(try f.engine(), "new.txt", local) }
        #expect(f.text("new.txt") == "local bytes")
        _ = try create(try f.engine(), "unrelated.txt", local, id: "unrelated")
        #expect(try f.catalogue.query("SELECT state FROM operations WHERE state='unreadable'") { f.catalogue.string($0, 0) }.count == 1)
    }

    @Test func receiptsStayUntilAcknowledgedAndDoNotAccumulate() throws {
        let f = try RecoveryFixture()
        func receipts() throws -> Int { try f.catalogue.query("SELECT id FROM operations") { _ in () }.count }
        let engine = try f.engine()
        var node = try create(engine, "new.txt", try f.base.directory.write("local", "0"))
        for index in 1...5 {
            let local = try f.base.directory.write("local", "\(index)")
            node = try modify(engine, node, contents: local)
            #expect(try receipts() == 1)
        }
        // Naming the latest version proves that File Provider received it.
        node = try modify(engine, node, name: "renamed.txt")
        #expect(try receipts() == 0)
        node = try modify(engine, node, contents: try f.base.directory.write("local", "last"))
        #expect(try receipts() == 1)
        try engine.delete(id: node.id, version: node.contentVersion)
        #expect(try receipts() == 0)
    }

    @Test func journalSurvivesReopeningAndIsAddedToExistingCatalogues() throws {
        let temporary = try TemporaryDirectory(), url = temporary.url.appendingPathComponent("catalogue.sqlite")
        do { let old = try Catalogue(url: url, name: "Synthetic"); try old.execute("DROP TABLE operations") }
        let record = MutationRecord(kind: .replace, state: .ready, itemID: "item", parentID: Node.rootID, target: "notes.txt", base: "v1")
        do { let catalogue = try Catalogue(url: url, name: "Synthetic"); try catalogue.transaction(durable: true) { try catalogue.journal(record) } }
        #expect(try Catalogue(url: url, name: "Synthetic").unsettledMutations() == [record])
    }

    @Test(arguments: [MutationBoundary.staged, .remoteCommitted]) func realServerEvidenceSettlesInterruptedUploads(boundary: MutationBoundary) throws {
        let temporary = try TemporaryDirectory(), remote = temporary.url.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try Data("old format".utf8).write(to: remote.appendingPathComponent("document.txt"))
        let storage = try Storage(root: temporary.url.appendingPathComponent("state"))
        let destination = Destination(name: "Synthetic", sshProfile: "synthetic", root: remote.path)
        try storage.save(destination)
        func open(crash: Bool) throws -> (DestinationEngine, SFTPBackend) {
            let backend = SFTPBackend(localServer: URL(fileURLWithPath: "/usr/libexec/sftp-server"))
            let engine = try DestinationEngine(destination: destination, storage: storage, backend: backend)
            if crash { engine.onBoundary = { if $0 == boundary { backend.disconnect(); throw Crash() } } }
            return (engine, backend)
        }
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: remote.path).sorted() }
        let local = try temporary.write("local", "created bytes"), format = try temporary.write("format", "new format")
        let (scanner, connection) = try open(crash: false); defer { connection.disconnect() }
        _ = try scanner.scan()
        let old = try #require(try scanner.catalogue.atPath("document.txt"))
        for attempt in 0..<2 {
            let (engine, backend) = try open(crash: attempt == 0); defer { backend.disconnect() }
            if attempt == 0 {
                #expect(throws: Crash.self) { _ = try create(engine, "new.txt", local) }
                engine.disconnect()
            } else { #expect(try create(engine, "new.txt", local).path == "new.txt") }
        }
        for attempt in 0..<2 {
            let (engine, backend) = try open(crash: attempt == 0); defer { backend.disconnect() }
            if attempt == 0 { #expect(throws: Crash.self) { _ = try modify(engine, old, name: "document.json", contents: format) } }
            else { #expect(try modify(engine, old, name: "document.json", contents: format).id == old.id) }
        }
        #expect(try names() == ["document.json", "new.txt"])
        #expect(try Data(contentsOf: remote.appendingPathComponent("document.json")) == Data("new format".utf8))
        #expect(try scanner.catalogue.unsettledMutations().isEmpty)
        #expect(try !scanner.scan().changed)
    }
}
