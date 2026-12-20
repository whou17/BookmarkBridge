import Foundation

public enum SafariPlistError: Error, LocalizedError, Equatable {
    case fileNotFound(String)
    case permissionDenied(String)
    case invalidRootStructure
    case missingLogicalRoot(LogicalRoot)
    case nodeNotFound(String)
    case parentNotFound(String)
    case serializationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Safari Bookmarks.plist not found at \(path)"
        case .permissionDenied(let path):
            return "Full Disk Access permission denied for \(path)"
        case .invalidRootStructure:
            return "Bookmarks.plist root is not a valid dictionary with Children"
        case .missingLogicalRoot(let root):
            return "Required Safari root folder '\(root.safariTitle)' not found"
        case .nodeNotFound(let id):
            return "Safari bookmark node not found: \(id)"
        case .parentNotFound(let id):
            return "Safari parent container not found: \(id)"
        case .serializationFailed(let detail):
            return "Failed to serialize Bookmarks.plist: \(detail)"
        }
    }
}

public struct SafariPatchResult: Equatable, Sendable {
    /// Maps newly created node `syncId` -> generated Safari `WebBookmarkUUID`.
    public let createdUUIDBySyncId: [String: String]
    /// SHA-256 hex hash of the bytes atomically written to disk (used for echo suppression).
    public let writtenDataSHA256: String
    /// Number of operations applied.
    public let appliedOperationCount: Int

    public init(
        createdUUIDBySyncId: [String: String],
        writtenDataSHA256: String,
        appliedOperationCount: Int
    ) {
        self.createdUUIDBySyncId = createdUUIDBySyncId
        self.writtenDataSHA256 = writtenDataSHA256
        self.appliedOperationCount = appliedOperationCount
    }
}

/// Reads and in-place patches macOS Safari `Bookmarks.plist` while strictly preserving
/// iCloud `Sync` metadata (`ServerID`, `ServerData`, `Key`, `Data`), `com.apple.ReadingList`,
/// `History`, and all unknown dictionary keys and plist format.
public final class SafariPlistStore: Sendable {
    public static var defaultPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Safari/Bookmarks.plist")
    }

    public let plistURL: URL

    public init(plistURL: URL = SafariPlistStore.defaultPlistURL) {
        self.plistURL = plistURL
    }

    /// Checks whether the current process can actually read `Bookmarks.plist` (verifies macOS TCC / Full Disk Access).
    public func checkReadAccess() -> Bool {
        do {
            let handle = try FileHandle(forReadingFrom: plistURL)
            try? handle.close()
            return true
        } catch {
            return false
        }
    }

    /// Reads raw bytes and returns its SHA-256 hash.
    public func readRawData() throws -> Data {
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            throw SafariPlistError.fileNotFound(plistURL.path)
        }
        do {
            return try Data(contentsOf: plistURL)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError {
            throw SafariPlistError.permissionDenied(plistURL.path)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && (error.code == EPERM || error.code == EACCES) {
            throw SafariPlistError.permissionDenied(plistURL.path)
        }
    }

    /// Reads `Bookmarks.plist` and converts `BookmarksBar` and `BookmarksMenu` into a `BrowserSnapshot`.
    public func readSnapshot() throws -> (snapshot: BrowserSnapshot, rawDataSHA256: String) {
        let data = try readRawData()
        let attrs = try? FileManager.default.attributesOfItem(atPath: plistURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970

        var format: PropertyListSerialization.PropertyListFormat = .binary
        let obj = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        )
        guard let rootDict = obj as? [String: Any],
              let topChildren = rootDict["Children"] as? [[String: Any]] else {
            throw SafariPlistError.invalidRootStructure
        }

        var barNodes: [BrowserBookmarkNode] = []
        var menuNodes: [BrowserBookmarkNode] = []

        for child in topChildren {
            guard let title = child["Title"] as? String,
                  let logicalRoot = LogicalRoot.from(safariTitle: title) else {
                continue
            }
            let childrenArr = child["Children"] as? [[String: Any]] ?? []
            let parsed = parseChildren(childrenArr)
            switch logicalRoot {
            case .bar: barNodes = parsed
            case .menu: menuNodes = parsed
            }
        }

        let snapshot = BrowserSnapshot(
            rootBarChildren: barNodes,
            rootMenuChildren: menuNodes,
            observedAt: mtime
        )
        return (snapshot, URLNormalizer.sha256Hex(data))
    }

    /// Applies ordered `PatchOperation`s IN-PLACE onto the existing `Bookmarks.plist` document,
    /// preserving original plist format, all top-level & per-node `Sync` metadata,
    /// `com.apple.ReadingList`, `History`, and all untouched nodes byte-for-byte.
    ///
    /// - Parameters:
    ///   - operations: Topological patch operations targeting Safari.
    ///   - syncIdToSafariUUID: Known mapping from `syncId` -> existing `WebBookmarkUUID`.
    public func applyInPlacePatches(
        _ operations: [PatchOperation],
        syncIdToSafariUUID: [String: String]
    ) throws -> SafariPatchResult {
        let data = try readRawData()
        var format: PropertyListSerialization.PropertyListFormat = .binary

        let plistObj = try PropertyListSerialization.propertyList(
            from: data,
            options: .mutableContainersAndLeaves,
            format: &format
        )

        guard let rootDict = plistObj as? NSMutableDictionary,
              let topChildren = rootDict["Children"] as? NSMutableArray else {
            throw SafariPlistError.invalidRootStructure
        }

        // Locate BookmarksBar and BookmarksMenu containers in-place.
        let barDict = findOrCreateRootContainer(in: topChildren, root: .bar)
        let menuDict = findOrCreateRootContainer(in: topChildren, root: .menu)

        var syncMap = syncIdToSafariUUID
        var createdUUIDs: [String: String] = [:]

        func resolveContainer(for parentSyncId: String) -> NSMutableDictionary? {
            if parentSyncId == LogicalRoot.bar.rawValue { return barDict }
            if parentSyncId == LogicalRoot.menu.rawValue { return menuDict }
            guard let parentUUID = syncMap[parentSyncId] else { return nil }
            return findNodeDictionary(uuid: parentUUID, in: [barDict, menuDict])?.node
        }

        for op in operations {
            switch op {
            case .createFolder(let syncId, let parentSyncId, let title, let index):
                guard let parentDict = resolveContainer(for: parentSyncId) else {
                    throw SafariPlistError.parentNotFound(parentSyncId)
                }
                let newUUID = UUID().uuidString.uppercased()
                // Intentionally omit `Sync` dictionary so SafariBookmarksSyncAgent uploads it as a new iCloud item.
                let newFolder = NSMutableDictionary()
                newFolder["WebBookmarkType"] = "WebBookmarkTypeList"
                newFolder["WebBookmarkUUID"] = newUUID
                newFolder["Title"] = title
                newFolder["Children"] = NSMutableArray()

                let children = ensureMutableChildren(on: parentDict)
                insertElement(newFolder, into: children, at: index)
                syncMap[syncId] = newUUID
                createdUUIDs[syncId] = newUUID

            case .createBookmark(let syncId, let parentSyncId, let title, let url, let index):
                guard let parentDict = resolveContainer(for: parentSyncId) else {
                    throw SafariPlistError.parentNotFound(parentSyncId)
                }
                let newUUID = UUID().uuidString.uppercased()
                let uriDict = NSMutableDictionary()
                uriDict["title"] = title

                // Intentionally omit `Sync` dictionary for brand-new local bookmarks.
                let newLeaf = NSMutableDictionary()
                newLeaf["WebBookmarkType"] = "WebBookmarkTypeLeaf"
                newLeaf["WebBookmarkUUID"] = newUUID
                newLeaf["URIDictionary"] = uriDict
                newLeaf["URLString"] = url

                let children = ensureMutableChildren(on: parentDict)
                insertElement(newLeaf, into: children, at: index)
                syncMap[syncId] = newUUID
                createdUUIDs[syncId] = newUUID

            case .update(let syncId, let title, let url):
                guard let uuid = syncMap[syncId],
                      let located = findNodeDictionary(uuid: uuid, in: [barDict, menuDict]) else {
                    throw SafariPlistError.nodeNotFound(syncId)
                }
                let node = located.node
                let bookmarkType = node["WebBookmarkType"] as? String
                if bookmarkType == "WebBookmarkTypeList" {
                    // Mutate ONLY Title, keeping Sync & Children untouched.
                    node["Title"] = title
                } else {
                    // Mutate ONLY URIDictionary["title"] and URLString, keeping Sync & unknown keys untouched.
                    let uriDict = (node["URIDictionary"] as? NSMutableDictionary) ?? NSMutableDictionary()
                    uriDict["title"] = title
                    node["URIDictionary"] = uriDict
                    if let url {
                        node["URLString"] = url
                    }
                }

            case .move(let syncId, let newParentSyncId, let index):
                guard let uuid = syncMap[syncId],
                      let located = findNodeDictionary(uuid: uuid, in: [barDict, menuDict]) else {
                    throw SafariPlistError.nodeNotFound(syncId)
                }
                guard let targetParent = resolveContainer(for: newParentSyncId) else {
                    throw SafariPlistError.parentNotFound(newParentSyncId)
                }

                // Detach raw dictionary (preserving Sync metadata intact) and attach to new parent.
                located.parentChildren.removeObject(at: located.index)
                let targetChildren = ensureMutableChildren(on: targetParent)
                insertElement(located.node, into: targetChildren, at: index)

            case .reorder(let parentSyncId, let orderedChildSyncIds):
                guard let parentDict = resolveContainer(for: parentSyncId) else {
                    throw SafariPlistError.parentNotFound(parentSyncId)
                }
                let children = ensureMutableChildren(on: parentDict)
                let desiredUUIDs = orderedChildSyncIds.compactMap { syncMap[$0] }
                reorderChildrenArray(children, desiredUUIDs: desiredUUIDs)

            case .delete(let syncId):
                guard let uuid = syncMap[syncId],
                      let located = findNodeDictionary(uuid: uuid, in: [barDict, menuDict]) else {
                    // Already absent on Safari side — treat idempotently.
                    continue
                }
                located.parentChildren.removeObject(at: located.index)
            }
        }

        let outputData: Data
        do {
            outputData = try PropertyListSerialization.data(
                fromPropertyList: rootDict,
                format: format,
                options: 0
            )
        } catch {
            throw SafariPlistError.serializationFailed(error.localizedDescription)
        }

        try outputData.write(to: plistURL, options: .atomic)

        return SafariPatchResult(
            createdUUIDBySyncId: createdUUIDs,
            writtenDataSHA256: URLNormalizer.sha256Hex(outputData),
            appliedOperationCount: operations.count
        )
    }

    // MARK: - Private Helpers

    private func parseChildren(_ rawChildren: [[String: Any]]) -> [BrowserBookmarkNode] {
        var result: [BrowserBookmarkNode] = []
        result.reserveCapacity(rawChildren.count)

        for dict in rawChildren {
            guard let type = dict["WebBookmarkType"] as? String,
                  let uuid = dict["WebBookmarkUUID"] as? String else {
                continue
            }

            switch type {
            case "WebBookmarkTypeList":
                let title = (dict["Title"] as? String) ?? ""
                // Skip special Reading List container if it ever appears nested.
                if title == "com.apple.ReadingList" { continue }
                let subChildren = dict["Children"] as? [[String: Any]] ?? []
                result.append(BrowserBookmarkNode(
                    nativeId: uuid,
                    nodeType: .folder,
                    title: title,
                    url: nil,
                    dateAdded: nil,
                    children: parseChildren(subChildren)
                ))

            case "WebBookmarkTypeLeaf":
                guard let urlString = dict["URLString"] as? String else { continue }
                let uriDict = dict["URIDictionary"] as? [String: Any]
                let title = (uriDict?["title"] as? String) ?? (dict["Title"] as? String) ?? urlString
                result.append(BrowserBookmarkNode(
                    nativeId: uuid,
                    nodeType: .bookmark,
                    title: title,
                    url: urlString,
                    dateAdded: nil,
                    children: []
                ))

            default:
                // Ignore WebBookmarkTypeProxy (e.g. History) or unknown special types.
                continue
            }
        }
        return result
    }

    private func findOrCreateRootContainer(in topChildren: NSMutableArray, root: LogicalRoot) -> NSMutableDictionary {
        for item in topChildren {
            if let dict = item as? NSMutableDictionary,
               let title = dict["Title"] as? String,
               title == root.safariTitle {
                return dict
            }
        }
        let created = NSMutableDictionary()
        created["WebBookmarkType"] = "WebBookmarkTypeList"
        created["WebBookmarkUUID"] = UUID().uuidString.uppercased()
        created["Title"] = root.safariTitle
        created["Children"] = NSMutableArray()
        topChildren.add(created)
        return created
    }

    private func ensureMutableChildren(on container: NSMutableDictionary) -> NSMutableArray {
        if let existing = container["Children"] as? NSMutableArray {
            return existing
        }
        let created = NSMutableArray()
        container["Children"] = created
        return created
    }

    private func insertElement(_ element: NSMutableDictionary, into array: NSMutableArray, at index: Int?) {
        if let index, index >= 0, index <= array.count {
            array.insert(element, at: index)
        } else {
            array.add(element)
        }
    }

    private struct LocatedNode {
        let node: NSMutableDictionary
        let parentChildren: NSMutableArray
        let index: Int
    }

    private func findNodeDictionary(uuid: String, in roots: [NSMutableDictionary]) -> LocatedNode? {
        for root in roots {
            if let found = findNodeRecursive(uuid: uuid, inContainer: root) {
                return found
            }
        }
        return nil
    }

    private func findNodeRecursive(uuid: String, inContainer container: NSMutableDictionary) -> LocatedNode? {
        guard let children = container["Children"] as? NSMutableArray else { return nil }
        for idx in 0..<children.count {
            guard let dict = children[idx] as? NSMutableDictionary else { continue }
            if (dict["WebBookmarkUUID"] as? String) == uuid {
                return LocatedNode(node: dict, parentChildren: children, index: idx)
            }
            if (dict["WebBookmarkType"] as? String) == "WebBookmarkTypeList" {
                if let nested = findNodeRecursive(uuid: uuid, inContainer: dict) {
                    return nested
                }
            }
        }
        return nil
    }

    /// Reorders recognized folder/bookmark children to match `desiredUUIDs` exactly,
    /// while preserving any extra/unrecognized entries in their relative tail positions without data loss.
    private func reorderChildrenArray(_ children: NSMutableArray, desiredUUIDs: [String]) {
        guard children.count > 1, !desiredUUIDs.isEmpty else { return }

        var byUUID: [String: Any] = [:]
        var unmatched: [Any] = []
        let desiredSet = Set(desiredUUIDs)

        for item in children {
            if let dict = item as? NSMutableDictionary,
               let uuid = dict["WebBookmarkUUID"] as? String,
               desiredSet.contains(uuid) {
                byUUID[uuid] = item
            } else {
                unmatched.append(item)
            }
        }

        var reordered: [Any] = []
        reordered.reserveCapacity(children.count)
        for uuid in desiredUUIDs {
            if let item = byUUID.removeValue(forKey: uuid) {
                reordered.append(item)
            }
        }
        reordered.append(contentsOf: unmatched)

        children.removeAllObjects()
        for item in reordered {
            children.add(item)
        }
    }
}
