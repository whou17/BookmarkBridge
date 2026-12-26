import Foundation

/// Pure in-memory bookmark tree used as the canonical Virtual Hub in `iCloudSafeReadOnly` mode.
/// Supports converting from persisted `CanonicalNode`s and applying ordered `PatchOperation`s
/// with zero filesystem side effects.
public enum InMemoryBookmarkTree {
    public struct PatchResult: Equatable, Sendable {
        public let snapshot: BrowserSnapshot
        public let createdIdBySyncId: [String: String]
    }

    /// Reconstructs a `BrowserSnapshot` from persisted hub `CanonicalNode`s and `folderOrders`.
    /// Each node's `nativeId` is its stable hub ID (`safariUUID ?? syncId`).
    public static func snapshot(
        from nodes: [CanonicalNode],
        folderOrders: [String: [String]],
        observedAt: TimeInterval = Date().timeIntervalSince1970
    ) -> BrowserSnapshot {
        let bySyncId = Dictionary(uniqueKeysWithValues: nodes.map { ($0.syncId, $0) })
        var childrenByParent: [String: [CanonicalNode]] = [:]
        for node in nodes {
            childrenByParent[node.parentSyncId, default: []].append(node)
        }

        func buildChildren(parentSyncId: String, visited: inout Set<String>) -> [BrowserBookmarkNode] {
            let direct = childrenByParent[parentSyncId] ?? []
            guard !direct.isEmpty else { return [] }

            let orderList = folderOrders[parentSyncId] ?? []
            var orderedNodes: [CanonicalNode] = []
            var added = Set<String>()

            for sid in orderList {
                if let n = bySyncId[sid], n.parentSyncId == parentSyncId, added.insert(sid).inserted {
                    orderedNodes.append(n)
                }
            }
            for n in direct.sorted(by: { ($0.orderIndex, $0.syncId) < ($1.orderIndex, $1.syncId) }) {
                if added.insert(n.syncId).inserted {
                    orderedNodes.append(n)
                }
            }

            return orderedNodes.map { node in
                var subChildren: [BrowserBookmarkNode] = []
                if node.nodeType == .folder && visited.insert(node.syncId).inserted {
                    subChildren = buildChildren(parentSyncId: node.syncId, visited: &visited)
                }
                return BrowserBookmarkNode(
                    nativeId: node.safariUUID ?? node.syncId,
                    nodeType: node.nodeType,
                    title: node.title,
                    url: node.url,
                    dateAdded: node.lastSyncedAt,
                    children: subChildren
                )
            }
        }

        var visited = Set<String>()
        let bar = buildChildren(parentSyncId: LogicalRoot.bar.rawValue, visited: &visited)
        let menu = buildChildren(parentSyncId: LogicalRoot.menu.rawValue, visited: &visited)
        return BrowserSnapshot(rootBarChildren: bar, rootMenuChildren: menu, observedAt: observedAt)
    }

    /// Converts a `BrowserSnapshot` directly into hub `CanonicalNode`s and `folderOrders` for SQLite persistence.
    public static func canonicalState(
        from snapshot: BrowserSnapshot,
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) -> (nodes: [CanonicalNode], folderOrders: [String: [String]]) {
        var nodes: [CanonicalNode] = []
        var orders: [String: [String]] = [:]

        func visit(_ children: [BrowserBookmarkNode], parentSyncId: String) {
            orders[parentSyncId] = children.map(\.nativeId)
            for (idx, child) in children.enumerated() {
                let sid = child.nativeId
                nodes.append(CanonicalNode(
                    syncId: sid,
                    chromeId: nil,
                    safariUUID: sid,
                    parentSyncId: parentSyncId,
                    nodeType: child.nodeType,
                    title: child.title,
                    url: child.url,
                    orderIndex: idx,
                    contentHash: URLNormalizer.contentHash(
                        nodeType: child.nodeType,
                        title: child.title,
                        url: child.url,
                        parentSyncId: parentSyncId
                    ),
                    lastSyncedAt: timestamp
                ))
                if child.nodeType == .folder {
                    visit(child.children, parentSyncId: sid)
                }
            }
        }

        visit(snapshot.rootBarChildren, parentSyncId: LogicalRoot.bar.rawValue)
        visit(snapshot.rootMenuChildren, parentSyncId: LogicalRoot.menu.rawValue)
        return (nodes, orders)
    }

    /// Applies ordered `PatchOperation`s onto `snapshot`, returning the updated snapshot and newly created hub IDs.
    public static func apply(
        _ operations: [PatchOperation],
        to snapshot: BrowserSnapshot,
        syncIdToNodeId: [String: String],
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> PatchResult {
        final class MutableNode {
            var nativeId: String
            var nodeType: BookmarkNodeType
            var title: String
            var url: String?
            var dateAdded: TimeInterval?
            var children: [MutableNode]

            init(from node: BrowserBookmarkNode) {
                self.nativeId = node.nativeId
                self.nodeType = node.nodeType
                self.title = node.title
                self.url = node.url
                self.dateAdded = node.dateAdded
                self.children = node.children.map(MutableNode.init(from:))
            }

            init(nativeId: String, nodeType: BookmarkNodeType, title: String, url: String?, dateAdded: TimeInterval?) {
                self.nativeId = nativeId
                self.nodeType = nodeType
                self.title = title
                self.url = url
                self.dateAdded = dateAdded
                self.children = []
            }

            func freeze() -> BrowserBookmarkNode {
                BrowserBookmarkNode(
                    nativeId: nativeId,
                    nodeType: nodeType,
                    title: title,
                    url: url,
                    dateAdded: dateAdded,
                    children: children.map { $0.freeze() }
                )
            }
        }

        let rootBar = MutableNode(nativeId: LogicalRoot.bar.rawValue, nodeType: .folder, title: "BookmarksBar", url: nil, dateAdded: nil)
        rootBar.children = snapshot.rootBarChildren.map(MutableNode.init(from:))

        let rootMenu = MutableNode(nativeId: LogicalRoot.menu.rawValue, nodeType: .folder, title: "BookmarksMenu", url: nil, dateAdded: nil)
        rootMenu.children = snapshot.rootMenuChildren.map(MutableNode.init(from:))

        var idMap = syncIdToNodeId
        var createdIds: [String: String] = [:]

        func findNodeAndParent(nativeId: String, in container: MutableNode) -> (parent: MutableNode, index: Int, node: MutableNode)? {
            for (idx, child) in container.children.enumerated() {
                if child.nativeId == nativeId {
                    return (container, idx, child)
                }
                if child.nodeType == .folder,
                   let found = findNodeAndParent(nativeId: nativeId, in: child) {
                    return found
                }
            }
            return nil
        }

        func locate(nativeId: String) -> (parent: MutableNode, index: Int, node: MutableNode)? {
            findNodeAndParent(nativeId: nativeId, in: rootBar)
                ?? findNodeAndParent(nativeId: nativeId, in: rootMenu)
        }

        func resolveContainer(_ parentSyncId: String) -> MutableNode? {
            if parentSyncId == LogicalRoot.bar.rawValue { return rootBar }
            if parentSyncId == LogicalRoot.menu.rawValue { return rootMenu }
            guard let nid = idMap[parentSyncId] else { return nil }
            return locate(nativeId: nid)?.node
        }

        func insert(_ node: MutableNode, into parent: MutableNode, at index: Int?) {
            if let index, index >= 0, index <= parent.children.count {
                parent.children.insert(node, at: index)
            } else {
                parent.children.append(node)
            }
        }

        for op in operations {
            switch op {
            case .createFolder(let syncId, let parentSyncId, let title, let index):
                guard let parent = resolveContainer(parentSyncId) else { continue }
                let newId = "HUB-\(UUID().uuidString.uppercased())"
                let created = MutableNode(nativeId: newId, nodeType: .folder, title: title, url: nil, dateAdded: now)
                insert(created, into: parent, at: index)
                idMap[syncId] = newId
                createdIds[syncId] = newId

            case .createBookmark(let syncId, let parentSyncId, let title, let url, let index):
                guard let parent = resolveContainer(parentSyncId) else { continue }
                let newId = "HUB-\(UUID().uuidString.uppercased())"
                let created = MutableNode(nativeId: newId, nodeType: .bookmark, title: title, url: url, dateAdded: now)
                insert(created, into: parent, at: index)
                idMap[syncId] = newId
                createdIds[syncId] = newId

            case .update(let syncId, let title, let url):
                guard let nid = idMap[syncId], let found = locate(nativeId: nid) else { continue }
                found.node.title = title
                if found.node.nodeType == .bookmark, let url {
                    found.node.url = url
                }

            case .move(let syncId, let newParentSyncId, let index):
                guard let nid = idMap[syncId],
                      let found = locate(nativeId: nid),
                      let targetParent = resolveContainer(newParentSyncId) else { continue }
                found.parent.children.remove(at: found.index)
                insert(found.node, into: targetParent, at: index)

            case .reorder(let parentSyncId, let orderedChildSyncIds):
                guard let parent = resolveContainer(parentSyncId) else { continue }
                let desiredIds = orderedChildSyncIds.compactMap { idMap[$0] }
                let desiredSet = Set(desiredIds)
                var byId: [String: MutableNode] = [:]
                var unmatched: [MutableNode] = []
                for child in parent.children {
                    if desiredSet.contains(child.nativeId) {
                        byId[child.nativeId] = child
                    } else {
                        unmatched.append(child)
                    }
                }
                var reordered: [MutableNode] = []
                reordered.reserveCapacity(parent.children.count)
                for nid in desiredIds {
                    if let child = byId.removeValue(forKey: nid) {
                        reordered.append(child)
                    }
                }
                reordered.append(contentsOf: unmatched)
                parent.children = reordered

            case .delete(let syncId):
                guard let nid = idMap[syncId], let found = locate(nativeId: nid) else { continue }
                found.parent.children.remove(at: found.index)
            }
        }

        let nextSnap = BrowserSnapshot(
            rootBarChildren: rootBar.children.map { $0.freeze() },
            rootMenuChildren: rootMenu.children.map { $0.freeze() },
            observedAt: now
        )
        return PatchResult(snapshot: nextSnap, createdIdBySyncId: createdIds)
    }
}
