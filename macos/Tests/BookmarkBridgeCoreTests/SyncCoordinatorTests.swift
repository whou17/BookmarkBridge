import Foundation
import BookmarkBridgeCore

public enum SyncCoordinatorSuite {
    public static func allTests() -> [TestCaseEntry] {
        [
            TestCaseEntry(name: "testEndToEndFirstMergeNoOpAndIncrementalReorderAndDelete", run: testEndToEndFirstMergeNoOpAndIncrementalReorderAndDelete),
            TestCaseEntry(name: "testDeferredSafariWritePolicyQueuesAndFlushes", run: testDeferredSafariWritePolicyQueuesAndFlushes),
            TestCaseEntry(name: "testCircuitBreakerPausesAndCancelsOrApproves", run: testCircuitBreakerPausesAndCancelsOrApproves),
            TestCaseEntry(name: "testDeferredSafariWriteDoesNotDuplicateNewSafariBookmarkOnRepeatedSyncs", run: testDeferredSafariWriteDoesNotDuplicateNewSafariBookmarkOnRepeatedSyncs),
            TestCaseEntry(name: "testMultiProfileHubAndSpokeThreeWaySync", run: testMultiProfileHubAndSpokeThreeWaySync),
            TestCaseEntry(name: "testICloudSafeReadOnlyNeverWritesSafariPlistAndSyncsAllEndpoints", run: testICloudSafeReadOnlyNeverWritesSafariPlistAndSyncsAllEndpoints)
        ]
    }

    private static func makeTempEnv() throws -> (URL, URL, URL, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkBridge-Coord-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plistURL = dir.appendingPathComponent("Bookmarks.plist")
        let dbURL = dir.appendingPathComponent("sync_state.sqlite")
        let backupsURL = dir.appendingPathComponent("backups")

        let root: [String: Any] = [
            "WebBookmarkFileVersion": 1,
            "WebBookmarkType": "WebBookmarkTypeList",
            "WebBookmarkUUID": "ROOT",
            "Title": "",
            "Sync": ["ServerID": "top-sync-1"],
            "Children": [
                [
                    "WebBookmarkType": "WebBookmarkTypeList",
                    "WebBookmarkUUID": "ROOT-BAR",
                    "Title": "BookmarksBar",
                    "Children": [
                        [
                            "WebBookmarkType": "WebBookmarkTypeLeaf",
                            "WebBookmarkUUID": "SF-GH",
                            "URLString": "https://github.com",
                            "URIDictionary": ["title": "GitHub"],
                            "Sync": ["ServerID": "srv-gh", "Key": "C=GH"]
                        ],
                        [
                            "WebBookmarkType": "WebBookmarkTypeLeaf",
                            "WebBookmarkUUID": "SF-ONLY",
                            "URLString": "https://apple.com",
                            "URIDictionary": ["title": "Apple"],
                            "Sync": ["ServerID": "srv-apple", "Key": "C=Apple"]
                        ]
                    ]
                ],
                [
                    "WebBookmarkType": "WebBookmarkTypeList",
                    "WebBookmarkUUID": "ROOT-MENU",
                    "Title": "BookmarksMenu",
                    "Children": []
                ],
                [
                    "WebBookmarkType": "WebBookmarkTypeList",
                    "WebBookmarkUUID": "RL",
                    "Title": "com.apple.ReadingList",
                    "Children": []
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try data.write(to: plistURL, options: .atomic)
        return (dir, plistURL, dbURL, backupsURL)
    }

    static func testEndToEndFirstMergeNoOpAndIncrementalReorderAndDelete() throws {
        let (dir, plistURL, dbURL, backupsURL) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqlite = try SQLiteStore(databaseURL: dbURL)
        let safariStore = SafariPlistStore(plistURL: plistURL)
        let backups = BackupManager(backupsDirectory: backupsURL, maxBackups: 30)
        let coord = SyncCoordinator(
            sqliteStore: sqlite,
            safariStore: safariStore,
            backupManager: backups,
            udsServer: UDSServer(socketPath: "/tmp/bb-unused-\(UUID().uuidString.prefix(6)).sock")
        )
        coord.setSafariWritePolicy(.deferWhileSafariRunning)
        _ = coord.currentSnapshot() // flush async policy setter on serial queue
        coord.isSafariRunningProvider = { false } // Safari closed -> live flush

        // Initial Chrome tree has GitHub + ChromeOnly folder
        let chrome1 = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "C-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com/"),
                BrowserBookmarkNode(nativeId: "C-DEV", nodeType: .folder, title: "Dev", children: [
                    BrowserBookmarkNode(nativeId: "C-SWIFT", nodeType: .bookmark, title: "Swift", url: "https://swift.org")
                ])
            ],
            observedAt: 100
        )

        var appliedChromeOps1: [WirePatchOperation] = []
        let state1 = coord.runSyncOnce(chromeSnapshot: chrome1) { ops in
            appliedChromeOps1 = ops
            var created: [String: String] = [:]
            for op in ops where op.op == "createBookmark" || op.op == "createFolder" {
                if let sid = op.syncId {
                    created[sid] = "C-APPLE"
                }
            }
            return PatchAckPayload(ok: true, createdChromeIdBySyncId: created)
        }

        try assertEqual(state1.status, .idle)
        try assertEqual(try backups.listBackups().count, 1)
        try assertTrue(appliedChromeOps1.contains { $0.op == "createBookmark" && $0.title == "Apple" })

        // Verify Safari now has exact unified order: [GitHub, Apple, Dev(Swift)]
        let (safariAfter1, _) = try safariStore.readSnapshot()
        try assertEqual(safariAfter1.rootBarChildren.map(\.title), ["GitHub", "Apple", "Dev"])
        try assertEqual(safariAfter1.rootBarChildren[2].children.map(\.title), ["Swift"])
        try SafariProbeRunner.verifyPlutilLint(plistURL: plistURL)

        // Second sync with identical state on Chrome -> MUST be 100% No-Op (zero writes, zero new backups!)
        let chrome2 = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "C-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com/"),
                BrowserBookmarkNode(nativeId: "C-APPLE", nodeType: .bookmark, title: "Apple", url: "https://apple.com"),
                BrowserBookmarkNode(nativeId: "C-DEV", nodeType: .folder, title: "Dev", children: [
                    BrowserBookmarkNode(nativeId: "C-SWIFT", nodeType: .bookmark, title: "Swift", url: "https://swift.org")
                ])
            ],
            observedAt: 150
        )
        var chromePatchedOnNoOp = false
        let state2 = coord.runSyncOnce(chromeSnapshot: chrome2) { _ in
            chromePatchedOnNoOp = true
            return PatchAckPayload(ok: true)
        }
        try assertEqual(state2.status, .idle)
        try assertFalse(chromePatchedOnNoOp)
        try assertEqual(try backups.listBackups().count, 1) // Still 1 backup!

        // Third sync: User reorders Dev to front and deletes Apple on Chrome!
        let chrome3 = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "C-DEV", nodeType: .folder, title: "Dev", children: [
                    BrowserBookmarkNode(nativeId: "C-SWIFT", nodeType: .bookmark, title: "Swift", url: "https://swift.org")
                ]),
                BrowserBookmarkNode(nativeId: "C-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com/")
            ],
            observedAt: 200
        )
        let state3 = coord.runSyncOnce(chromeSnapshot: chrome3) { _ in PatchAckPayload(ok: true) }
        try assertEqual(state3.status, .idle)
        let (safariAfter3, _) = try safariStore.readSnapshot()
        try assertEqual(safariAfter3.rootBarChildren.map(\.title), ["Dev", "GitHub"])
        try SafariProbeRunner.verifyPlutilLint(plistURL: plistURL)
    }

    static func testDeferredSafariWritePolicyQueuesAndFlushes() throws {
        let (dir, plistURL, dbURL, backupsURL) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqlite = try SQLiteStore(databaseURL: dbURL)
        let safariStore = SafariPlistStore(plistURL: plistURL)
        let backups = BackupManager(backupsDirectory: backupsURL, maxBackups: 30)
        let coord = SyncCoordinator(
            sqliteStore: sqlite,
            safariStore: safariStore,
            backupManager: backups,
            udsServer: UDSServer(socketPath: "/tmp/bb-unused-\(UUID().uuidString.prefix(6)).sock")
        )
        coord.setSafariWritePolicy(.deferWhileSafariRunning)
        _ = coord.currentSnapshot()
        // Simulate Safari currently open!
        coord.isSafariRunningProvider = { true }

        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "C-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com"),
                BrowserBookmarkNode(nativeId: "C-NEW", nodeType: .bookmark, title: "QueuedItem", url: "https://queued.test")
            ],
            observedAt: 100
        )

        let stateWhileRunning = coord.runSyncOnce(chromeSnapshot: chrome) { ops in
            var created: [String: String] = [:]
            for op in ops where op.op == "createBookmark" {
                if let sid = op.syncId { created[sid] = "C-APPLE" }
            }
            return PatchAckPayload(ok: true, createdChromeIdBySyncId: created)
        }
        try assertTrue(stateWhileRunning.deferredSafariOperationCount > 0)
        // Safari file untouched while running!
        let (safariBeforeFlush, _) = try safariStore.readSnapshot()
        try assertFalse(safariBeforeFlush.rootBarChildren.contains { $0.title == "QueuedItem" })

        // Simulate Safari quit -> flush!
        coord.isSafariRunningProvider = { false }
        coord.flushDeferredSafariWrites(force: false)
        // Wait briefly for async flush on serial queue
        let afterFlush = coord.currentSnapshot()
        try assertEqual(afterFlush.deferredSafariOperationCount, 0)
        try assertEqual(afterFlush.status, .idle)

        let (safariAfterFlush, _) = try safariStore.readSnapshot()
        try assertTrue(safariAfterFlush.rootBarChildren.contains { $0.title == "QueuedItem" })
    }

    static func testCircuitBreakerPausesAndCancelsOrApproves() throws {
        let (dir, plistURL, dbURL, backupsURL) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqlite = try SQLiteStore(databaseURL: dbURL)
        let safariStore = SafariPlistStore(plistURL: plistURL)
        let backups = BackupManager(backupsDirectory: backupsURL, maxBackups: 30)
        // Use tight threshold (max 1 delete & > 20%) to verify circuit breaker cleanly
        let coord = SyncCoordinator(
            sqliteStore: sqlite,
            safariStore: safariStore,
            backupManager: backups,
            udsServer: UDSServer(socketPath: "/tmp/bb-unused-\(UUID().uuidString.prefix(6)).sock"),
            circuitBreaker: DeletionCircuitBreaker(config: CircuitBreakerConfig(maxDeleteCount: 1, maxDeleteRatio: 0.20))
        )
        coord.setSafariWritePolicy(.deferWhileSafariRunning)
        _ = coord.currentSnapshot()
        coord.isSafariRunningProvider = { false }

        // First sync establishes 2 synced nodes (GitHub + Apple)
        let chrome1 = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "C-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com"),
                BrowserBookmarkNode(nativeId: "C-APPLE", nodeType: .bookmark, title: "Apple", url: "https://apple.com")
            ],
            observedAt: 100
        )
        _ = coord.runSyncOnce(chromeSnapshot: chrome1) { _ in PatchAckPayload(ok: true) }

        // Simulate Chrome cloud glitch wiping ALL bookmarks!
        let wipedChrome = BrowserSnapshot(rootBarChildren: [], observedAt: 200)
        let trippedState = coord.runSyncOnce(chromeSnapshot: wipedChrome) { _ in PatchAckPayload(ok: true) }
        try assertEqual(trippedState.status, .pendingDeletionApproval)
        try assertNotNil(trippedState.pendingDeletionApproval)

        // Safari MUST remain completely untouched while awaiting confirmation!
        let (safariStillSafe, _) = try safariStore.readSnapshot()
        try assertEqual(safariStillSafe.rootBarChildren.count, 2)

        // Cancel deletion -> state returns to idle, Safari still safe!
        coord.cancelPendingDeletion()
        let afterCancel = coord.currentSnapshot()
        try assertEqual(afterCancel.status, .idle)
        try assertNil(afterCancel.pendingDeletionApproval)
        let (safariAfterCancel, _) = try safariStore.readSnapshot()
        try assertEqual(safariAfterCancel.rootBarChildren.count, 2)
    }

    static func testDeferredSafariWriteDoesNotDuplicateNewSafariBookmarkOnRepeatedSyncs() throws {
        let (dir, plistURL, dbURL, backupsURL) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqlite = try SQLiteStore(databaseURL: dbURL)
        let safariStore = SafariPlistStore(plistURL: plistURL)
        let backups = BackupManager(backupsDirectory: backupsURL, maxBackups: 30)
        let coord = SyncCoordinator(
            sqliteStore: sqlite,
            safariStore: safariStore,
            backupManager: backups,
            udsServer: UDSServer(socketPath: "/tmp/bb-unused-\(UUID().uuidString.prefix(6)).sock")
        )
        coord.setSafariWritePolicy(.deferWhileSafariRunning)
        _ = coord.currentSnapshot()

        // Step 0: Initial clean synced state (Safari closed -> commits base)
        coord.isSafariRunningProvider = { false }
        var liveChromeBar = [
            BrowserBookmarkNode(nativeId: "C-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com"),
            BrowserBookmarkNode(nativeId: "C-APPLE", nodeType: .bookmark, title: "Apple", url: "https://apple.com")
        ]
        _ = coord.runSyncOnce(chromeSnapshot: BrowserSnapshot(rootBarChildren: liveChromeBar, observedAt: 100)) { _ in
            PatchAckPayload(ok: true)
        }

        // Now Safari is running (deferred mode active!)
        coord.isSafariRunningProvider = { true }

        // User adds a bookmark in Chrome (will defer Safari write) AND adds a bookmark in Safari (will write to Chrome)!
        liveChromeBar.append(BrowserBookmarkNode(nativeId: "C-LOCAL", nodeType: .bookmark, title: "ChromeNew", url: "https://chromenew.test"))
        _ = try safariStore.applyInPlacePatches([
            .createBookmark(syncId: "temp", parentSyncId: LogicalRoot.bar.rawValue, title: "SafariNew", url: "https://safarinew.test", index: nil)
        ], syncIdToSafariUUID: [:])

        var nextChromeId = 500
        var totalChromeCreates = 0

        func applyToLiveChrome(_ ops: [WirePatchOperation]) -> PatchAckPayload {
            var created: [String: String] = [:]
            for op in ops {
                if op.op == "createBookmark" {
                    totalChromeCreates += 1
                    let cid = "C-\(nextChromeId)"
                    nextChromeId += 1
                    if let sid = op.syncId { created[sid] = cid }
                    liveChromeBar.append(BrowserBookmarkNode(nativeId: cid, nodeType: .bookmark, title: op.title ?? "", url: op.url))
                } else if op.op == "reorder", let orderedSyncIds = op.orderedChildSyncIds, let orderedChromeIds = op.orderedChildChromeIds {
                    var desired: [String] = []
                    for (idx, sid) in orderedSyncIds.enumerated() {
                        let cid = created[sid] ?? (idx < orderedChromeIds.count ? orderedChromeIds[idx] : "")
                        if !cid.isEmpty { desired.append(cid) }
                    }
                    let byId = Dictionary(uniqueKeysWithValues: liveChromeBar.map { ($0.nativeId, $0) })
                    liveChromeBar = desired.compactMap { byId[$0] }
                }
            }
            return PatchAckPayload(ok: true, createdChromeIdBySyncId: created)
        }

        // Sync #1: Should create SafariNew on Chrome ONCE and defer ChromeNew for Safari
        let s1 = coord.runSyncOnce(chromeSnapshot: BrowserSnapshot(rootBarChildren: liveChromeBar, observedAt: 200), applyChromePatch: applyToLiveChrome)
        try assertEqual(totalChromeCreates, 1, "Sync #1 should create SafariNew on Chrome once")
        try assertTrue(s1.deferredSafariOperationCount > 0)
        let backupsAfterSync1 = try backups.listBackups().count

        // Sync #2 and Sync #3 while Safari is STILL running: MUST NOT duplicate SafariNew on Chrome or spam backups!
        _ = coord.runSyncOnce(chromeSnapshot: BrowserSnapshot(rootBarChildren: liveChromeBar, observedAt: 210), applyChromePatch: applyToLiveChrome)
        _ = coord.runSyncOnce(chromeSnapshot: BrowserSnapshot(rootBarChildren: liveChromeBar, observedAt: 220), applyChromePatch: applyToLiveChrome)

        let safariNewCopies = liveChromeBar.filter { $0.title == "SafariNew" }.count
        try assertEqual(safariNewCopies, 1, "Chrome must have exactly 1 copy of SafariNew, not duplicates!")
        try assertEqual(totalChromeCreates, 1, "Repeated syncs while Safari is deferred must NOT recreate SafariNew")
        try assertEqual(try backups.listBackups().count, backupsAfterSync1, "Repeated identical deferred syncs must not spam backups")

        // Finally Safari exits -> flush deferred queue!
        coord.isSafariRunningProvider = { false }
        coord.flushDeferredSafariWrites(force: false)
        let afterFlush = coord.currentSnapshot()
        try assertEqual(afterFlush.deferredSafariOperationCount, 0)
        let (safariFinal, _) = try safariStore.readSnapshot()
        try assertTrue(safariFinal.rootBarChildren.contains { $0.title == "ChromeNew" })
        try assertEqual(safariFinal.rootBarChildren.filter { $0.title == "SafariNew" }.count, 1)

        // Bonus check: if Safari adds another bookmark while deferred and user then deletes it on Chrome before Safari exits,
        // partial SQLite commit must prevent zombie resurrection on Chrome!
        coord.isSafariRunningProvider = { true }
        liveChromeBar.append(BrowserBookmarkNode(nativeId: "C-LOCAL-2", nodeType: .bookmark, title: "ChromeNew2", url: "https://chromenew2.test"))
        _ = try safariStore.applyInPlacePatches([
            .createBookmark(syncId: "temp2", parentSyncId: LogicalRoot.bar.rawValue, title: "SafariTransient", url: "https://transient.test", index: nil)
        ], syncIdToSafariUUID: [:])

        let createsBefore = totalChromeCreates
        _ = coord.runSyncOnce(chromeSnapshot: BrowserSnapshot(rootBarChildren: liveChromeBar, observedAt: 300), applyChromePatch: applyToLiveChrome)
        try assertEqual(totalChromeCreates, createsBefore + 1)

        // User deletes SafariTransient on Chrome while Safari is STILL running!
        liveChromeBar.removeAll { $0.title == "SafariTransient" }
        _ = coord.runSyncOnce(chromeSnapshot: BrowserSnapshot(rootBarChildren: liveChromeBar, observedAt: 310), applyChromePatch: applyToLiveChrome)
        try assertEqual(totalChromeCreates, createsBefore + 1, "Deleting a just-synced Safari bookmark on Chrome while deferred must NOT resurrect it!")
        try assertEqual(liveChromeBar.filter { $0.title == "SafariTransient" }.count, 0)
    }

    static func testMultiProfileHubAndSpokeThreeWaySync() throws {
        let (dir, plistURL, dbURL, backupsURL) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqlite = try SQLiteStore(databaseURL: dbURL)
        let safariStore = SafariPlistStore(plistURL: plistURL)
        let backups = BackupManager(backupsDirectory: backupsURL, maxBackups: 30)
        let coord = SyncCoordinator(
            sqliteStore: sqlite,
            safariStore: safariStore,
            backupManager: backups,
            udsServer: UDSServer(socketPath: "/tmp/bb-unused-\(UUID().uuidString.prefix(6)).sock")
        )
        coord.setSafariWritePolicy(.deferWhileSafariRunning)
        _ = coord.currentSnapshot()
        coord.isSafariRunningProvider = { false }

        // Profile A (Default) has GitHub + OnlyA
        var profileABar = [
            BrowserBookmarkNode(nativeId: "A-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com"),
            BrowserBookmarkNode(nativeId: "A-ONLY", nodeType: .bookmark, title: "OnlyA", url: "https://only-a.test")
        ]
        // Profile B (Profile 1) has Apple + OnlyB
        var profileBBar = [
            BrowserBookmarkNode(nativeId: "B-APPLE", nodeType: .bookmark, title: "Apple", url: "https://apple.com"),
            BrowserBookmarkNode(nativeId: "B-ONLY", nodeType: .bookmark, title: "OnlyB", url: "https://only-b.test")
        ]

        var idCounter = 1000
        func makeApplier(for bar: UnsafeMutablePointer<[BrowserBookmarkNode]>) -> ([WirePatchOperation]) -> PatchAckPayload {
            return { ops in
                var created: [String: String] = [:]
                for op in ops {
                    switch op.op {
                    case "createBookmark":
                        idCounter += 1
                        let cid = "C-\(idCounter)"
                        if let sid = op.syncId { created[sid] = cid }
                        bar.pointee.append(BrowserBookmarkNode(nativeId: cid, nodeType: .bookmark, title: op.title ?? "", url: op.url))
                    case "delete":
                        if let cid = op.chromeId {
                            bar.pointee.removeAll { $0.nativeId == cid }
                        }
                    case "reorder":
                        if let sids = op.orderedChildSyncIds, let cids = op.orderedChildChromeIds {
                            var desired: [String] = []
                            for (i, sid) in sids.enumerated() {
                                let cid = created[sid] ?? (i < cids.count ? cids[i] : "")
                                if !cid.isEmpty { desired.append(cid) }
                            }
                            let byId = Dictionary(uniqueKeysWithValues: bar.pointee.map { ($0.nativeId, $0) })
                            bar.pointee = desired.compactMap { byId[$0] }
                        }
                    default:
                        break
                    }
                }
                return PatchAckPayload(ok: true, createdChromeIdBySyncId: created)
            }
        }

        // 1. Initial hub-and-spoke convergence: Default <-> Safari, Profile 1 <-> Safari, Default <-> Safari
        withUnsafeMutablePointer(to: &profileABar) { ptrA in
            withUnsafeMutablePointer(to: &profileBBar) { ptrB in
                _ = coord.runSyncOnce(profileKey: "Default", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrA.pointee, observedAt: 100), applyChromePatch: makeApplier(for: ptrA))
                _ = coord.runSyncOnce(profileKey: "Profile 1", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrB.pointee, observedAt: 105), applyChromePatch: makeApplier(for: ptrB))
                _ = coord.runSyncOnce(profileKey: "Default", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrA.pointee, observedAt: 110), applyChromePatch: makeApplier(for: ptrA))
            }
        }

        let (safariAfterUnion, _) = try safariStore.readSnapshot()
        let expectedTitles = safariAfterUnion.rootBarChildren.map(\.title)
        try assertEqual(Set(expectedTitles), Set(["GitHub", "Apple", "OnlyA", "OnlyB"]))
        try assertEqual(expectedTitles.count, 4, "Safari must have exactly 4 deduplicated bookmarks")
        try assertEqual(profileABar.map(\.title), expectedTitles, "Profile A must match Safari exact order & items")
        try assertEqual(profileBBar.map(\.title), expectedTitles, "Profile B must match Safari exact order & items")

        // 2. Profile A deletes OnlyB and moves OnlyA to the very front -> propagates to Safari AND Profile B!
        profileABar.removeAll { $0.title == "OnlyB" }
        if let idx = profileABar.firstIndex(where: { $0.title == "OnlyA" }) {
            let item = profileABar.remove(at: idx)
            profileABar.insert(item, at: 0)
        }

        withUnsafeMutablePointer(to: &profileABar) { ptrA in
            withUnsafeMutablePointer(to: &profileBBar) { ptrB in
                _ = coord.runSyncOnce(profileKey: "Default", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrA.pointee, observedAt: 200), applyChromePatch: makeApplier(for: ptrA))
                _ = coord.runSyncOnce(profileKey: "Profile 1", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrB.pointee, observedAt: 205), applyChromePatch: makeApplier(for: ptrB))
            }
        }

        let (safariFinal, _) = try safariStore.readSnapshot()
        let finalExpected = profileABar.map(\.title)
        try assertEqual(finalExpected.count, 3)
        try assertEqual(finalExpected.first, "OnlyA")
        try assertEqual(safariFinal.rootBarChildren.map(\.title), finalExpected, "Safari must reflect Profile A delete + reorder")
        try assertEqual(profileBBar.map(\.title), finalExpected, "Profile B must reflect Profile A delete + reorder identically")
        try SafariProbeRunner.verifyPlutilLint(plistURL: plistURL)
    }

    static func testICloudSafeReadOnlyNeverWritesSafariPlistAndSyncsAllEndpoints() throws {
        let (dir, plistURL, dbURL, backupsURL) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqlite = try SQLiteStore(databaseURL: dbURL)
        let safariStore = SafariPlistStore(plistURL: plistURL)
        let backups = BackupManager(backupsDirectory: backupsURL, maxBackups: 30)
        // Default policy MUST be .iCloudSafeReadOnly!
        let coord = SyncCoordinator(
            sqliteStore: sqlite,
            safariStore: safariStore,
            backupManager: backups,
            udsServer: UDSServer(socketPath: "/tmp/bb-unused-\(UUID().uuidString.prefix(6)).sock")
        )
        try assertEqual(coord.currentSnapshot().safariWritePolicy, .iCloudSafeReadOnly)

        let initialSafariHash = URLNormalizer.sha256Hex(try Data(contentsOf: plistURL))

        var profileABar = [
            BrowserBookmarkNode(nativeId: "A-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com"),
            BrowserBookmarkNode(nativeId: "A-CHROME", nodeType: .bookmark, title: "ChromeOnly", url: "https://chrome-only.test")
        ]
        var profileBBar = [
            BrowserBookmarkNode(nativeId: "B-GH", nodeType: .bookmark, title: "GitHub", url: "https://github.com")
        ]

        var idCounter = 2000
        func makeApplier(for bar: UnsafeMutablePointer<[BrowserBookmarkNode]>) -> ([WirePatchOperation]) -> PatchAckPayload {
            return { ops in
                var created: [String: String] = [:]
                for op in ops {
                    switch op.op {
                    case "createBookmark":
                        idCounter += 1
                        let cid = "C-\(idCounter)"
                        if let sid = op.syncId { created[sid] = cid }
                        bar.pointee.append(BrowserBookmarkNode(nativeId: cid, nodeType: .bookmark, title: op.title ?? "", url: op.url))
                    case "delete":
                        if let cid = op.chromeId {
                            bar.pointee.removeAll { $0.nativeId == cid }
                        }
                    case "reorder":
                        if let sids = op.orderedChildSyncIds, let cids = op.orderedChildChromeIds {
                            var desired: [String] = []
                            for (i, sid) in sids.enumerated() {
                                let cid = created[sid] ?? (i < cids.count ? cids[i] : "")
                                if !cid.isEmpty { desired.append(cid) }
                            }
                            let byId = Dictionary(uniqueKeysWithValues: bar.pointee.map { ($0.nativeId, $0) })
                            bar.pointee = desired.compactMap { byId[$0] }
                        }
                    default:
                        break
                    }
                }
                return PatchAckPayload(ok: true, createdChromeIdBySyncId: created)
            }
        }

        // 1. First sync: Safari [GitHub, Apple] + Profile A [GitHub, ChromeOnly] + Profile B [GitHub]
        withUnsafeMutablePointer(to: &profileABar) { ptrA in
            withUnsafeMutablePointer(to: &profileBBar) { ptrB in
                _ = coord.runSyncOnce(profileKey: "Default", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrA.pointee, observedAt: 100), applyChromePatch: makeApplier(for: ptrA))
                _ = coord.runSyncOnce(profileKey: "Profile 1", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrB.pointee, observedAt: 105), applyChromePatch: makeApplier(for: ptrB))
                _ = coord.runSyncOnce(profileKey: "Default", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrA.pointee, observedAt: 110), applyChromePatch: makeApplier(for: ptrA))
            }
        }

        // CRITICAL: Bookmarks.plist must be BYTE-FOR-BYTE untouched!
        try assertEqual(URLNormalizer.sha256Hex(try Data(contentsOf: plistURL)), initialSafariHash, "iCloud-safe mode must NEVER mutate Bookmarks.plist!")
        // Both Chrome profiles must have GitHub, Apple (from Safari), AND ChromeOnly (from Profile A -> Profile B)!
        try assertEqual(Set(profileABar.map(\.title)), Set(["GitHub", "Apple", "ChromeOnly"]))
        try assertEqual(profileBBar.map(\.title), profileABar.map(\.title))

        // 2. User edits inside Safari directly (simulated): Safari adds "FromIPhone" and deletes "Apple"!
        _ = try safariStore.applyInPlacePatches([
            .createBookmark(syncId: "iphone-1", parentSyncId: LogicalRoot.bar.rawValue, title: "FromIPhone", url: "https://iphone.test", index: nil),
            .delete(syncId: "apple")
        ], syncIdToSafariUUID: ["apple": "SF-ONLY"])
        let afterUserSafariEditHash = URLNormalizer.sha256Hex(try Data(contentsOf: plistURL))

        withUnsafeMutablePointer(to: &profileABar) { ptrA in
            withUnsafeMutablePointer(to: &profileBBar) { ptrB in
                _ = coord.runSyncOnce(profileKey: "Default", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrA.pointee, observedAt: 200), applyChromePatch: makeApplier(for: ptrA))
                _ = coord.runSyncOnce(profileKey: "Profile 1", chromeSnapshot: BrowserSnapshot(rootBarChildren: ptrB.pointee, observedAt: 205), applyChromePatch: makeApplier(for: ptrB))
            }
        }

        // Bookmarks.plist STILL untouched by BookmarkBridge!
        try assertEqual(URLNormalizer.sha256Hex(try Data(contentsOf: plistURL)), afterUserSafariEditHash)
        // Both Chrome profiles received "FromIPhone", deleted "Apple", AND preserved "ChromeOnly" (never falsely deleted by Safari)!
        try assertEqual(Set(profileABar.map(\.title)), Set(["GitHub", "ChromeOnly", "FromIPhone"]))
        try assertEqual(profileBBar.map(\.title), profileABar.map(\.title))

        // 3. Export Netscape HTML for official Safari import
        let htmlURL = dir.appendingPathComponent("export.html")
        try coord.exportBookmarksHTML(to: htmlURL)
        let html = try String(contentsOf: htmlURL, encoding: .utf8)
        try assertTrue(html.contains("<!DOCTYPE NETSCAPE-Bookmark-file-1>"))
        try assertTrue(html.contains("\t<HTML>"))
        try assertTrue(html.contains("ChromeOnly"))
        try assertTrue(html.contains("FromIPhone"))

        // 4. Verify NetscapeBookmarkHTMLExporter filters javascript: bookmarklets that crash Safari's importer
        let filteredHTML = NetscapeBookmarkHTMLExporter.renderHTML(from: BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "ok", nodeType: .bookmark, title: "Safe", url: "https://example.com/"),
                BrowserBookmarkNode(nativeId: "js", nodeType: .bookmark, title: "UnsafeBookmarklet", url: "javascript:(function(){alert('hi')})();")
            ],
            observedAt: 300
        ))
        try assertTrue(filteredHTML.contains("https://example.com/"))
        try assertTrue(!filteredHTML.contains("javascript:"), "Exporter must strip javascript: URLs that crash Safari importer")
        try assertTrue(!filteredHTML.contains("UnsafeBookmarklet"))
    }
}

#if canImport(XCTest)
import XCTest

final class SyncCoordinatorXCTests: XCTestCase {
    func testAll() throws {
        for entry in SyncCoordinatorSuite.allTests() {
            try entry.run()
        }
    }
}
#endif
