import Foundation
import SQLite3

public enum SQLiteStoreError: Error, LocalizedError {
    case openFailed(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .executionFailed(let msg): return "SQLite error: \(msg)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Zero-dependency native SQLite3 persistence for BookmarkBridge sync snapshots,
/// folder orderings, configuration metadata, and audit logs.
public final class SQLiteStore {
    public static var defaultDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BookmarkBridge/sync_state.sqlite")
    }

    public let databaseURL: URL
    private var db: OpaquePointer?
    private let lock = NSLock()

    public init(databaseURL: URL = SQLiteStore.defaultDatabaseURL) throws {
        self.databaseURL = databaseURL
        let dir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &handle, flags, nil) != SQLITE_OK {
            let errMsg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw SQLiteStoreError.openFailed(errMsg)
        }
        self.db = handle

        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA synchronous = NORMAL;")
        try execute("PRAGMA busy_timeout = 5000;")
        try migrate()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func migrate() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS sync_nodes (
                sync_id         TEXT PRIMARY KEY,
                chrome_id       TEXT,
                safari_uuid     TEXT,
                parent_sync_id  TEXT NOT NULL,
                node_type       TEXT NOT NULL,
                title           TEXT NOT NULL,
                url             TEXT,
                order_index     INTEGER NOT NULL,
                content_hash    TEXT NOT NULL,
                last_synced_at  REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_sync_nodes_chrome ON sync_nodes(chrome_id);
            CREATE INDEX IF NOT EXISTS idx_sync_nodes_safari ON sync_nodes(safari_uuid);

            CREATE TABLE IF NOT EXISTS sync_folder_orders (
                folder_sync_id   TEXT PRIMARY KEY,
                child_order_json TEXT NOT NULL,
                updated_at       REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS profile_sync_nodes (
                profile_key     TEXT NOT NULL,
                sync_id         TEXT NOT NULL,
                chrome_id       TEXT,
                safari_uuid     TEXT,
                parent_sync_id  TEXT NOT NULL,
                node_type       TEXT NOT NULL,
                title           TEXT NOT NULL,
                url             TEXT,
                order_index     INTEGER NOT NULL,
                content_hash    TEXT NOT NULL,
                last_synced_at  REAL NOT NULL,
                PRIMARY KEY (profile_key, sync_id)
            );
            CREATE INDEX IF NOT EXISTS idx_profile_sync_nodes_chrome ON profile_sync_nodes(profile_key, chrome_id);
            CREATE INDEX IF NOT EXISTS idx_profile_sync_nodes_safari ON profile_sync_nodes(profile_key, safari_uuid);

            CREATE TABLE IF NOT EXISTS profile_folder_orders (
                profile_key      TEXT NOT NULL,
                folder_sync_id   TEXT NOT NULL,
                child_order_json TEXT NOT NULL,
                updated_at       REAL NOT NULL,
                PRIMARY KEY (profile_key, folder_sync_id)
            );

            CREATE TABLE IF NOT EXISTS sync_meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sync_logs (
                id        INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp REAL NOT NULL,
                level     TEXT NOT NULL,
                action    TEXT NOT NULL,
                source    TEXT NOT NULL,
                summary   TEXT NOT NULL
            );
            """)
    }

    // MARK: - Snapshot & Folder Orders

    public func loadBaseNodes() throws -> [CanonicalNode] {
        lock.lock()
        defer { lock.unlock() }

        let sql = """
            SELECT sync_id, chrome_id, safari_uuid, parent_sync_id, node_type, title, url, order_index, content_hash, last_synced_at
            FROM sync_nodes
            ORDER BY parent_sync_id, order_index;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }

        var nodes: [CanonicalNode] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let syncId = columnText(stmt, 0),
                  let parentSyncId = columnText(stmt, 3),
                  let typeRaw = columnText(stmt, 4),
                  let nodeType = BookmarkNodeType(rawValue: typeRaw),
                  let title = columnText(stmt, 5),
                  let contentHash = columnText(stmt, 8) else {
                continue
            }
            nodes.append(CanonicalNode(
                syncId: syncId,
                chromeId: columnText(stmt, 1),
                safariUUID: columnText(stmt, 2),
                parentSyncId: parentSyncId,
                nodeType: nodeType,
                title: title,
                url: columnText(stmt, 6),
                orderIndex: Int(sqlite3_column_int64(stmt, 7)),
                contentHash: contentHash,
                lastSyncedAt: sqlite3_column_double(stmt, 9)
            ))
        }
        return nodes
    }

    public func loadFolderOrders() throws -> [String: [String]] {
        lock.lock()
        defer { lock.unlock() }

        let sql = "SELECT folder_sync_id, child_order_json FROM sync_folder_orders;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: [String]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let folderId = columnText(stmt, 0),
                  let jsonStr = columnText(stmt, 1),
                  let data = jsonStr.data(using: .utf8),
                  let arr = try? JSONDecoder().decode([String].self, from: data) else {
                continue
            }
            result[folderId] = arr
        }
        return result
    }

    public func saveSyncState(
        nodes: [CanonicalNode],
        folderOrders: [String: [String]],
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        try executeUnlocked("BEGIN IMMEDIATE;")
        do {
            try executeUnlocked("DELETE FROM sync_nodes;")
            try executeUnlocked("DELETE FROM sync_folder_orders;")

            let insertNodeSQL = """
                INSERT INTO sync_nodes
                    (sync_id, chrome_id, safari_uuid, parent_sync_id, node_type, title, url, order_index, content_hash, last_synced_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            var nodeStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertNodeSQL, -1, &nodeStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(nodeStmt) }

            for node in nodes {
                sqlite3_reset(nodeStmt)
                sqlite3_clear_bindings(nodeStmt)
                bindText(nodeStmt, 1, node.syncId)
                bindOptionalText(nodeStmt, 2, node.chromeId)
                bindOptionalText(nodeStmt, 3, node.safariUUID)
                bindText(nodeStmt, 4, node.parentSyncId)
                bindText(nodeStmt, 5, node.nodeType.rawValue)
                bindText(nodeStmt, 6, node.title)
                bindOptionalText(nodeStmt, 7, node.url)
                sqlite3_bind_int64(nodeStmt, 8, Int64(node.orderIndex))
                bindText(nodeStmt, 9, node.contentHash)
                sqlite3_bind_double(nodeStmt, 10, node.lastSyncedAt)
                guard sqlite3_step(nodeStmt) == SQLITE_DONE else {
                    throw SQLiteStoreError.executionFailed(lastErrorMessage())
                }
            }

            let insertOrderSQL = """
                INSERT INTO sync_folder_orders (folder_sync_id, child_order_json, updated_at)
                VALUES (?, ?, ?);
                """
            var orderStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertOrderSQL, -1, &orderStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(orderStmt) }

            let encoder = JSONEncoder()
            for (folderId, order) in folderOrders {
                sqlite3_reset(orderStmt)
                sqlite3_clear_bindings(orderStmt)
                let data = try encoder.encode(order)
                let json = String(data: data, encoding: .utf8) ?? "[]"
                bindText(orderStmt, 1, folderId)
                bindText(orderStmt, 2, json)
                sqlite3_bind_double(orderStmt, 3, timestamp)
                guard sqlite3_step(orderStmt) == SQLITE_DONE else {
                    throw SQLiteStoreError.executionFailed(lastErrorMessage())
                }
            }

            try executeUnlocked("COMMIT;")
        } catch {
            try? executeUnlocked("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Per-Profile Snapshot & Folder Orders (Multi-Profile Hub-and-Spoke Sync)

    /// Migrates legacy single-profile `sync_nodes` / `sync_folder_orders` into `profile_sync_nodes`
    /// ONCE only (guarded by `legacy_single_profile_migrated` meta flag + clears legacy tables after copy),
    /// so emptying bookmarks later never resurrects stale legacy rows.
    public func migrateLegacyStateIfNeeded(toProfileKey profileKey: String) throws {
        lock.lock()
        defer { lock.unlock() }

        // Check permanent migration sentinel first.
        var flagStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM sync_meta WHERE key = 'legacy_single_profile_migrated';", -1, &flagStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(flagStmt) }
            if sqlite3_step(flagStmt) == SQLITE_ROW, columnText(flagStmt, 0) == "1" {
                return
            }
        }

        let checkSQL = "SELECT COUNT(*) FROM profile_sync_nodes;"
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, checkSQL, -1, &checkStmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(checkStmt) }
        if sqlite3_step(checkStmt) == SQLITE_ROW, sqlite3_column_int64(checkStmt, 0) > 0 {
            try? executeUnlocked("INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('legacy_single_profile_migrated', '1');")
            try? executeUnlocked("DELETE FROM sync_nodes; DELETE FROM sync_folder_orders;")
            return // Already migrated
        }

        let legacyCheckSQL = "SELECT COUNT(*) FROM sync_nodes;"
        var legacyStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, legacyCheckSQL, -1, &legacyStmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(legacyStmt) }
        guard sqlite3_step(legacyStmt) == SQLITE_ROW, sqlite3_column_int64(legacyStmt, 0) > 0 else {
            try? executeUnlocked("INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('legacy_single_profile_migrated', '1');")
            return // No legacy data to migrate
        }

        try executeUnlocked("BEGIN IMMEDIATE;")
        do {
            let copyNodesSQL = """
                INSERT OR IGNORE INTO profile_sync_nodes
                    (profile_key, sync_id, chrome_id, safari_uuid, parent_sync_id, node_type, title, url, order_index, content_hash, last_synced_at)
                SELECT ?, sync_id, chrome_id, safari_uuid, parent_sync_id, node_type, title, url, order_index, content_hash, last_synced_at
                FROM sync_nodes;
                """
            var nStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, copyNodesSQL, -1, &nStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(nStmt) }
            bindText(nStmt, 1, profileKey)
            guard sqlite3_step(nStmt) == SQLITE_DONE else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }

            let copyOrdersSQL = """
                INSERT OR IGNORE INTO profile_folder_orders (profile_key, folder_sync_id, child_order_json, updated_at)
                SELECT ?, folder_sync_id, child_order_json, updated_at
                FROM sync_folder_orders;
                """
            var oStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, copyOrdersSQL, -1, &oStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(oStmt) }
            bindText(oStmt, 1, profileKey)
            guard sqlite3_step(oStmt) == SQLITE_DONE else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }

            try executeUnlocked("DELETE FROM sync_nodes; DELETE FROM sync_folder_orders;")
            try executeUnlocked("INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('legacy_single_profile_migrated', '1');")
            try executeUnlocked("COMMIT;")
        } catch {
            try? executeUnlocked("ROLLBACK;")
            throw error
        }
    }

    public func loadBaseNodes(forProfile profileKey: String) throws -> [CanonicalNode] {
        lock.lock()
        defer { lock.unlock() }

        let sql = """
            SELECT sync_id, chrome_id, safari_uuid, parent_sync_id, node_type, title, url, order_index, content_hash, last_synced_at
            FROM profile_sync_nodes
            WHERE profile_key = ?
            ORDER BY parent_sync_id, order_index;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, profileKey)

        var nodes: [CanonicalNode] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let syncId = columnText(stmt, 0),
                  let parentSyncId = columnText(stmt, 3),
                  let typeRaw = columnText(stmt, 4),
                  let nodeType = BookmarkNodeType(rawValue: typeRaw),
                  let title = columnText(stmt, 5),
                  let contentHash = columnText(stmt, 8) else {
                continue
            }
            nodes.append(CanonicalNode(
                syncId: syncId,
                chromeId: columnText(stmt, 1),
                safariUUID: columnText(stmt, 2),
                parentSyncId: parentSyncId,
                nodeType: nodeType,
                title: title,
                url: columnText(stmt, 6),
                orderIndex: Int(sqlite3_column_int64(stmt, 7)),
                contentHash: contentHash,
                lastSyncedAt: sqlite3_column_double(stmt, 9)
            ))
        }
        return nodes
    }

    public func loadFolderOrders(forProfile profileKey: String) throws -> [String: [String]] {
        lock.lock()
        defer { lock.unlock() }

        let sql = "SELECT folder_sync_id, child_order_json FROM profile_folder_orders WHERE profile_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, profileKey)

        var result: [String: [String]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let folderId = columnText(stmt, 0),
                  let jsonStr = columnText(stmt, 1),
                  let data = jsonStr.data(using: .utf8),
                  let arr = try? JSONDecoder().decode([String].self, from: data) else {
                continue
            }
            result[folderId] = arr
        }
        return result
    }

    public func saveSyncState(
        forProfile profileKey: String,
        nodes: [CanonicalNode],
        folderOrders: [String: [String]],
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        try executeUnlocked("BEGIN IMMEDIATE;")
        do {
            var delNodeStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM profile_sync_nodes WHERE profile_key = ?;", -1, &delNodeStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(delNodeStmt) }
            bindText(delNodeStmt, 1, profileKey)
            guard sqlite3_step(delNodeStmt) == SQLITE_DONE else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }

            var delOrderStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM profile_folder_orders WHERE profile_key = ?;", -1, &delOrderStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(delOrderStmt) }
            bindText(delOrderStmt, 1, profileKey)
            guard sqlite3_step(delOrderStmt) == SQLITE_DONE else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }

            let insertNodeSQL = """
                INSERT INTO profile_sync_nodes
                    (profile_key, sync_id, chrome_id, safari_uuid, parent_sync_id, node_type, title, url, order_index, content_hash, last_synced_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            var nodeStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertNodeSQL, -1, &nodeStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(nodeStmt) }

            for node in nodes {
                sqlite3_reset(nodeStmt)
                sqlite3_clear_bindings(nodeStmt)
                bindText(nodeStmt, 1, profileKey)
                bindText(nodeStmt, 2, node.syncId)
                bindOptionalText(nodeStmt, 3, node.chromeId)
                bindOptionalText(nodeStmt, 4, node.safariUUID)
                bindText(nodeStmt, 5, node.parentSyncId)
                bindText(nodeStmt, 6, node.nodeType.rawValue)
                bindText(nodeStmt, 7, node.title)
                bindOptionalText(nodeStmt, 8, node.url)
                sqlite3_bind_int64(nodeStmt, 9, Int64(node.orderIndex))
                bindText(nodeStmt, 10, node.contentHash)
                sqlite3_bind_double(nodeStmt, 11, node.lastSyncedAt)
                guard sqlite3_step(nodeStmt) == SQLITE_DONE else {
                    throw SQLiteStoreError.executionFailed(lastErrorMessage())
                }
            }

            let insertOrderSQL = """
                INSERT INTO profile_folder_orders (profile_key, folder_sync_id, child_order_json, updated_at)
                VALUES (?, ?, ?, ?);
                """
            var orderStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertOrderSQL, -1, &orderStmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.executionFailed(lastErrorMessage())
            }
            defer { sqlite3_finalize(orderStmt) }

            let encoder = JSONEncoder()
            for (folderId, order) in folderOrders {
                sqlite3_reset(orderStmt)
                sqlite3_clear_bindings(orderStmt)
                let data = try encoder.encode(order)
                let json = String(data: data, encoding: .utf8) ?? "[]"
                bindText(orderStmt, 1, profileKey)
                bindText(orderStmt, 2, folderId)
                bindText(orderStmt, 3, json)
                sqlite3_bind_double(orderStmt, 4, timestamp)
                guard sqlite3_step(orderStmt) == SQLITE_DONE else {
                    throw SQLiteStoreError.executionFailed(lastErrorMessage())
                }
            }

            try executeUnlocked("COMMIT;")
        } catch {
            try? executeUnlocked("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Metadata Key-Value Store

    public func getMeta(_ key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }

        let sql = "SELECT value FROM sync_meta WHERE key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return columnText(stmt, 0)
        }
        return nil
    }

    public func setMeta(_ key: String, value: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let sql = "INSERT INTO sync_meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
    }

    // MARK: - Audit Logs

    public func appendLog(
        level: SyncLogLevel,
        action: String,
        source: SyncSource,
        summary: String,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        maxRetainedRows: Int = 200
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        let sql = "INSERT INTO sync_logs (timestamp, level, action, source, summary) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, timestamp)
        bindText(stmt, 2, level.rawValue)
        bindText(stmt, 3, action)
        bindText(stmt, 4, source.rawValue)
        bindText(stmt, 5, summary)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }

        // Keep log table compact so disk & memory footprint stays tiny.
        let pruneSQL = """
            DELETE FROM sync_logs
            WHERE id NOT IN (SELECT id FROM sync_logs ORDER BY id DESC LIMIT \(maxRetainedRows));
            """
        try? executeUnlocked(pruneSQL)
    }

    public func fetchRecentLogs(limit: Int = 50) throws -> [SyncLogEntry] {
        lock.lock()
        defer { lock.unlock() }

        let sql = "SELECT id, timestamp, level, action, source, summary FROM sync_logs ORDER BY id DESC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.executionFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(limit))

        var entries: [SyncLogEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let ts = sqlite3_column_double(stmt, 1)
            let level = SyncLogLevel(rawValue: columnText(stmt, 2) ?? "info") ?? .info
            let action = columnText(stmt, 3) ?? ""
            let source = SyncSource(rawValue: columnText(stmt, 4) ?? "engine") ?? .engine
            let summary = columnText(stmt, 5) ?? ""
            entries.append(SyncLogEntry(id: id, timestamp: ts, level: level, action: action, source: source, summary: summary))
        }
        return entries
    }

    // MARK: - Low-level SQLite Helpers

    private func execute(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try executeUnlocked(sql)
    }

    private func executeUnlocked(_ sql: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errPtr) != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? lastErrorMessage()
            sqlite3_free(errPtr)
            throw SQLiteStoreError.executionFailed(msg)
        }
    }

    private func lastErrorMessage() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }
}
