import Foundation
import BookmarkBridgeCore

public enum SQLiteAndBackupSuite {
    public static func allTests() -> [TestCaseEntry] {
        [
            TestCaseEntry(name: "testSQLiteRoundTripNodesOrdersMetaAndLogPruning", run: testSQLiteRoundTripNodesOrdersMetaAndLogPruning),
            TestCaseEntry(name: "testBackupManagerCreatesFilesAndPrunesTo30", run: testBackupManagerCreatesFilesAndPrunesTo30)
        ]
    }

    static func testSQLiteRoundTripNodesOrdersMetaAndLogPruning() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkBridge-SQLite-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("sync_state.sqlite")
        let store = try SQLiteStore(databaseURL: dbURL)

        let nodes = [
            CanonicalNode(
                syncId: "n1",
                chromeId: "10",
                safariUUID: "UUID-10",
                parentSyncId: LogicalRoot.bar.rawValue,
                nodeType: .bookmark,
                title: "Swift",
                url: "https://swift.org",
                orderIndex: 0,
                contentHash: "hash1",
                lastSyncedAt: 1234.5
            ),
            CanonicalNode(
                syncId: "n2",
                chromeId: "11",
                safariUUID: "UUID-11",
                parentSyncId: LogicalRoot.bar.rawValue,
                nodeType: .folder,
                title: "Reading",
                url: nil,
                orderIndex: 1,
                contentHash: "hash2",
                lastSyncedAt: 1234.5
            )
        ]
        let orders = [LogicalRoot.bar.rawValue: ["n1", "n2"]]

        try store.saveSyncState(nodes: nodes, folderOrders: orders, timestamp: 1234.5)
        try assertEqual(try store.loadBaseNodes(), nodes)
        try assertEqual(try store.loadFolderOrders(), orders)

        // Verify legacy single-profile state migrates ONCE and NEVER resurrects after clearing bookmarks
        try store.migrateLegacyStateIfNeeded(toProfileKey: "Default")
        try assertEqual(try store.loadBaseNodes(forProfile: "Default"), nodes)
        try assertEqual(try store.loadFolderOrders(forProfile: "Default"), orders)
        try assertEqual(try store.loadBaseNodes(forProfile: "Profile 1"), [])

        // Simulate user deleting all bookmarks -> profile_sync_nodes becomes empty; re-running migration must NOT resurrect old rows!
        try store.saveSyncState(forProfile: "Default", nodes: [], folderOrders: [:], timestamp: 2000)
        try store.migrateLegacyStateIfNeeded(toProfileKey: "Default")
        try assertEqual(try store.loadBaseNodes(forProfile: "Default"), [])

        try store.setMeta("bound_profile_dir", value: "Profile 1")
        try assertEqual(try store.getMeta("bound_profile_dir"), "Profile 1")

        for i in 1...60 {
            try store.appendLog(level: .info, action: "merge", source: .engine, summary: "Log \(i)", maxRetainedRows: 50)
        }
        let recent = try store.fetchRecentLogs(limit: 50)
        try assertEqual(recent.count, 50)
        try assertEqual(recent.first?.summary, "Log 60")
        try assertEqual(recent.last?.summary, "Log 11")
    }

    static func testBackupManagerCreatesFilesAndPrunesTo30() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkBridge-Backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let samplePlist = tempDir.appendingPathComponent("Bookmarks.plist")
        try Data("sample-plist-bytes".utf8).write(to: samplePlist)

        let backupsDir = tempDir.appendingPathComponent("backups")
        let manager = BackupManager(backupsDirectory: backupsDir, maxBackups: 30)
        let chromeSnap = BrowserSnapshot(rootBarChildren: [
            BrowserBookmarkNode(nativeId: "10", nodeType: .bookmark, title: "Test", url: "https://example.com")
        ])

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var lastBackupURL: URL?
        for i in 0..<35 {
            lastBackupURL = try manager.createBackup(
                safariPlistURL: samplePlist,
                chromeSnapshot: chromeSnap,
                reason: "sync-\(i)",
                chromeOpCount: 1,
                safariOpCount: 2,
                date: baseDate.addingTimeInterval(Double(i))
            )
        }

        let listed = try manager.listBackups()
        try assertEqual(listed.count, 30)
        if let latest = lastBackupURL {
            try assertTrue(FileManager.default.fileExists(atPath: latest.appendingPathComponent("Bookmarks.plist").path))
            try assertTrue(FileManager.default.fileExists(atPath: latest.appendingPathComponent("chrome_tree.json").path))
            try assertTrue(FileManager.default.fileExists(atPath: latest.appendingPathComponent("metadata.json").path))
        }
    }
}

#if canImport(XCTest)
import XCTest

final class SQLiteAndBackupXCTests: XCTestCase {
    func testAll() throws {
        for entry in SQLiteAndBackupSuite.allTests() {
            try entry.run()
        }
    }
}
#endif
