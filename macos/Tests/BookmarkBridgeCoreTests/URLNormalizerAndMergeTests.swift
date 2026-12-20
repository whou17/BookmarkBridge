import Foundation
import BookmarkBridgeCore

public enum URLNormalizerAndMergeSuite {
    public static func allTests() -> [TestCaseEntry] {
        [
            TestCaseEntry(name: "testSafeURLNormalization", run: testSafeURLNormalization),
            TestCaseEntry(name: "testFirstTimeUnionDeduplicatesAndUnifiesOrder", run: testFirstTimeUnionDeduplicatesAndUnifiesOrder),
            TestCaseEntry(name: "testIncrementalAddUpdateMoveDelete", run: testIncrementalAddUpdateMoveDelete),
            TestCaseEntry(name: "testMixedFolderAndBookmarkReordering", run: testMixedFolderAndBookmarkReordering),
            TestCaseEntry(name: "testConcurrentIdenticalCreationDoesNotDuplicate", run: testConcurrentIdenticalCreationDoesNotDuplicate),
            TestCaseEntry(name: "testModifyVsDeletePreservesEdit", run: testModifyVsDeletePreservesEdit),
            TestCaseEntry(name: "testDualSideConflictLWWAndTieBreaker", run: testDualSideConflictLWWAndTieBreaker),
            TestCaseEntry(name: "testCyclicFolderReparentingBrokenSafely", run: testCyclicFolderReparentingBrokenSafely),
            TestCaseEntry(name: "testDeletionCircuitBreaker", run: testDeletionCircuitBreaker),
            TestCaseEntry(name: "testSafariUUIDRegeneratingMovePreservesSyncIdWithoutDuplicating", run: testSafariUUIDRegeneratingMovePreservesSyncIdWithoutDuplicating),
            TestCaseEntry(name: "testSameFolderCloudDuplicateIsNotReplicatedAcrossBrowsers", run: testSameFolderCloudDuplicateIsNotReplicatedAcrossBrowsers),
            TestCaseEntry(name: "testSafariMoveIntoFolderWhereChromeAlreadyHasSameURLDeduplicates", run: testSafariMoveIntoFolderWhereChromeAlreadyHasSameURLDeduplicates)
        ]
    }

    static func testSafeURLNormalization() throws {
        try assertEqual(URLNormalizer.normalize("  HTTPS://GitHub.COM:443/  "), "https://github.com")
        try assertEqual(URLNormalizer.normalize("http://Example.com:80/"), "http://example.com")
        try assertEqual(URLNormalizer.normalize("https://github.com"), "https://github.com")
        // Non-root path, query, and #fragment MUST be preserved
        try assertEqual(URLNormalizer.normalize("https://Example.com/Docs/API?v=2#Auth"), "https://example.com/Docs/API?v=2#Auth")
        try assertEqual(URLNormalizer.normalize("https://example.com/a/"), "https://example.com/a/")
        try assertNil(URLNormalizer.normalize("   "))
    }

    static func testFirstTimeUnionDeduplicatesAndUnifiesOrder() throws {
        let engine = ThreeWayMergeEngine()

        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "c1", nodeType: .bookmark, title: "GitHub", url: "https://github.com/"),
                BrowserBookmarkNode(nativeId: "c2", nodeType: .folder, title: "Work", children: [
                    BrowserBookmarkNode(nativeId: "c3", nodeType: .bookmark, title: "Docs", url: "https://docs.example.com")
                ]),
                BrowserBookmarkNode(nativeId: "c4", nodeType: .bookmark, title: "ChromeOnly", url: "https://chrome.only")
            ],
            rootMenuChildren: [],
            observedAt: 100
        )

        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s1", nodeType: .folder, title: "Work", children: [
                    BrowserBookmarkNode(nativeId: "s2", nodeType: .bookmark, title: "SafariSub", url: "https://safari.sub")
                ]),
                BrowserBookmarkNode(nativeId: "s3", nodeType: .bookmark, title: "GitHub Home", url: "https://github.com"),
                BrowserBookmarkNode(nativeId: "s4", nodeType: .bookmark, title: "SafariOnly", url: "https://safari.only")
            ],
            rootMenuChildren: [],
            observedAt: 100
        )

        let plan = engine.computePlan(baseNodes: [], baseFolderOrders: [:], chrome: chrome, safari: safari, conflictPreference: .chrome, now: 100)

        try assertTrue(plan.summary.isFirstSync)
        // ZERO deletions on first sync
        try assertEqual(plan.summary.chromeDeletes, 0)
        try assertEqual(plan.summary.safariDeletes, 0)
        // Deduplicated: GitHub + Work matched (not duplicated!), Docs + ChromeOnly created on Safari, SafariSub + SafariOnly created on Chrome
        try assertEqual(plan.nextBaseNodes.count, 6)
        try assertEqual(plan.summary.safariCreates, 2) // Docs + ChromeOnly
        try assertEqual(plan.summary.chromeCreates, 2) // SafariSub + SafariOnly
        // Title conflict on GitHub resolved in favor of Chrome -> Safari updated
        try assertEqual(plan.summary.safariUpdates, 1)

        // Exact unified order for ROOT_BAR: [GitHub, SafariOnly (anchored after GitHub in Safari), Work, ChromeOnly]
        let barOrder = plan.nextFolderOrders[LogicalRoot.bar.rawValue] ?? []
        let bySyncId = Dictionary(uniqueKeysWithValues: plan.nextBaseNodes.map { ($0.syncId, $0.title) })
        let barTitles = barOrder.compactMap { bySyncId[$0] }
        try assertEqual(barTitles, ["GitHub", "SafariOnly", "Work", "ChromeOnly"])
        // Both sides get reordered if needed so their folder/bookmark order converges identically
        try assertTrue(plan.safariOperations.contains { if case .reorder(LogicalRoot.bar.rawValue, _) = $0 { return true }; return false })
    }

    static func testIncrementalAddUpdateMoveDelete() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes: [CanonicalNode] = [
            makeBase(syncId: "n1", cid: "c1", sid: "s1", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "A", url: "https://a.com", order: 0),
            makeBase(syncId: "n2", cid: "c2", sid: "s2", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "B", url: "https://b.com", order: 1),
            makeBase(syncId: "n3", cid: "c3", sid: "s3", parent: LogicalRoot.menu.rawValue, type: .bookmark, title: "C", url: "https://c.com", order: 0)
        ]
        let baseOrders: [String: [String]] = [
            LogicalRoot.bar.rawValue: ["n1", "n2"],
            LogicalRoot.menu.rawValue: ["n3"]
        ]

        // Chrome: deleted n2, added new bookmark D in bar
        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "c1", nodeType: .bookmark, title: "A", url: "https://a.com"),
                BrowserBookmarkNode(nativeId: "c4", nodeType: .bookmark, title: "D", url: "https://d.com")
            ],
            rootMenuChildren: [
                BrowserBookmarkNode(nativeId: "c3", nodeType: .bookmark, title: "C", url: "https://c.com")
            ],
            observedAt: 200
        )

        // Safari: updated n1 title to "A-Edited", moved n3 from menu to bar
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s1", nodeType: .bookmark, title: "A-Edited", url: "https://a.com"),
                BrowserBookmarkNode(nativeId: "s2", nodeType: .bookmark, title: "B", url: "https://b.com"),
                BrowserBookmarkNode(nativeId: "s3", nodeType: .bookmark, title: "C", url: "https://c.com")
            ],
            rootMenuChildren: [],
            observedAt: 205
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 210)

        // Chrome should update n1 and move n3 to bar
        try assertEqual(plan.summary.chromeUpdates, 1)
        try assertEqual(plan.summary.chromeMoves, 1)
        try assertEqual(plan.summary.chromeDeletes, 0)

        // Safari should delete n2 and create D
        try assertEqual(plan.summary.safariDeletes, 1)
        try assertEqual(plan.summary.safariCreates, 1)
        try assertEqual(plan.nextBaseNodes.count, 3) // n1, n3, D
    }

    static func testMixedFolderAndBookmarkReordering() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes: [CanonicalNode] = [
            makeBase(syncId: "f1", cid: "cf1", sid: "sf1", parent: LogicalRoot.bar.rawValue, type: .folder, title: "Dev", url: nil, order: 0),
            makeBase(syncId: "b1", cid: "cb1", sid: "sb1", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "Alpha", url: "https://alpha.test", order: 1),
            makeBase(syncId: "b2", cid: "cb2", sid: "sb2", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "Beta", url: "https://beta.test", order: 2)
        ]
        let baseOrders = [LogicalRoot.bar.rawValue: ["f1", "b1", "b2"]]

        // Chrome unchanged
        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "cf1", nodeType: .folder, title: "Dev"),
                BrowserBookmarkNode(nativeId: "cb1", nodeType: .bookmark, title: "Alpha", url: "https://alpha.test"),
                BrowserBookmarkNode(nativeId: "cb2", nodeType: .bookmark, title: "Beta", url: "https://beta.test")
            ],
            observedAt: 100
        )

        // Safari reordered: [Beta, Dev, Alpha]
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "sb2", nodeType: .bookmark, title: "Beta", url: "https://beta.test"),
                BrowserBookmarkNode(nativeId: "sf1", nodeType: .folder, title: "Dev"),
                BrowserBookmarkNode(nativeId: "sb1", nodeType: .bookmark, title: "Alpha", url: "https://alpha.test")
            ],
            observedAt: 120
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 125)

        // Zero content updates, ONLY a single reorder op targeting Chrome!
        try assertEqual(plan.summary.chromeUpdates, 0)
        try assertEqual(plan.summary.safariUpdates, 0)
        try assertEqual(plan.summary.chromeReorders, 1)
        try assertEqual(plan.summary.safariReorders, 0)
        try assertEqual(plan.nextFolderOrders[LogicalRoot.bar.rawValue], ["b2", "f1", "b1"])
        try assertEqual(plan.chromeOperations, [.reorder(parentSyncId: LogicalRoot.bar.rawValue, orderedChildSyncIds: ["b2", "f1", "b1"])])
    }

    static func testConcurrentIdenticalCreationDoesNotDuplicate() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes = [
            makeBase(syncId: "n1", cid: "c1", sid: "s1", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "Existing", url: "https://existing.test", order: 0)
        ]
        let baseOrders = [LogicalRoot.bar.rawValue: ["n1"]]

        // Both browsers independently added https://same.test while offline
        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "c1", nodeType: .bookmark, title: "Existing", url: "https://existing.test"),
                BrowserBookmarkNode(nativeId: "c2", nodeType: .bookmark, title: "Same", url: "https://same.test/")
            ],
            observedAt: 200
        )
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s1", nodeType: .bookmark, title: "Existing", url: "https://existing.test"),
                BrowserBookmarkNode(nativeId: "s2", nodeType: .bookmark, title: "Same", url: "https://same.test")
            ],
            observedAt: 200
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 210)
        try assertEqual(plan.summary.chromeCreates, 0)
        try assertEqual(plan.summary.safariCreates, 0)
        try assertEqual(plan.nextBaseNodes.count, 2)
    }

    static func testModifyVsDeletePreservesEdit() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes = [
            makeBase(syncId: "n1", cid: "c1", sid: "s1", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "Old", url: "https://old.test", order: 0)
        ]
        let baseOrders = [LogicalRoot.bar.rawValue: ["n1"]]

        // Chrome deleted n1, Safari edited its title
        let chrome = BrowserSnapshot(rootBarChildren: [], observedAt: 300)
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s1", nodeType: .bookmark, title: "Important Edit", url: "https://old.test")
            ],
            observedAt: 290
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 305)
        try assertEqual(plan.summary.conflictsResolved, 1)
        try assertEqual(plan.summary.safariDeletes, 0)
        try assertEqual(plan.summary.chromeCreates, 1)
        try assertEqual(plan.nextBaseNodes.first?.title, "Important Edit")
    }

    static func testDualSideConflictLWWAndTieBreaker() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes = [
            makeBase(syncId: "n1", cid: "c1", sid: "s1", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "Base", url: "https://x.test", order: 0)
        ]
        let baseOrders = [LogicalRoot.bar.rawValue: ["n1"]]

        let chromeNewer = BrowserSnapshot(
            rootBarChildren: [BrowserBookmarkNode(nativeId: "c1", nodeType: .bookmark, title: "FromChrome", url: "https://x.test")],
            observedAt: 500
        )
        let safariOlder = BrowserSnapshot(
            rootBarChildren: [BrowserBookmarkNode(nativeId: "s1", nodeType: .bookmark, title: "FromSafari", url: "https://x.test")],
            observedAt: 400
        )
        let plan1 = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chromeNewer, safari: safariOlder, conflictPreference: .safari, now: 510)
        try assertEqual(plan1.nextBaseNodes.first?.title, "FromChrome")
        try assertEqual(plan1.summary.safariUpdates, 1)

        // Tie timestamps obey conflictPreference
        let safariTie = BrowserSnapshot(
            rootBarChildren: [BrowserBookmarkNode(nativeId: "s1", nodeType: .bookmark, title: "FromSafari", url: "https://x.test")],
            observedAt: 500
        )
        let plan2 = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chromeNewer, safari: safariTie, conflictPreference: .safari, now: 510)
        try assertEqual(plan2.nextBaseNodes.first?.title, "FromSafari")
        try assertEqual(plan2.summary.chromeUpdates, 1)
    }

    static func testCyclicFolderReparentingBrokenSafely() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes = [
            makeBase(syncId: "fA", cid: "cA", sid: "sA", parent: LogicalRoot.bar.rawValue, type: .folder, title: "A", url: nil, order: 0),
            makeBase(syncId: "fB", cid: "cB", sid: "sB", parent: LogicalRoot.bar.rawValue, type: .folder, title: "B", url: nil, order: 1)
        ]
        let baseOrders = [LogicalRoot.bar.rawValue: ["fA", "fB"]]

        // Chrome moves A inside B
        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "cB", nodeType: .folder, title: "B", children: [
                    BrowserBookmarkNode(nativeId: "cA", nodeType: .folder, title: "A")
                ])
            ],
            observedAt: 600
        )
        // Safari moves B inside A
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "sA", nodeType: .folder, title: "A", children: [
                    BrowserBookmarkNode(nativeId: "sB", nodeType: .folder, title: "B")
                ])
            ],
            observedAt: 590
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 610)
        try assertEqual(plan.summary.cyclesBroken, 1)
        let byId = Dictionary(uniqueKeysWithValues: plan.nextBaseNodes.map { ($0.syncId, $0.parentSyncId) })
        // Chrome was newer, so Chrome's move (A -> B) wins and B stays at ROOT_BAR!
        try assertEqual(byId["fB"], LogicalRoot.bar.rawValue)
        try assertEqual(byId["fA"], "fB")
    }

    static func testDeletionCircuitBreaker() throws {
        let breaker = DeletionCircuitBreaker(config: CircuitBreakerConfig(maxDeleteCount: 10, maxDeleteRatio: 0.15))

        let smallDeletes = (0..<5).map { DeletionPreviewItem(syncId: "s\($0)", nodeType: .bookmark, title: "T\($0)", url: "https://t\($0).test") }
        try assertEqual(
            breaker.evaluate(chromeDeletePreviews: smallDeletes, existingChromeCount: 20, safariDeletePreviews: [], existingSafariCount: 20),
            .safe
        )

        let massDeletes = (0..<12).map { DeletionPreviewItem(syncId: "m\($0)", nodeType: .bookmark, title: "M\($0)", url: "https://m\($0).test") }
        let assessment = breaker.evaluate(chromeDeletePreviews: [], existingChromeCount: 20, safariDeletePreviews: massDeletes, existingSafariCount: 20)
        guard case .tripped(let trips) = assessment else {
            throw TestFailure(message: "Expected circuit breaker to trip", file: #file, line: #line)
        }
        try assertEqual(trips.count, 1)
        try assertEqual(trips[0].targetSide, .safari)
        try assertEqual(trips[0].deleteCount, 12)
        try assertEqual(trips[0].previews.count, 12)
    }

    static func testSafariUUIDRegeneratingMovePreservesSyncIdWithoutDuplicating() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes = [
            makeBase(syncId: "f-net", cid: "c-net", sid: "s-net", parent: LogicalRoot.bar.rawValue, type: .folder, title: "Network", url: nil, order: 0),
            makeBase(syncId: "bm-1", cid: "c-286", sid: "s-old-uuid", parent: LogicalRoot.menu.rawValue, type: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt", order: 0)
        ]
        let baseOrders = [
            LogicalRoot.bar.rawValue: ["f-net"],
            LogicalRoot.menu.rawValue: ["bm-1"],
            "f-net": []
        ]

        // Chrome unchanged: bm-1 is still in MENU
        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "c-net", nodeType: .folder, title: "Network", children: [])
            ],
            rootMenuChildren: [
                BrowserBookmarkNode(nativeId: "c-286", nodeType: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt")
            ],
            observedAt: 100
        )

        // Safari moved bm-1 into BAR/Network AND regenerated its WebBookmarkUUID (s-old-uuid gone, s-new-uuid created!)
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s-net", nodeType: .folder, title: "Network", children: [
                    BrowserBookmarkNode(nativeId: "s-new-uuid", nodeType: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt")
                ])
            ],
            rootMenuChildren: [],
            observedAt: 120
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 125)

        // Must be recognized as a single move on Chrome (ZERO creates, ZERO deletes, ZERO Safari ops!)
        try assertEqual(plan.summary.chromeCreates, 0)
        try assertEqual(plan.summary.chromeDeletes, 0)
        try assertEqual(plan.summary.chromeMoves, 1)
        try assertEqual(plan.summary.safariCreates, 0)
        try assertEqual(plan.summary.safariDeletes, 0)
        let movedNode = plan.nextBaseNodes.first { $0.syncId == "bm-1" }
        try assertEqual(movedNode?.safariUUID, "s-new-uuid")
        try assertEqual(movedNode?.chromeId, "c-286")
        try assertEqual(movedNode?.parentSyncId, "f-net")
    }

    static func testSameFolderCloudDuplicateIsNotReplicatedAcrossBrowsers() throws {
        let engine = ThreeWayMergeEngine()
        let baseNodes = [
            makeBase(syncId: "bm-1", cid: "c-1", sid: "s-1", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt", order: 0)
        ]
        let baseOrders = [LogicalRoot.bar.rawValue: ["bm-1"]]

        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "c-1", nodeType: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt")
            ],
            observedAt: 100
        )
        // Safari/iCloud transiently duplicates the exact same URL inside the same folder with a new UUID
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s-1", nodeType: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt"),
                BrowserBookmarkNode(nativeId: "s-dup-2", nodeType: .bookmark, title: "AI Studio", url: "https://aistudio.google.com/prompt")
            ],
            observedAt: 120
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 125)
        try assertEqual(plan.summary.chromeCreates, 0, "Transient same-folder Safari duplicate must NOT be replicated to Chrome")
        try assertEqual(plan.nextBaseNodes.count, 1)
    }

    static func testSafariMoveIntoFolderWhereChromeAlreadyHasSameURLDeduplicates() throws {
        let engine = ThreeWayMergeEngine()
        let url = "https://app.example.com/?id=demo-instance-123&regionId=1&agentId=main"
        let baseNodes = [
            makeBase(syncId: "f-net", cid: "c-net", sid: "s-net", parent: LogicalRoot.bar.rawValue, type: .folder, title: "Network", url: nil, order: 0),
            makeBase(syncId: "bm-1", cid: "497", sid: "s-6D53", parent: LogicalRoot.bar.rawValue, type: .bookmark, title: "Example Agent", url: url, order: 1)
        ]
        let baseOrders = [
            LogicalRoot.bar.rawValue: ["f-net", "bm-1"],
            "f-net": []
        ]

        // Chrome has 497 in BAR AND an external/unmatched duplicate 761 already in BAR/Network
        let chrome = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "c-net", nodeType: .folder, title: "Network", children: [
                    BrowserBookmarkNode(nativeId: "761", nodeType: .bookmark, title: "Example Agent", url: url)
                ]),
                BrowserBookmarkNode(nativeId: "497", nodeType: .bookmark, title: "Example Agent", url: url)
            ],
            observedAt: 100
        )

        // Safari moved s-6D53 from BAR into BAR/Network
        let safari = BrowserSnapshot(
            rootBarChildren: [
                BrowserBookmarkNode(nativeId: "s-net", nodeType: .folder, title: "Network", children: [
                    BrowserBookmarkNode(nativeId: "s-6D53", nodeType: .bookmark, title: "Example Agent", url: url)
                ])
            ],
            observedAt: 120
        )

        let plan = engine.computePlan(baseNodes: baseNodes, baseFolderOrders: baseOrders, chrome: chrome, safari: safari, now: 125)
        try assertEqual(plan.summary.chromeMoves, 1)
        try assertEqual(plan.summary.chromeDeletes, 1, "Duplicate 761 in destination folder must be cleaned up when moving 497 into it")
        try assertEqual(plan.ephemeralChromeIdBySyncId.values.first, "761")
        try assertEqual(plan.summary.safariCreates, 0)
        try assertEqual(plan.nextBaseNodes.count, 2) // f-net + bm-1 only
    }

    private static func makeBase(
        syncId: String,
        cid: String,
        sid: String,
        parent: String,
        type: BookmarkNodeType,
        title: String,
        url: String?,
        order: Int
    ) -> CanonicalNode {
        CanonicalNode(
            syncId: syncId,
            chromeId: cid,
            safariUUID: sid,
            parentSyncId: parent,
            nodeType: type,
            title: title,
            url: url,
            orderIndex: order,
            contentHash: URLNormalizer.contentHash(nodeType: type, title: title, url: url, parentSyncId: parent),
            lastSyncedAt: 100
        )
    }
}

#if canImport(XCTest)
import XCTest

final class URLNormalizerAndMergeXCTests: XCTestCase {
    func testAll() throws {
        for entry in URLNormalizerAndMergeSuite.allTests() {
            try entry.run()
        }
    }
}
#endif
