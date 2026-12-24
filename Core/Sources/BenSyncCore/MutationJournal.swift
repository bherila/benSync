import Foundation

/// Intent for one remote mutation, written before the remote can change, so a
/// crash or lost reply can later be resolved from evidence instead of a replay.
struct MutationRecord: Codable, Equatable {
    enum Kind: String, Codable { case create, createFolder, replace, move, moveAndReplace, delete }
    /// `prepared`: only our staging file can exist. `ready`: the commit request
    /// may have been sent. `completed`: committed remotely and locally, but not
    /// yet known to have been acknowledged by File Provider. `deleting`: a
    /// folder deletion passed its checks and may have removed some children.
    enum State: String, Codable { case prepared, ready, completed, deleting }

    var id = UUID().uuidString
    var kind: Kind
    var state: State
    var itemID: String
    var creationID: String?
    var parentID: String
    /// Paths are relative to the destination root, like the catalogue's.
    var source: String?
    var target: String
    /// The remote version this change was based on; nil for a new item.
    var base: String?
    var staging: String?
    /// The staged file as the server reports it. A rename preserves its size
    /// and modification time, so this also identifies the committed file.
    var staged: RemoteEntry?
    /// SHA-256 of the bytes that were sent. A replay may carry newer bytes.
    var digest: Data?

    func touches(_ paths: [String]) -> Bool {
        [source, target].compactMap { $0 }.contains { mine in
            paths.contains { $0 == mine || $0.hasPrefix(mine + "/") || mine.hasPrefix($0 + "/") }
        }
    }
}

extension Catalogue {
    func createJournal() throws {
        try execute("CREATE TABLE IF NOT EXISTS operations (id TEXT PRIMARY KEY, item TEXT NOT NULL, state TEXT NOT NULL, payload TEXT NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS operations_item ON operations(item, state)")
        try execute("CREATE INDEX IF NOT EXISTS operations_state ON operations(state)")
    }
    func journal(_ record: MutationRecord) throws {
        if record.state == .completed {
            // Only the latest completion of an item can still be unacknowledged.
            try execute("DELETE FROM operations WHERE item=? AND state='completed' AND id<>?", [record.itemID, record.id])
        }
        let payload = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        try execute("INSERT INTO operations(id,item,state,payload) VALUES (?,?,?,?) ON CONFLICT(id) DO UPDATE SET item=excluded.item,state=excluded.state,payload=excluded.payload",
                    [record.id, record.itemID, record.state.rawValue, payload])
    }
    func forget(_ record: MutationRecord) throws { try execute("DELETE FROM operations WHERE id=?", [record.id]) }

    /// Mutations whose remote outcome is unknown, oldest first.
    func unsettledMutations() throws -> [MutationRecord] {
        try records("SELECT id,payload FROM operations WHERE state IN ('prepared','ready') ORDER BY rowid")
    }
    func completedMutation(of item: String) throws -> MutationRecord? {
        try records("SELECT id,payload FROM operations WHERE item=? AND state='completed'", [item]).first
    }
    func interruptedDeletion(of item: String) throws -> MutationRecord? {
        try records("SELECT id,payload FROM operations WHERE item=? AND state='deleting'", [item]).first
    }
    private func records(_ sql: String, _ values: [String] = []) throws -> [MutationRecord] {
        let rows = try query(sql, values) { (self.string($0, 0), self.string($0, 1)) }
        return try rows.compactMap { id, payload in
            if let record = try? JSONDecoder().decode(MutationRecord.self, from: Data(payload.utf8)) { return record }
            // An unreadable record proves nothing. Keep it for diagnosis, but
            // rely on the ordinary version and collision checks from here on.
            try execute("UPDATE operations SET state='unreadable' WHERE id=?", [id])
            return nil
        }
    }
}
