import Foundation

/// The two synchronized logical roots shared between Chrome and Safari.
public enum LogicalRoot: String, Codable, CaseIterable, Sendable {
    case bar = "ROOT_BAR"
    case menu = "ROOT_MENU"

    public var safariTitle: String {
        switch self {
        case .bar: return "BookmarksBar"
        case .menu: return "BookmarksMenu"
        }
    }

    public var chromeFolderType: String {
        switch self {
        case .bar: return "bookmarks-bar"
        case .menu: return "other"
        }
    }

    public var fallbackChromeId: String {
        switch self {
        case .bar: return "1"
        case .menu: return "2"
        }
    }

    public static func from(safariTitle: String) -> LogicalRoot? {
        switch safariTitle {
        case "BookmarksBar": return .bar
        case "BookmarksMenu": return .menu
        default: return nil
        }
    }
}

public enum BookmarkNodeType: String, Codable, Equatable, Sendable {
    case folder
    case bookmark
}

public enum SyncSource: String, Codable, Equatable, Sendable {
    case chrome
    case safari
    case engine
}

public enum ConflictPreference: String, Codable, Equatable, Sendable {
    case chrome
    case safari
}

public enum SafariWritePolicy: String, Codable, Equatable, Sendable {
    /// Default iCloud-safe mode: reads Safari/iCloud changes in real time and syncs Chrome profiles
    /// with each other via an internal canonical hub, NEVER directly mutating Bookmarks.plist.
    case iCloudSafeReadOnly
    /// Local/non-iCloud mode: queues Chrome -> Safari plist writes while Safari is running and flushes on Safari exit.
    case deferWhileSafariRunning
    /// Local/non-iCloud mode: patches ~/Library/Safari/Bookmarks.plist immediately when changes arrive.
    case live
}

/// Persisted base snapshot record stored in SQLite (`sync_nodes`).
public struct CanonicalNode: Codable, Equatable, Sendable {
    public var syncId: String
    public var chromeId: String?
    public var safariUUID: String?
    public var parentSyncId: String
    public var nodeType: BookmarkNodeType
    public var title: String
    public var url: String?
    public var orderIndex: Int
    public var contentHash: String
    public var lastSyncedAt: TimeInterval

    public init(
        syncId: String,
        chromeId: String? = nil,
        safariUUID: String? = nil,
        parentSyncId: String,
        nodeType: BookmarkNodeType,
        title: String,
        url: String? = nil,
        orderIndex: Int,
        contentHash: String,
        lastSyncedAt: TimeInterval
    ) {
        self.syncId = syncId
        self.chromeId = chromeId
        self.safariUUID = safariUUID
        self.parentSyncId = parentSyncId
        self.nodeType = nodeType
        self.title = title
        self.url = url
        self.orderIndex = orderIndex
        self.contentHash = contentHash
        self.lastSyncedAt = lastSyncedAt
    }
}

/// Tree representation of a bookmark or folder read directly from Chrome or Safari.
public struct BrowserBookmarkNode: Codable, Equatable, Sendable {
    public var nativeId: String
    public var nodeType: BookmarkNodeType
    public var title: String
    public var url: String?
    /// Timestamp in seconds since 1970 (if available from browser metadata).
    public var dateAdded: TimeInterval?
    public var children: [BrowserBookmarkNode]

    public init(
        nativeId: String,
        nodeType: BookmarkNodeType,
        title: String,
        url: String? = nil,
        dateAdded: TimeInterval? = nil,
        children: [BrowserBookmarkNode] = []
    ) {
        self.nativeId = nativeId
        self.nodeType = nodeType
        self.title = title
        self.url = url
        self.dateAdded = dateAdded
        self.children = children
    }
}

/// Full snapshot of the two synced roots from one browser side.
public struct BrowserSnapshot: Codable, Equatable, Sendable {
    public var rootBarChildren: [BrowserBookmarkNode]
    public var rootMenuChildren: [BrowserBookmarkNode]
    public var observedAt: TimeInterval
    public var rootBarDateAdded: TimeInterval?
    public var rootMenuDateAdded: TimeInterval?

    public init(
        rootBarChildren: [BrowserBookmarkNode] = [],
        rootMenuChildren: [BrowserBookmarkNode] = [],
        observedAt: TimeInterval = Date().timeIntervalSince1970,
        rootBarDateAdded: TimeInterval? = nil,
        rootMenuDateAdded: TimeInterval? = nil
    ) {
        self.rootBarChildren = rootBarChildren
        self.rootMenuChildren = rootMenuChildren
        self.observedAt = observedAt
        self.rootBarDateAdded = rootBarDateAdded
        self.rootMenuDateAdded = rootMenuDateAdded
    }

    public func children(for root: LogicalRoot) -> [BrowserBookmarkNode] {
        switch root {
        case .bar: return rootBarChildren
        case .menu: return rootMenuChildren
        }
    }

    public var totalNodeCount: Int {
        func count(_ nodes: [BrowserBookmarkNode]) -> Int {
            nodes.reduce(0) { $0 + 1 + count($1.children) }
        }
        return count(rootBarChildren) + count(rootMenuChildren)
    }
}

/// Ordered, side-agnostic patch operation generated by `ThreeWayMergeEngine`.
public enum PatchOperation: Codable, Equatable, Sendable {
    case createFolder(syncId: String, parentSyncId: String, title: String, index: Int?)
    case createBookmark(syncId: String, parentSyncId: String, title: String, url: String, index: Int?)
    case update(syncId: String, title: String, url: String?)
    case move(syncId: String, newParentSyncId: String, index: Int?)
    case reorder(parentSyncId: String, orderedChildSyncIds: [String])
    case delete(syncId: String)

    public var isDelete: Bool {
        if case .delete = self { return true }
        return false
    }
}

/// Preview entry for deletion circuit breaker alerts.
public struct DeletionPreviewItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { syncId }
    public let syncId: String
    public let nodeType: BookmarkNodeType
    public let title: String
    public let url: String?

    public init(syncId: String, nodeType: BookmarkNodeType, title: String, url: String?) {
        self.syncId = syncId
        self.nodeType = nodeType
        self.title = title
        self.url = url
    }
}

public enum SyncLogLevel: String, Codable, Equatable, Sendable {
    case info
    case warning
    case error
}

public struct SyncLogEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: Int64
    public let timestamp: TimeInterval
    public let level: SyncLogLevel
    public let action: String
    public let source: SyncSource
    public let summary: String

    public init(
        id: Int64 = 0,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        level: SyncLogLevel,
        action: String,
        source: SyncSource,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.action = action
        self.source = source
        self.summary = summary
    }
}
