import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
/// Apple-specific open flag (sqlite3.h): file protection CompleteUntilFirstUserAuthentication
/// for the db and the -wal/-shm files SQLite (re)creates.
private let SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION: Int32 = 0x0030_0000

enum DBError: Error, Equatable {
    case openFailed(Int32)
    case sqlite(code: Int32, message: String)
    case newerSchema(Int)
    case closed

    private var primaryCode: Int32? {
        switch self {
        case .openFailed(let code), .sqlite(let code, _): return code & 0xFF
        default: return nil
        }
    }

    var isCorruption: Bool { primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB }
    var isFull: Bool { primaryCode == SQLITE_FULL }
}

struct NewRow {
    let eventId: String
    let type: String
    let payload: Data
    let createdAt: Int64
    /// Anonymous ID current when the event was tracked; nil until one has been issued
    /// (filled in by `assignAnonymousId` when it arrives).
    var anonymousId: String? = nil
    /// Signed-in user when the event was tracked, else nil.
    var userId: String? = nil
    /// Anonymous session the event belongs to (increases at each logout). An anonymous ID that
    /// arrives late is given only to the rows of the session that asked for it.
    var anonymousEpoch: Int = 0
    /// Active profile when the event was tracked, else nil.
    var profile: StoredProfile? = nil
}

struct StoredRow {
    let id: Int64
    let eventId: String
    let payload: Data
    let createdAt: Int64
    let sizeBytes: Int
}

/// All SQLite access. Not thread-safe by design: used only from the SDK's serial core queue.
final class EventDatabase {
    static let currentSchemaVersion = 5

    let directory: URL
    let fileURL: URL
    private var db: OpaquePointer?

    init(directory: URL) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(Constants.Storage.databaseFileName)
    }

    deinit { close() }

    var isOpen: Bool { db != nil }

    // MARK: Lifecycle

    func open() throws {
        guard db == nil else { return }
        prepareDirectory()

        var handle: OpaquePointer?
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        #if os(iOS) && !targetEnvironment(simulator)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        let rc = sqlite3_open_v2(fileURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw DBError.openFailed(rc)
        }
        db = handle
        sqlite3_busy_timeout(handle, 3000)
        do {
            try exec("PRAGMA journal_mode=WAL;")
            try exec("PRAGMA synchronous=NORMAL;")
            // Deleted events (opt-out, sent batches) are zeroed on disk, not left in free pages.
            try exec("PRAGMA secure_delete=ON;")
            try migrate()
            Logger.debug(.db, "Opened \(fileURL.lastPathComponent)")
        } catch {
            close()
            throw error
        }
    }

    func close() {
        guard let db else { return }
        sqlite3_close_v2(db)
        self.db = nil
    }

    /// Deletes the database and its WAL/SHM files (corruption recovery, downgrade).
    func destroyFiles() {
        close()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: fileURL.path + suffix)
        }
    }

    private func prepareDirectory() {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directory.path) {
            try? fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = directory
        try? dir.setResourceValues(values)
    }

    // MARK: Migrations (forward-only)

    private func migrate() throws {
        try exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);")
        let version = Int(try meta(Constants.Meta.schemaVersion) ?? "0") ?? 0
        if version > Self.currentSchemaVersion { throw DBError.newerSchema(version) }

        if version < 1 {
            try transaction {
                try exec("""
                CREATE TABLE IF NOT EXISTS events (
                  id          INTEGER PRIMARY KEY AUTOINCREMENT,
                  event_id    TEXT    NOT NULL UNIQUE,
                  type        TEXT    NOT NULL,
                  payload     BLOB    NOT NULL,
                  payload_v   INTEGER NOT NULL,
                  size_bytes  INTEGER NOT NULL,
                  created_at  INTEGER NOT NULL,
                  status      INTEGER NOT NULL DEFAULT 0,
                  batch_id    TEXT
                );
                """)
                try exec("CREATE INDEX IF NOT EXISTS idx_events_status_id ON events(status, id);")
                try setMeta(Constants.Meta.schemaVersion, "1")
            }
        }
        if version < 2 {
            try transaction {
                // Server-issued anonymous ID stamped at track time (NULL until one is issued).
                try exec("ALTER TABLE events ADD COLUMN anonymous_id TEXT;")
                try setMeta(Constants.Meta.schemaVersion, "2")
            }
        }
        if version < 3 {
            try transaction {
                // Events move to the collector's format (CDP event API): rows queued in the old
                // format can't be sent, so they are discarded. userId is now a column so a batch
                // can be built from events of one user.
                try exec("DELETE FROM events;")
                try exec("ALTER TABLE events ADD COLUMN user_id TEXT;")
                try exec("ALTER TABLE events ADD COLUMN anon_epoch INTEGER NOT NULL DEFAULT 0;")
                try setMeta(Constants.Meta.schemaVersion, "3")
            }
        }
        if version < 4 {
            try transaction {
                // Profiles within an account: sent at the batch root like userId.
                try exec("ALTER TABLE events ADD COLUMN profile_id TEXT;")
                try exec("ALTER TABLE events ADD COLUMN profile_role TEXT;")
                try exec("ALTER TABLE events ADD COLUMN profile_user_id TEXT;")
                try setMeta(Constants.Meta.schemaVersion, "4")
            }
        }
        if version < 5 {
            try transaction {
                // Early development builds created schema 3 without `anon_epoch`; add it if missing.
                if try !hasColumn("anon_epoch", in: "events") {
                    try exec("ALTER TABLE events ADD COLUMN anon_epoch INTEGER NOT NULL DEFAULT 0;")
                }
                try setMeta(Constants.Meta.schemaVersion, "5")
            }
        }
        // Future: `if version < 6 { ... }`
    }

    // MARK: Events

    /// Inserts rows in one transaction. Duplicate `event_id`s are ignored. Returns rows inserted.
    @discardableResult
    func insert(_ rows: [NewRow]) throws -> Int {
        guard !rows.isEmpty else { return 0 }
        var inserted = 0
        try transaction {
            let statement = try prepare("""
            INSERT OR IGNORE INTO events (event_id, type, payload, payload_v, size_bytes, created_at, status, anonymous_id, user_id, anon_epoch,
                                          profile_id, profile_role, profile_user_id)
            VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?);
            """)
            defer { sqlite3_finalize(statement) }
            for row in rows {
                sqlite3_bind_text(statement, 1, row.eventId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, row.type, -1, SQLITE_TRANSIENT)
                _ = row.payload.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, 3, buffer.baseAddress, Int32(buffer.count), SQLITE_TRANSIENT)
                }
                sqlite3_bind_int(statement, 4, Int32(Constants.payloadVersion))
                sqlite3_bind_int64(statement, 5, Int64(row.payload.count))
                sqlite3_bind_int64(statement, 6, row.createdAt)
                if let anonymousId = row.anonymousId {
                    sqlite3_bind_text(statement, 7, anonymousId, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(statement, 7)
                }
                if let userId = row.userId {
                    sqlite3_bind_text(statement, 8, userId, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(statement, 8)
                }
                sqlite3_bind_int64(statement, 9, Int64(row.anonymousEpoch))
                bindText(statement, 10, row.profile?.id)
                bindText(statement, 11, row.profile?.role)
                bindText(statement, 12, row.profile?.userId)
                try check(sqlite3_step(statement), expect: SQLITE_DONE)
                inserted += Int(sqlite3_changes(db))
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
        }
        return inserted
    }

    /// Gives the rows of anonymous session `epoch` that were tracked before its ID existed the
    /// newly issued `id`. Other sessions' rows are untouched. Returns rows updated.
    @discardableResult
    func assignAnonymousId(_ id: String, epoch: Int) throws -> Int {
        let statement = try prepare("UPDATE events SET anonymous_id = ? WHERE anonymous_id IS NULL AND anon_epoch = ?;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 2, Int64(epoch))
        try check(sqlite3_step(statement), expect: SQLITE_DONE)
        return Int(sqlite3_changes(db))
    }

    /// Oldest anonymous session that still has rows waiting for an ID, if any.
    func oldestEpochAwaitingAnonymousId() throws -> Int? {
        let statement = try prepare("SELECT MIN(anon_epoch) FROM events WHERE anonymous_id IS NULL;")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_step(statement), expect: SQLITE_ROW)
        return sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 0))
    }

    /// Anonymous IDs of all rows in insertion order (tests and diagnostics).
    func anonymousIds() throws -> [String?] {
        let statement = try prepare("SELECT anonymous_id FROM events ORDER BY id;")
        defer { sqlite3_finalize(statement) }
        var ids: [String?] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            ids.append(sqlite3_column_text(statement, 0).map { String(cString: $0) })
        }
        return ids
    }

    /// Total rows and bytes (pending + in flight).
    func stats() throws -> (count: Int, bytes: Int) {
        let statement = try prepare("SELECT COUNT(*), COALESCE(SUM(size_bytes), 0) FROM events;")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_step(statement), expect: SQLITE_ROW)
        return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)))
    }

    func pendingCount() throws -> Int {
        let statement = try prepare("SELECT COUNT(*) FROM events WHERE status = 0;")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_step(statement), expect: SQLITE_ROW)
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// The next batch: the identity (userId, anonymousId) of the oldest sendable pending row,
    /// then the oldest pending rows with exactly that identity, up to `limit` rows and `maxBytes`
    /// payload bytes (always at least one row). A row is sendable once it has its anonymousId,
    /// which a signed-in user's events also wait for so the collector links the two; with
    /// `allowUserOnly` (ID issuing turned off) signed-in rows go out with their userId alone.
    func fetchNextBatch(limit: Int, maxBytes: Int,
                        allowUserOnly: Bool = false) throws -> (identity: BatchIdentity, rows: [StoredRow])? {
        let head = try prepare("""
        SELECT user_id, anonymous_id, profile_id, profile_role, profile_user_id FROM events
        WHERE status = 0 AND (anonymous_id IS NOT NULL OR (? AND user_id IS NOT NULL))
        ORDER BY id LIMIT 1;
        """)
        sqlite3_bind_int(head, 1, allowUserOnly ? 1 : 0)
        let rc = sqlite3_step(head)
        let text = { (column: Int32) in sqlite3_column_text(head, column).map { String(cString: $0) } }
        var identity: BatchIdentity?
        if rc == SQLITE_ROW {
            let profile = text(2).flatMap { id in text(3).map { StoredProfile(id: id, role: $0, userId: text(4)) } }
            identity = BatchIdentity(userId: text(0), anonymousId: text(1), profile: profile)
        }
        sqlite3_finalize(head)
        if rc != SQLITE_ROW && rc != SQLITE_DONE { try check(rc, expect: SQLITE_ROW) }
        guard let identity else { return nil }
        return (identity, try fetchPending(identity: identity, limit: limit, maxBytes: maxBytes))
    }

    /// Oldest pending rows with exactly `identity`, up to `limit` rows and `maxBytes` payload bytes.
    private func fetchPending(identity: BatchIdentity, limit: Int, maxBytes: Int) throws -> [StoredRow] {
        let statement = try prepare("""
        SELECT id, event_id, payload, created_at, size_bytes FROM events
        WHERE status = 0 AND user_id IS ? AND anonymous_id IS ?
          AND profile_id IS ? AND profile_role IS ? AND profile_user_id IS ?
        ORDER BY id LIMIT ?;
        """)
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, identity.userId)
        bindText(statement, 2, identity.anonymousId)
        bindText(statement, 3, identity.profile?.id)
        bindText(statement, 4, identity.profile?.role)
        bindText(statement, 5, identity.profile?.userId)
        sqlite3_bind_int(statement, 6, Int32(limit))

        var rows: [StoredRow] = []
        var bytes = 0
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            try check(rc, expect: SQLITE_ROW)
            let size = Int(sqlite3_column_int64(statement, 4))
            if !rows.isEmpty && bytes + size > maxBytes { break }
            let length = Int(sqlite3_column_bytes(statement, 2))
            let payload = sqlite3_column_blob(statement, 2).map { Data(bytes: $0, count: length) } ?? Data()
            rows.append(StoredRow(
                id: sqlite3_column_int64(statement, 0),
                eventId: sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "",
                payload: payload,
                createdAt: sqlite3_column_int64(statement, 3),
                sizeBytes: size
            ))
            bytes += size
        }
        return rows
    }

    /// One pending event by its `event_id`, with its identity, if it can be sent now (same rule as
    /// `fetchNextBatch`: it has its anonymousId, or a userId when `allowUserOnly`).
    func sendablePendingRow(eventId: String, allowUserOnly: Bool) throws -> (identity: BatchIdentity, row: StoredRow)? {
        let statement = try prepare("""
        SELECT id, event_id, payload, created_at, size_bytes,
               user_id, anonymous_id, profile_id, profile_role, profile_user_id FROM events
        WHERE event_id = ? AND status = 0 AND (anonymous_id IS NOT NULL OR (? AND user_id IS NOT NULL))
        LIMIT 1;
        """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, eventId, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(statement, 2, allowUserOnly ? 1 : 0)
        let rc = sqlite3_step(statement)
        if rc == SQLITE_DONE { return nil }
        try check(rc, expect: SQLITE_ROW)
        let text = { (column: Int32) in sqlite3_column_text(statement, column).map { String(cString: $0) } }
        let length = Int(sqlite3_column_bytes(statement, 2))
        let payload = sqlite3_column_blob(statement, 2).map { Data(bytes: $0, count: length) } ?? Data()
        let row = StoredRow(id: sqlite3_column_int64(statement, 0),
                            eventId: text(1) ?? "",
                            payload: payload,
                            createdAt: sqlite3_column_int64(statement, 3),
                            sizeBytes: Int(sqlite3_column_int64(statement, 4)))
        let profile = text(7).flatMap { id in text(8).map { StoredProfile(id: id, role: $0, userId: text(9)) } }
        return (BatchIdentity(userId: text(5), anonymousId: text(6), profile: profile), row)
    }

    func markInFlight(ids: [Int64], batchId: String) throws {
        try update(ids: ids, sql: "UPDATE events SET status = 1, batch_id = ? WHERE id IN", leading: batchId)
    }

    func markPending(ids: [Int64]) throws {
        try update(ids: ids, sql: "UPDATE events SET status = 0, batch_id = NULL WHERE id IN", leading: nil)
    }

    func delete(ids: [Int64]) throws {
        try update(ids: ids, sql: "DELETE FROM events WHERE id IN", leading: nil)
    }

    /// Deletes the event if it is still waiting to be sent (not in flight). Returns whether it was.
    @discardableResult
    func deletePending(eventId: String) throws -> Bool {
        let statement = try prepare("DELETE FROM events WHERE event_id = ? AND status = 0;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, eventId, -1, SQLITE_TRANSIENT)
        try check(sqlite3_step(statement), expect: SQLITE_DONE)
        return sqlite3_changes(db) > 0
    }

    /// Rows left in flight by a killed process go back to pending.
    func resetInFlight() throws {
        try exec("UPDATE events SET status = 0, batch_id = NULL WHERE status = 1;")
    }

    func deleteAll() throws {
        try exec("DELETE FROM events;")
        // Empty the WAL too, so no copy of the deleted rows stays in it.
        try? exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    /// Deletes the oldest pending rows until both caps hold. Returns rows dropped.
    func trim(maxCount: Int, maxBytes: Int) throws -> Int {
        var (count, bytes) = try stats()
        guard count > maxCount || bytes > maxBytes else { return 0 }

        let statement = try prepare("SELECT id, size_bytes FROM events WHERE status = 0 ORDER BY id;")
        var doomed: [Int64] = []
        while count > maxCount || bytes > maxBytes {
            let rc = sqlite3_step(statement)
            if rc != SQLITE_ROW { break }
            doomed.append(sqlite3_column_int64(statement, 0))
            count -= 1
            bytes -= Int(sqlite3_column_int64(statement, 1))
        }
        sqlite3_finalize(statement)

        for chunk in stride(from: 0, to: doomed.count, by: 500) {
            try delete(ids: Array(doomed[chunk..<min(chunk + 500, doomed.count)]))
        }
        return doomed.count
    }

    /// Disk-full relief: drops the oldest `fraction` of pending rows (at least one).
    func trimFraction(_ fraction: Double) throws -> Int {
        let pending = try pendingCount()
        let target = max(1, Int((Double(pending) * fraction).rounded(.up)))
        let statement = try prepare("""
        DELETE FROM events WHERE id IN (SELECT id FROM events WHERE status = 0 ORDER BY id LIMIT ?);
        """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(target))
        try check(sqlite3_step(statement), expect: SQLITE_DONE)
        return Int(sqlite3_changes(db))
    }

    // MARK: Meta

    func meta(_ key: String) throws -> String? {
        let statement = try prepare("SELECT value FROM meta WHERE key = ?;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, SQLITE_TRANSIENT)
        let rc = sqlite3_step(statement)
        if rc == SQLITE_DONE { return nil }
        try check(rc, expect: SQLITE_ROW)
        guard let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    func setMeta(_ key: String, _ value: String?) throws {
        let statement: OpaquePointer
        if let value {
            statement = try prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?);")
            sqlite3_bind_text(statement, 2, value, -1, SQLITE_TRANSIENT)
        } else {
            statement = try prepare("DELETE FROM meta WHERE key = ?;")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, SQLITE_TRANSIENT)
        try check(sqlite3_step(statement), expect: SQLITE_DONE)
    }

    func metaInt(_ key: String) throws -> Int? { try meta(key).flatMap { Int($0) } }
    func metaDouble(_ key: String) throws -> Double? { try meta(key).flatMap { Double($0) } }
    func metaBool(_ key: String) throws -> Bool { try meta(key) == "1" }
    func setMeta(_ key: String, int value: Int?) throws { try setMeta(key, value.map(String.init)) }
    func setMeta(_ key: String, double value: Double?) throws { try setMeta(key, value.map { String($0) }) }
    func setMeta(_ key: String, bool value: Bool) throws { try setMeta(key, value ? "1" : nil) }

    func addDropped(_ count: Int) throws {
        guard count > 0 else { return }
        try setMeta(Constants.Meta.droppedEvents, int: (try metaInt(Constants.Meta.droppedEvents) ?? 0) + count)
    }

    // MARK: Helpers

    private func hasColumn(_ column: String, in table: String) throws -> Bool {
        let statement = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == column { return true }
        }
        return false
    }

    /// Binds text, or NULL for nil (so `column IS ?` matches NULL too).
    private func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func update(ids: [Int64], sql: String, leading: String?) throws {
        guard !ids.isEmpty else { return }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let statement = try prepare("\(sql) (\(placeholders));")
        defer { sqlite3_finalize(statement) }
        var index: Int32 = 1
        if let leading {
            sqlite3_bind_text(statement, index, leading, -1, SQLITE_TRANSIENT)
            index += 1
        }
        for id in ids {
            sqlite3_bind_int64(statement, index, id)
            index += 1
        }
        try check(sqlite3_step(statement), expect: SQLITE_DONE)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            try body()
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { throw DBError.closed }
        try check(sqlite3_exec(db, sql, nil, nil, nil), expect: SQLITE_OK)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw DBError.closed }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), expect: SQLITE_OK)
        guard let statement else { throw DBError.sqlite(code: SQLITE_ERROR, message: "nil statement") }
        return statement
    }

    private func check(_ rc: Int32, expect: Int32) throws {
        guard rc != expect else { return }
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "no db"
        throw DBError.sqlite(code: rc, message: message)
    }
}

/// Opens the database lazily and recovers from corruption, downgrade and disk-full.
final class StorageController {
    let database: EventDatabase

    init(directory: URL) {
        database = EventDatabase(directory: directory)
    }

    /// Opens if needed. False while the file is unavailable (e.g. before first unlock).
    @discardableResult
    func ensureOpen() -> Bool {
        if database.isOpen { return true }
        do {
            try database.open()
            return true
        } catch DBError.newerSchema(let version) {
            Logger.error(.db, "Database schema \(version) is newer than this SDK supports; recreating")
            return recreate()
        } catch let error as DBError where error.isCorruption {
            Logger.error(.db, "Database corrupt (\(error)); recreating")
            return recreate()
        } catch {
            Logger.warn(.db, "Database unavailable: \(error)")
            return false
        }
    }

    /// Deletes and recreates the database, then flags `db_reset` for the next batch.
    @discardableResult
    func recreate() -> Bool {
        database.destroyFiles()
        do {
            try database.open()
            try database.setMeta(Constants.Meta.dbReset, bool: true)
            return true
        } catch {
            Logger.error(.db, "Database recreate failed: \(error)")
            return false
        }
    }

    /// Runs `body` against an open database. Never throws: errors are logged, corruption is repaired.
    func perform<T>(_ label: String, _ body: (EventDatabase) throws -> T) -> T? {
        guard ensureOpen() else { return nil }
        do {
            return try body(database)
        } catch let error as DBError where error.isCorruption {
            Logger.error(.db, "\(label): corruption detected; recreating database")
            recreate()
            return nil
        } catch {
            Logger.error(.db, "\(label) failed: \(error)")
            return nil
        }
    }
}
