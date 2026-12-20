import Foundation
import BookmarkBridgeCore

public enum SafariPlistStoreSuite {
    public static func allTests() -> [TestCaseEntry] {
        [
            TestCaseEntry(name: "testReadSnapshotExtractsOnlyBarAndMenu", run: testReadSnapshotExtractsOnlyBarAndMenu),
            TestCaseEntry(name: "testInPlacePatchPreservesSyncReadingListHistoryAndPlutilLint", run: testInPlacePatchPreservesSyncReadingListHistoryAndPlutilLint)
        ]
    }

    private static func makeTempFixture() throws -> (URL, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkBridge-Phase1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let plistURL = tempDir.appendingPathComponent("Bookmarks.plist")

        let serverBlob = Data([0x01, 0x02, 0x03, 0xFE, 0xFF, 0x42])
        let rootSync: [String: Any] = [
            "ServerID": "root-server-id-001",
            "ServerData": serverBlob,
            "Key": "C=RootSyncKey"
        ]

        let barBookmark1: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeLeaf",
            "WebBookmarkUUID": "UUID-BAR-BM-1",
            "URLString": "https://github.com",
            "URIDictionary": ["title": "GitHub"],
            "Sync": [
                "ServerID": "srv-bar-bm-1",
                "ServerData": Data([0xAA, 0xBB, 0xCC]),
                "Key": "C=BarBM1"
            ],
            "imageURL": "https://github.com/favicon.ico"
        ]

        let barBookmark2: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeLeaf",
            "WebBookmarkUUID": "UUID-BAR-BM-2",
            "URLString": "https://developer.apple.com",
            "URIDictionary": ["title": "Apple Developer"],
            "Sync": [
                "ServerID": "srv-bar-bm-2",
                "ServerData": Data([0x10, 0x20]),
                "Key": "C=BarBM2"
            ]
        ]

        let barFolder: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList",
            "WebBookmarkUUID": "UUID-BAR-FOLDER-1",
            "Title": "Dev",
            "Sync": [
                "ServerID": "srv-bar-folder-1",
                "ServerData": Data([0x30, 0x40]),
                "Key": "C=BarFolder1"
            ],
            "Children": [
                [
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "WebBookmarkUUID": "UUID-DEV-SWIFT",
                    "URLString": "https://swift.org",
                    "URIDictionary": ["title": "Swift.org"],
                    "Sync": ["ServerID": "srv-swift", "Key": "C=Swift"]
                ]
            ]
        ]

        let bookmarksBar: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList",
            "WebBookmarkUUID": "UUID-ROOT-BAR",
            "Title": "BookmarksBar",
            "Sync": ["ServerID": "srv-root-bar", "Key": "C=Bar"],
            "Children": [barBookmark1, barFolder, barBookmark2]
        ]

        let bookmarksMenu: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList",
            "WebBookmarkUUID": "UUID-ROOT-MENU",
            "Title": "BookmarksMenu",
            "Sync": ["ServerID": "srv-root-menu", "Key": "C=Menu"],
            "Children": [
                [
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "WebBookmarkUUID": "UUID-MENU-BM-1",
                    "URLString": "https://news.ycombinator.com",
                    "URIDictionary": ["title": "Hacker News"],
                    "Sync": ["ServerID": "srv-hn", "Key": "C=HN"]
                ]
            ]
        ]

        let readingList: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList",
            "WebBookmarkUUID": "UUID-READING-LIST",
            "Title": "com.apple.ReadingList",
            "ShouldOmitFromUI": true,
            "Children": [
                [
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "WebBookmarkUUID": "UUID-RL-ITEM-1",
                    "URLString": "https://example.com/article",
                    "URIDictionary": ["title": "Saved Article"],
                    "ReadingList": ["PreviewText": "Great read"],
                    "ReadingListNonSync": ["ArchiveOnDisk": true]
                ]
            ]
        ]

        let historyProxy: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeProxy",
            "WebBookmarkIdentifier": "History",
            "WebBookmarkUUID": "UUID-HISTORY",
            "Title": "History"
        ]

        let root: [String: Any] = [
            "WebBookmarkFileVersion": 1,
            "WebBookmarkType": "WebBookmarkTypeList",
            "WebBookmarkUUID": "UUID-ROOT",
            "Title": "",
            "Sync": rootSync,
            "Children": [historyProxy, bookmarksBar, bookmarksMenu, readingList]
        ]

        let binaryData = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try binaryData.write(to: plistURL, options: .atomic)
        return (tempDir, plistURL)
    }

    static func testReadSnapshotExtractsOnlyBarAndMenu() throws {
        let (tempDir, plistURL) = try makeTempFixture()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SafariPlistStore(plistURL: plistURL)
        let (snapshot, hash) = try store.readSnapshot()
        try assertFalse(hash.isEmpty)

        try assertEqual(snapshot.rootBarChildren.count, 3)
        try assertEqual(snapshot.rootBarChildren[0].title, "GitHub")
        try assertEqual(snapshot.rootBarChildren[0].url, "https://github.com")
        try assertEqual(snapshot.rootBarChildren[1].nodeType, .folder)
        try assertEqual(snapshot.rootBarChildren[1].title, "Dev")
        try assertEqual(snapshot.rootBarChildren[1].children.first?.title, "Swift.org")
        try assertEqual(snapshot.rootBarChildren[2].title, "Apple Developer")

        try assertEqual(snapshot.rootMenuChildren.count, 1)
        try assertEqual(snapshot.rootMenuChildren[0].title, "Hacker News")
    }

    static func testInPlacePatchPreservesSyncReadingListHistoryAndPlutilLint() throws {
        let (tempDir, plistURL) = try makeTempFixture()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SafariPlistStore(plistURL: plistURL)
        let syncMap: [String: String] = [
            "s-bar-bm-1": "UUID-BAR-BM-1",
            "s-bar-folder-1": "UUID-BAR-FOLDER-1",
            "s-dev-swift": "UUID-DEV-SWIFT",
            "s-bar-bm-2": "UUID-BAR-BM-2",
            "s-menu-bm-1": "UUID-MENU-BM-1"
        ]

        let ops: [PatchOperation] = [
            .createFolder(syncId: "s-new-folder", parentSyncId: LogicalRoot.menu.rawValue, title: "AI Tools", index: nil),
            .createBookmark(syncId: "s-new-bm", parentSyncId: "s-new-folder", title: "Antigravity", url: "https://deepmind.google", index: nil),
            .update(syncId: "s-bar-bm-1", title: "GitHub Home", url: "https://github.com/explore"),
            .move(syncId: "s-menu-bm-1", newParentSyncId: LogicalRoot.bar.rawValue, index: 0),
            .reorder(parentSyncId: LogicalRoot.bar.rawValue, orderedChildSyncIds: [
                "s-bar-bm-2", "s-menu-bm-1", "s-bar-folder-1", "s-bar-bm-1"
            ]),
            .delete(syncId: "s-dev-swift")
        ]

        let result = try store.applyInPlacePatches(ops, syncIdToSafariUUID: syncMap)
        try assertEqual(result.createdUUIDBySyncId.count, 2)
        try assertNotNil(result.createdUUIDBySyncId["s-new-folder"])
        try assertNotNil(result.createdUUIDBySyncId["s-new-bm"])

        // 1. plutil -lint validation
        try SafariProbeRunner.verifyPlutilLint(plistURL: plistURL)

        // 2. Verify snapshot reflects exact operations & mixed folder/bookmark ordering
        let (afterSnap, afterHash) = try store.readSnapshot()
        try assertEqual(afterHash, result.writtenDataSHA256)
        try assertEqual(afterSnap.rootBarChildren.map(\.title), [
            "Apple Developer",
            "Hacker News",
            "Dev",
            "GitHub Home"
        ])
        try assertEqual(afterSnap.rootBarChildren[3].url, "https://github.com/explore")
        try assertEqual(afterSnap.rootBarChildren[2].children.count, 0)

        try assertEqual(afterSnap.rootMenuChildren.count, 1)
        try assertEqual(afterSnap.rootMenuChildren[0].title, "AI Tools")
        try assertEqual(afterSnap.rootMenuChildren[0].children.first?.title, "Antigravity")

        // 3. Raw plist verification: binary format, Sync dicts, unknown keys, ReadingList & History
        let rawData = try Data(contentsOf: plistURL)
        var format: PropertyListSerialization.PropertyListFormat = .xml
        let rawObj = try PropertyListSerialization.propertyList(from: rawData, options: [], format: &format) as! [String: Any]
        try assertEqual(format, .binary)

        let topSync = rawObj["Sync"] as? [String: Any]
        try assertEqual(topSync?["ServerID"] as? String, "root-server-id-001")
        try assertEqual(topSync?["ServerData"] as? Data, Data([0x01, 0x02, 0x03, 0xFE, 0xFF, 0x42]))

        let topChildren = rawObj["Children"] as! [[String: Any]]
        try assertEqual(topChildren.count, 4)
        try assertEqual(topChildren[0]["WebBookmarkIdentifier"] as? String, "History")

        let rl = topChildren[3]
        try assertEqual(rl["Title"] as? String, "com.apple.ReadingList")
        let rlItems = rl["Children"] as! [[String: Any]]
        try assertEqual(rlItems.count, 1)
        try assertEqual((rlItems[0]["ReadingList"] as? [String: Any])?["PreviewText"] as? String, "Great read")

        let barChildren = topChildren[1]["Children"] as! [[String: Any]]
        let updatedGitHub = barChildren[3]
        try assertEqual((updatedGitHub["Sync"] as? [String: Any])?["ServerID"] as? String, "srv-bar-bm-1")
        try assertEqual((updatedGitHub["Sync"] as? [String: Any])?["ServerData"] as? Data, Data([0xAA, 0xBB, 0xCC]))
        try assertEqual(updatedGitHub["imageURL"] as? String, "https://github.com/favicon.ico")

        let movedHN = barChildren[1]
        try assertEqual((movedHN["Sync"] as? [String: Any])?["ServerID"] as? String, "srv-hn")

        let menuChildren = topChildren[2]["Children"] as! [[String: Any]]
        try assertNil(menuChildren[0]["Sync"])
        let newFolderChildren = menuChildren[0]["Children"] as! [[String: Any]]
        try assertNil(newFolderChildren[0]["Sync"])
    }
}

#if canImport(XCTest)
import XCTest

final class SafariPlistStoreXCTests: XCTestCase {
    func testAll() throws {
        for entry in SafariPlistStoreSuite.allTests() {
            try entry.run()
        }
    }
}
#endif
