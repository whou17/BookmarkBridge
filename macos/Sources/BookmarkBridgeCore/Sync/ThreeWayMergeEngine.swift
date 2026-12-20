import Foundation

public struct MergeSummary: Codable, Equatable, Sendable {
    public var isFirstSync: Bool = false
    public var chromeCreates: Int = 0
    public var chromeUpdates: Int = 0
    public var chromeMoves: Int = 0
    public var chromeReorders: Int = 0
    public var chromeDeletes: Int = 0
    public var safariCreates: Int = 0
    public var safariUpdates: Int = 0
    public var safariMoves: Int = 0
    public var safariReorders: Int = 0
    public var safariDeletes: Int = 0
    public var conflictsResolved: Int = 0
    public var cyclesBroken: Int = 0
}

public struct MergePlan: Equatable, Sendable {
    public let chromeOperations: [PatchOperation]
    public let safariOperations: [PatchOperation]
    public let nextBaseNodes: [CanonicalNode]
    public let nextFolderOrders: [String: [String]]
    public let chromeDeletionPreviews: [DeletionPreviewItem]
    public let safariDeletionPreviews: [DeletionPreviewItem]
    /// Native Chrome IDs for transient duplicate nodes scheduled for cleanup (not present in baseNodes/nextBaseNodes).
    public let ephemeralChromeIdBySyncId: [String: String]
    public let summary: MergeSummary

    public init(
        chromeOperations: [PatchOperation],
        safariOperations: [PatchOperation],
        nextBaseNodes: [CanonicalNode],
        nextFolderOrders: [String: [String]],
        chromeDeletionPreviews: [DeletionPreviewItem],
        safariDeletionPreviews: [DeletionPreviewItem],
        ephemeralChromeIdBySyncId: [String: String] = [:],
        summary: MergeSummary
    ) {
        self.chromeOperations = chromeOperations
        self.safariOperations = safariOperations
        self.nextBaseNodes = nextBaseNodes
        self.nextFolderOrders = nextFolderOrders
        self.chromeDeletionPreviews = chromeDeletionPreviews
        self.safariDeletionPreviews = safariDeletionPreviews
        self.ephemeralChromeIdBySyncId = ephemeralChromeIdBySyncId
        self.summary = summary
    }

    public var isNoOp: Bool {
        chromeOperations.isEmpty && safariOperations.isEmpty
    }
}

/// 3-Way bookmark merge engine with:
/// - Safe union deduplication on first sync (never deletes, unifies folder & bookmark order)
/// - Full incremental add / update / move / delete synchronization
/// - Folder-level interleaved child order 3-way merging (folders & bookmarks ordered identically)
/// - Modify-vs-delete preservation (never loses edits to a concurrent deletion)
/// - Last-Write-Wins conflict resolution with configurable tie-breaker (defaults to Chrome)
/// - Ancestor resurrection & cyclic reparenting protection
public struct ThreeWayMergeEngine: Sendable {
    public init() {}

    public func computePlan(
        baseNodes: [CanonicalNode],
        baseFolderOrders: [String: [String]],
        chrome: BrowserSnapshot,
        safari: BrowserSnapshot,
        conflictPreference: ConflictPreference = .chrome,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> MergePlan {
        if baseNodes.isEmpty {
            return computeFirstTimeUnion(
                chrome: chrome,
                safari: safari,
                conflictPreference: conflictPreference,
                now: now
            )
        } else {
            return computeIncrementalThreeWay(
                baseNodes: baseNodes,
                baseFolderOrders: baseFolderOrders,
                chrome: chrome,
                safari: safari,
                conflictPreference: conflictPreference,
                now: now
            )
        }
    }

    // MARK: - Mode A: First-Time Safe Union (Base is Empty)

    private func computeFirstTimeUnion(
        chrome: BrowserSnapshot,
        safari: BrowserSnapshot,
        conflictPreference: ConflictPreference,
        now: TimeInterval
    ) -> MergePlan {
        var summary = MergeSummary(isFirstSync: true)
        var chromeOps: [PatchOperation] = []
        var safariOps: [PatchOperation] = []
        var nextNodes: [CanonicalNode] = []
        var nextOrders: [String: [String]] = [:]

        func mergeContainer(
            parentSyncId: String,
            chromeChildren: [BrowserBookmarkNode],
            safariChildren: [BrowserBookmarkNode]
        ) {
            // Pair folders by normalized title + occurrence, bookmarks by normalized URL + occurrence.
            var safariBucket: [String: [Int]] = [:]
            for (idx, node) in safariChildren.enumerated() {
                safariBucket[dedupKey(for: node), default: []].append(idx)
            }

            var matchedSafariIndices = Set<Int>()
            var safariIndexToSyncId: [Int: String] = [:]
            var chromeSequenceSyncIds: [String] = []
            var chromeOrderBeforeReorder: [String] = []
            var safariOrderBeforeReorder: [String] = []

            struct MatchedFolderPair {
                let syncId: String
                let chromeChildren: [BrowserBookmarkNode]
                let safariChildren: [BrowserBookmarkNode]
            }
            var folderPairs: [MatchedFolderPair] = []

            // 1. Walk Chrome children first (preserves Chrome's exact interleaved order).
            for cNode in chromeChildren {
                let key = dedupKey(for: cNode)
                if var indices = safariBucket[key], !indices.isEmpty {
                    let sIdx = indices.removeFirst()
                    safariBucket[key] = indices
                    matchedSafariIndices.insert(sIdx)
                    let sNode = safariChildren[sIdx]

                    let syncId = UUID().uuidString
                    safariIndexToSyncId[sIdx] = syncId
                    chromeSequenceSyncIds.append(syncId)
                    chromeOrderBeforeReorder.append(syncId)

                    let chosenTitle: String
                    let chosenURL: String?
                    if cNode.title != sNode.title {
                        summary.conflictsResolved += 1
                        if conflictPreference == .chrome {
                            chosenTitle = cNode.title
                            chosenURL = cNode.url
                            safariOps.append(.update(syncId: syncId, title: chosenTitle, url: chosenURL))
                            summary.safariUpdates += 1
                        } else {
                            chosenTitle = sNode.title
                            chosenURL = sNode.url
                            chromeOps.append(.update(syncId: syncId, title: chosenTitle, url: chosenURL))
                            summary.chromeUpdates += 1
                        }
                    } else {
                        chosenTitle = cNode.title
                        chosenURL = cNode.url ?? sNode.url
                    }

                    nextNodes.append(CanonicalNode(
                        syncId: syncId,
                        chromeId: cNode.nativeId,
                        safariUUID: sNode.nativeId,
                        parentSyncId: parentSyncId,
                        nodeType: cNode.nodeType,
                        title: chosenTitle,
                        url: chosenURL,
                        orderIndex: 0,
                        contentHash: URLNormalizer.contentHash(
                            nodeType: cNode.nodeType,
                            title: chosenTitle,
                            url: chosenURL,
                            parentSyncId: parentSyncId
                        ),
                        lastSyncedAt: now
                    ))

                    if cNode.nodeType == .folder {
                        folderPairs.append(MatchedFolderPair(
                            syncId: syncId,
                            chromeChildren: cNode.children,
                            safariChildren: sNode.children
                        ))
                    }
                } else {
                    // Chrome-only node -> create on Safari (recursively if folder).
                    let syncId = createRecursive(
                        sourceNode: cNode,
                        parentSyncId: parentSyncId,
                        sourceSide: .chrome,
                        targetOps: &safariOps,
                        nextNodes: &nextNodes,
                        nextOrders: &nextOrders,
                        summary: &summary,
                        now: now
                    )
                    chromeSequenceSyncIds.append(syncId)
                    chromeOrderBeforeReorder.append(syncId)
                }
            }

            // 2. Walk Safari children to handle Safari-only nodes & record Safari's original order.
            var safariOnlyPositions: [(syncId: String, anchorAfterSyncId: String?)] = []
            var lastMatchedSyncId: String? = nil

            for (sIdx, sNode) in safariChildren.enumerated() {
                if matchedSafariIndices.contains(sIdx), let sid = safariIndexToSyncId[sIdx] {
                    safariOrderBeforeReorder.append(sid)
                    lastMatchedSyncId = sid
                } else {
                    let syncId = createRecursive(
                        sourceNode: sNode,
                        parentSyncId: parentSyncId,
                        sourceSide: .safari,
                        targetOps: &chromeOps,
                        nextNodes: &nextNodes,
                        nextOrders: &nextOrders,
                        summary: &summary,
                        now: now
                    )
                    safariOrderBeforeReorder.append(syncId)
                    safariOnlyPositions.append((syncId: syncId, anchorAfterSyncId: lastMatchedSyncId))
                    lastMatchedSyncId = syncId
                }
            }

            // 3. Build unified target order: start from Chrome's order and insert Safari-only nodes
            // immediately after their nearest preceding anchor so both sides converge to an intuitive,
            // 100% identical interleaved order of folders & bookmarks.
            var unifiedOrder = chromeSequenceSyncIds
            for item in safariOnlyPositions {
                if let anchor = item.anchorAfterSyncId,
                   let anchorIdx = unifiedOrder.firstIndex(of: anchor) {
                    unifiedOrder.insert(item.syncId, at: anchorIdx + 1)
                } else {
                    unifiedOrder.append(item.syncId)
                }
            }

            nextOrders[parentSyncId] = unifiedOrder

            // Emit reorder to Chrome if Chrome's existing + appended order differs from unifiedOrder.
            let chromeImplicitOrder = chromeOrderBeforeReorder + safariOnlyPositions.map(\.syncId)
            if unifiedOrder.count > 1 && chromeImplicitOrder != unifiedOrder {
                chromeOps.append(.reorder(parentSyncId: parentSyncId, orderedChildSyncIds: unifiedOrder))
                summary.chromeReorders += 1
            }

            // Emit reorder to Safari if Safari's existing + appended order differs from unifiedOrder.
            let chromeOnlyInThisFolder = chromeSequenceSyncIds.filter { !safariOrderBeforeReorder.contains($0) }
            let safariImplicitOrder = safariOrderBeforeReorder + chromeOnlyInThisFolder
            if unifiedOrder.count > 1 && safariImplicitOrder != unifiedOrder {
                safariOps.append(.reorder(parentSyncId: parentSyncId, orderedChildSyncIds: unifiedOrder))
                summary.safariReorders += 1
            }

            // 4. Recurse into matched folder pairs.
            for pair in folderPairs {
                mergeContainer(
                    parentSyncId: pair.syncId,
                    chromeChildren: pair.chromeChildren,
                    safariChildren: pair.safariChildren
                )
            }
        }

        mergeContainer(
            parentSyncId: LogicalRoot.bar.rawValue,
            chromeChildren: chrome.rootBarChildren,
            safariChildren: safari.rootBarChildren
        )
        mergeContainer(
            parentSyncId: LogicalRoot.menu.rawValue,
            chromeChildren: chrome.rootMenuChildren,
            safariChildren: safari.rootMenuChildren
        )

        // Fill canonical orderIndex from nextOrders.
        let finalNodes = assignOrderIndices(nodes: nextNodes, folderOrders: nextOrders)

        return MergePlan(
            chromeOperations: sortOperationsTopologically(chromeOps, nodes: finalNodes),
            safariOperations: sortOperationsTopologically(safariOps, nodes: finalNodes),
            nextBaseNodes: finalNodes,
            nextFolderOrders: nextOrders,
            chromeDeletionPreviews: [],
            safariDeletionPreviews: [],
            summary: summary
        )
    }

    private func createRecursive(
        sourceNode: BrowserBookmarkNode,
        parentSyncId: String,
        sourceSide: SyncSource,
        targetOps: inout [PatchOperation],
        nextNodes: inout [CanonicalNode],
        nextOrders: inout [String: [String]],
        summary: inout MergeSummary,
        now: TimeInterval
    ) -> String {
        let syncId = UUID().uuidString
        let chromeId = sourceSide == .chrome ? sourceNode.nativeId : nil
        let safariUUID = sourceSide == .safari ? sourceNode.nativeId : nil

        nextNodes.append(CanonicalNode(
            syncId: syncId,
            chromeId: chromeId,
            safariUUID: safariUUID,
            parentSyncId: parentSyncId,
            nodeType: sourceNode.nodeType,
            title: sourceNode.title,
            url: sourceNode.url,
            orderIndex: 0,
            contentHash: URLNormalizer.contentHash(
                nodeType: sourceNode.nodeType,
                title: sourceNode.title,
                url: sourceNode.url,
                parentSyncId: parentSyncId
            ),
            lastSyncedAt: now
        ))

        if sourceNode.nodeType == .folder {
            targetOps.append(.createFolder(syncId: syncId, parentSyncId: parentSyncId, title: sourceNode.title, index: nil))
            if sourceSide == .chrome { summary.safariCreates += 1 } else { summary.chromeCreates += 1 }

            var childSyncIds: [String] = []
            for child in sourceNode.children {
                let childSyncId = createRecursive(
                    sourceNode: child,
                    parentSyncId: syncId,
                    sourceSide: sourceSide,
                    targetOps: &targetOps,
                    nextNodes: &nextNodes,
                    nextOrders: &nextOrders,
                    summary: &summary,
                    now: now
                )
                childSyncIds.append(childSyncId)
            }
            nextOrders[syncId] = childSyncIds
        } else {
            targetOps.append(.createBookmark(
                syncId: syncId,
                parentSyncId: parentSyncId,
                title: sourceNode.title,
                url: sourceNode.url ?? "",
                index: nil
            ))
            if sourceSide == .chrome { summary.safariCreates += 1 } else { summary.chromeCreates += 1 }
        }

        return syncId
    }

    // MARK: - Mode B: Incremental 3-Way Merge

    private struct FlattenedNode {
        let node: BrowserBookmarkNode
        let parentNativeOrRoot: String // LogicalRoot.rawValue if direct child of root, else parent nativeId
        let orderIndex: Int
    }

    private func flattenSnapshot(_ snapshot: BrowserSnapshot) -> (nodes: [String: FlattenedNode], childOrders: [String: [String]]) {
        var map: [String: FlattenedNode] = [:]
        var orders: [String: [String]] = [:]

        func visit(_ children: [BrowserBookmarkNode], parentKey: String) {
            orders[parentKey] = children.map(\.nativeId)
            for (idx, child) in children.enumerated() {
                map[child.nativeId] = FlattenedNode(node: child, parentNativeOrRoot: parentKey, orderIndex: idx)
                if child.nodeType == .folder {
                    visit(child.children, parentKey: child.nativeId)
                }
            }
        }

        visit(snapshot.rootBarChildren, parentKey: LogicalRoot.bar.rawValue)
        visit(snapshot.rootMenuChildren, parentKey: LogicalRoot.menu.rawValue)
        return (map, orders)
    }

    private func computeIncrementalThreeWay(
        baseNodes: [CanonicalNode],
        baseFolderOrders: [String: [String]],
        chrome: BrowserSnapshot,
        safari: BrowserSnapshot,
        conflictPreference: ConflictPreference,
        now: TimeInterval
    ) -> MergePlan {
        var summary = MergeSummary(isFirstSync: false)

        let (chromeFlat, chromeRawOrders) = flattenSnapshot(chrome)
        let (safariFlat, safariRawOrders) = flattenSnapshot(safari)

        let baseBySyncId = Dictionary(uniqueKeysWithValues: baseNodes.map { ($0.syncId, $0) })
        var chromeIdToSyncId: [String: String] = [:]
        var safariUUIDToSyncId: [String: String] = [:]
        var effectiveChromeId: [String: String] = [:]
        var effectiveSafariUUID: [String: String] = [:]

        for base in baseNodes {
            if let cid = base.chromeId {
                chromeIdToSyncId[cid] = base.syncId
                effectiveChromeId[base.syncId] = cid
            }
            if let sid = base.safariUUID {
                safariUUIDToSyncId[sid] = base.syncId
                effectiveSafariUUID[base.syncId] = sid
            }
        }

        // Detect UUID/ID-regenerating moves (e.g. Safari/iCloud recreating a bookmark with a new
        // WebBookmarkUUID when moved across folders) before treating them as delete + create.
        var rawNewChromeIds = topologicalNativeOrder(snapshot: chrome).filter { chromeIdToSyncId[$0] == nil }
        var rawNewSafariIds = topologicalNativeOrder(snapshot: safari).filter { safariUUIDToSyncId[$0] == nil }

        // 0a. Match base bookmarks missing on Safari (still present on Chrome) against new Safari bookmarks with same normalized URL.
        var consumedNewSafari = Set<String>()
        for base in baseNodes where base.nodeType == .bookmark {
            guard let cid = effectiveChromeId[base.syncId], chromeFlat[cid] != nil,
                  let oldSid = effectiveSafariUUID[base.syncId], safariFlat[oldSid] == nil,
                  let baseNormURL = URLNormalizer.normalize(base.url) else {
                continue
            }
            // Prefer exact title + URL match, fallback to normalized URL match.
            let candidates = rawNewSafariIds.filter { sid in
                guard !consumedNewSafari.contains(sid),
                      let sFlat = safariFlat[sid],
                      sFlat.node.nodeType == .bookmark,
                      URLNormalizer.normalize(sFlat.node.url) == baseNormURL else {
                    return false
                }
                return true
            }
            if let matchedSid = candidates.first(where: { safariFlat[$0]?.node.title == base.title }) ?? candidates.first {
                consumedNewSafari.insert(matchedSid)
                safariUUIDToSyncId.removeValue(forKey: oldSid)
                safariUUIDToSyncId[matchedSid] = base.syncId
                effectiveSafariUUID[base.syncId] = matchedSid
            }
        }
        rawNewSafariIds.removeAll { consumedNewSafari.contains($0) }

        // 0b. Symmetrically match base bookmarks missing on Chrome (still present on Safari) against new Chrome bookmarks with same normalized URL.
        var consumedNewChrome = Set<String>()
        for base in baseNodes where base.nodeType == .bookmark {
            guard let sid = effectiveSafariUUID[base.syncId], safariFlat[sid] != nil,
                  let oldCid = effectiveChromeId[base.syncId], chromeFlat[oldCid] == nil,
                  let baseNormURL = URLNormalizer.normalize(base.url) else {
                continue
            }
            let candidates = rawNewChromeIds.filter { cid in
                guard !consumedNewChrome.contains(cid),
                      let cFlat = chromeFlat[cid],
                      cFlat.node.nodeType == .bookmark,
                      URLNormalizer.normalize(cFlat.node.url) == baseNormURL else {
                    return false
                }
                return true
            }
            if let matchedCid = candidates.first(where: { chromeFlat[$0]?.node.title == base.title }) ?? candidates.first {
                consumedNewChrome.insert(matchedCid)
                chromeIdToSyncId.removeValue(forKey: oldCid)
                chromeIdToSyncId[matchedCid] = base.syncId
                effectiveChromeId[base.syncId] = matchedCid
            }
        }
        rawNewChromeIds.removeAll { consumedNewChrome.contains($0) }

        // Helper to resolve a side's parent key to syncId (works for roots, base nodes, and newly assigned nodes).
        func resolveChromeParentSyncId(_ parentKey: String) -> String {
            if parentKey == LogicalRoot.bar.rawValue || parentKey == LogicalRoot.menu.rawValue {
                return parentKey
            }
            return chromeIdToSyncId[parentKey] ?? LogicalRoot.menu.rawValue
        }

        func resolveSafariParentSyncId(_ parentKey: String) -> String {
            if parentKey == LogicalRoot.bar.rawValue || parentKey == LogicalRoot.menu.rawValue {
                return parentKey
            }
            return safariUUIDToSyncId[parentKey] ?? LogicalRoot.menu.rawValue
        }

        // Collect unmatched (newly created) native IDs on each side in top-down order so parent folders get syncIds first.
        let newChromeIds = rawNewChromeIds
        let newSafariIds = rawNewSafariIds

        // Pair concurrent identical creations (same resolved parentSyncId + same dedupKey) to prevent duplicates!
        var unmatchedSafariByParentAndKey: [String: [String]] = [:]
        // Assign tentative syncIds top-down, pairing folders first so their children share the same resolved parentSyncId!
        var matchedNewPairs: [(syncId: String, chromeId: String, safariUUID: String)] = []
        var safariOnlyNewIds = Set<String>()
        var chromeOnlyNewIds: [String] = []

        // Build lookup of new Safari nodes indexed lazily as we walk top-down.
        var pendingSafariNew = Set(newSafariIds)

        // First assign tentative match keys for new Safari nodes whose parent is already known, then iteratively resolve children.
        func rebuildSafariNewIndex() {
            unmatchedSafariByParentAndKey.removeAll()
            for sid in newSafariIds where pendingSafariNew.contains(sid) {
                guard let flat = safariFlat[sid] else { continue }
                let parentResolved: String?
                if flat.parentNativeOrRoot == LogicalRoot.bar.rawValue || flat.parentNativeOrRoot == LogicalRoot.menu.rawValue {
                    parentResolved = flat.parentNativeOrRoot
                } else {
                    parentResolved = safariUUIDToSyncId[flat.parentNativeOrRoot]
                }
                if let p = parentResolved {
                    let bucketKey = "\(p)\u{1F}\(dedupKey(for: flat.node))"
                    unmatchedSafariByParentAndKey[bucketKey, default: []].append(sid)
                }
            }
        }

        for cid in newChromeIds {
            guard let cFlat = chromeFlat[cid] else { continue }
            rebuildSafariNewIndex()
            let cParent = resolveChromeParentSyncId(cFlat.parentNativeOrRoot)
            let bucketKey = "\(cParent)\u{1F}\(dedupKey(for: cFlat.node))"
            if var candidates = unmatchedSafariByParentAndKey[bucketKey], !candidates.isEmpty {
                let matchedSid = candidates.removeFirst()
                unmatchedSafariByParentAndKey[bucketKey] = candidates
                pendingSafariNew.remove(matchedSid)

                let syncId = UUID().uuidString
                chromeIdToSyncId[cid] = syncId
                safariUUIDToSyncId[matchedSid] = syncId
                matchedNewPairs.append((syncId: syncId, chromeId: cid, safariUUID: matchedSid))
            } else {
                let syncId = UUID().uuidString
                chromeIdToSyncId[cid] = syncId
                chromeOnlyNewIds.append(cid)
            }
        }

        // Remaining unmatched Safari creations get their own syncIds top-down.
        var safariOnlyNewOrdered: [String] = []
        for sid in newSafariIds where pendingSafariNew.contains(sid) {
            let syncId = UUID().uuidString
            safariUUIDToSyncId[sid] = syncId
            safariOnlyNewIds.insert(sid)
            safariOnlyNewOrdered.append(sid)
        }

        // Determine LWW winner when both sides changed.
        func chromeWinsConflict(chromeTime: TimeInterval?, safariTime: TimeInterval?) -> Bool {
            let cT = chromeTime ?? chrome.observedAt
            let sT = safariTime ?? safari.observedAt
            if abs(cT - sT) < 0.001 {
                return conflictPreference == .chrome
            }
            return cT > sT
        }

        // Resolved state map for all surviving nodes.
        var resolvedNodes: [String: CanonicalNode] = [:]
        var deleteFromChrome: [String] = []
        var deleteFromSafari: [String] = []
        var recreateOnChrome = Set<String>()
        var recreateOnSafari = Set<String>()
        var updateOnChrome = Set<String>()
        var updateOnSafari = Set<String>()
        var moveOnChrome = Set<String>()
        var moveOnSafari = Set<String>()

        // 1. Evaluate every existing Base node.
        for base in baseNodes {
            let cFlat = effectiveChromeId[base.syncId].flatMap { chromeFlat[$0] }
            let sFlat = effectiveSafariUUID[base.syncId].flatMap { safariFlat[$0] }

            switch (cFlat, sFlat) {
            case (nil, nil):
                // Deleted on both sides -> drop from base.
                continue

            case (nil, let s?):
                let sParent = resolveSafariParentSyncId(s.parentNativeOrRoot)
                let sHash = URLNormalizer.contentHash(nodeType: s.node.nodeType, title: s.node.title, url: s.node.url, parentSyncId: sParent)
                if sHash == base.contentHash {
                    // Deleted on Chrome, untouched on Safari -> delete from Safari.
                    deleteFromSafari.append(base.syncId)
                } else {
                    // Modify vs Delete conflict -> preserve Safari modification, recreate on Chrome!
                    summary.conflictsResolved += 1
                    recreateOnChrome.insert(base.syncId)
                    resolvedNodes[base.syncId] = CanonicalNode(
                        syncId: base.syncId,
                        chromeId: nil,
                        safariUUID: s.node.nativeId,
                        parentSyncId: sParent,
                        nodeType: s.node.nodeType,
                        title: s.node.title,
                        url: s.node.url,
                        orderIndex: s.orderIndex,
                        contentHash: sHash,
                        lastSyncedAt: now
                    )
                }

            case (let c?, nil):
                let cParent = resolveChromeParentSyncId(c.parentNativeOrRoot)
                let cHash = URLNormalizer.contentHash(nodeType: c.node.nodeType, title: c.node.title, url: c.node.url, parentSyncId: cParent)
                if cHash == base.contentHash {
                    // Deleted on Safari, untouched on Chrome -> delete from Chrome.
                    deleteFromChrome.append(base.syncId)
                } else {
                    // Modify vs Delete conflict -> preserve Chrome modification, recreate on Safari!
                    summary.conflictsResolved += 1
                    recreateOnSafari.insert(base.syncId)
                    resolvedNodes[base.syncId] = CanonicalNode(
                        syncId: base.syncId,
                        chromeId: c.node.nativeId,
                        safariUUID: nil,
                        parentSyncId: cParent,
                        nodeType: c.node.nodeType,
                        title: c.node.title,
                        url: c.node.url,
                        orderIndex: c.orderIndex,
                        contentHash: cHash,
                        lastSyncedAt: now
                    )
                }

            case (let c?, let s?):
                let cParent = resolveChromeParentSyncId(c.parentNativeOrRoot)
                let sParent = resolveSafariParentSyncId(s.parentNativeOrRoot)
                let cHash = URLNormalizer.contentHash(nodeType: c.node.nodeType, title: c.node.title, url: c.node.url, parentSyncId: cParent)
                let sHash = URLNormalizer.contentHash(nodeType: s.node.nodeType, title: s.node.title, url: s.node.url, parentSyncId: sParent)

                let cChanged = (cHash != base.contentHash)
                let sChanged = (sHash != base.contentHash)

                let chosenTitle: String
                let chosenURL: String?
                let chosenParent: String
                let chosenHash: String

                if !cChanged && !sChanged {
                    chosenTitle = base.title
                    chosenURL = base.url
                    chosenParent = base.parentSyncId
                    chosenHash = base.contentHash
                } else if cChanged && !sChanged {
                    chosenTitle = c.node.title
                    chosenURL = c.node.url
                    chosenParent = cParent
                    chosenHash = cHash
                    if c.node.title != s.node.title || URLNormalizer.normalize(c.node.url) != URLNormalizer.normalize(s.node.url) {
                        updateOnSafari.insert(base.syncId)
                    }
                    if cParent != sParent {
                        moveOnSafari.insert(base.syncId)
                    }
                } else if !cChanged && sChanged {
                    chosenTitle = s.node.title
                    chosenURL = s.node.url
                    chosenParent = sParent
                    chosenHash = sHash
                    if s.node.title != c.node.title || URLNormalizer.normalize(s.node.url) != URLNormalizer.normalize(c.node.url) {
                        updateOnChrome.insert(base.syncId)
                    }
                    if sParent != cParent {
                        moveOnChrome.insert(base.syncId)
                    }
                } else {
                    // Both sides changed
                    if cHash == sHash {
                        chosenTitle = c.node.title
                        chosenURL = c.node.url
                        chosenParent = cParent
                        chosenHash = cHash
                    } else {
                        summary.conflictsResolved += 1
                        if chromeWinsConflict(chromeTime: chrome.observedAt, safariTime: safari.observedAt) {
                            chosenTitle = c.node.title
                            chosenURL = c.node.url
                            chosenParent = cParent
                            chosenHash = cHash
                            if c.node.title != s.node.title || URLNormalizer.normalize(c.node.url) != URLNormalizer.normalize(s.node.url) {
                                updateOnSafari.insert(base.syncId)
                            }
                            if cParent != sParent {
                                moveOnSafari.insert(base.syncId)
                            }
                        } else {
                            chosenTitle = s.node.title
                            chosenURL = s.node.url
                            chosenParent = sParent
                            chosenHash = sHash
                            if s.node.title != c.node.title || URLNormalizer.normalize(s.node.url) != URLNormalizer.normalize(c.node.url) {
                                updateOnChrome.insert(base.syncId)
                            }
                            if sParent != cParent {
                                moveOnChrome.insert(base.syncId)
                            }
                        }
                    }
                }

                resolvedNodes[base.syncId] = CanonicalNode(
                    syncId: base.syncId,
                    chromeId: c.node.nativeId,
                    safariUUID: s.node.nativeId,
                    parentSyncId: chosenParent,
                    nodeType: base.nodeType,
                    title: chosenTitle,
                    url: chosenURL,
                    orderIndex: base.orderIndex,
                    contentHash: chosenHash,
                    lastSyncedAt: now
                )
            }
        }

        // 2. Add concurrent paired creations (present on both sides already!).
        for pair in matchedNewPairs {
            guard let cFlat = chromeFlat[pair.chromeId], let sFlat = safariFlat[pair.safariUUID] else { continue }
            let parentSyncId = resolveChromeParentSyncId(cFlat.parentNativeOrRoot)
            let chosenTitle: String
            let chosenURL: String?
            if cFlat.node.title != sFlat.node.title {
                summary.conflictsResolved += 1
                if chromeWinsConflict(chromeTime: chrome.observedAt, safariTime: safari.observedAt) {
                    chosenTitle = cFlat.node.title
                    chosenURL = cFlat.node.url
                    updateOnSafari.insert(pair.syncId)
                } else {
                    chosenTitle = sFlat.node.title
                    chosenURL = sFlat.node.url
                    updateOnChrome.insert(pair.syncId)
                }
            } else {
                chosenTitle = cFlat.node.title
                chosenURL = cFlat.node.url ?? sFlat.node.url
            }

            resolvedNodes[pair.syncId] = CanonicalNode(
                syncId: pair.syncId,
                chromeId: pair.chromeId,
                safariUUID: pair.safariUUID,
                parentSyncId: parentSyncId,
                nodeType: cFlat.node.nodeType,
                title: chosenTitle,
                url: chosenURL,
                orderIndex: cFlat.orderIndex,
                contentHash: URLNormalizer.contentHash(nodeType: cFlat.node.nodeType, title: chosenTitle, url: chosenURL, parentSyncId: parentSyncId),
                lastSyncedAt: now
            )
        }

        // Track existing (parentSyncId, normalizedURL) keys already surviving in resolvedNodes
        // so transient cloud duplicates in the same folder are never replicated across browsers.
        var survivingBookmarkParentURLKeys = Set<String>()
        var movedIntoChromeParentURLKeys = Set<String>()
        for node in resolvedNodes.values where node.nodeType == .bookmark {
            if let norm = URLNormalizer.normalize(node.url) {
                let key = "\(node.parentSyncId)\u{1F}\(norm)"
                survivingBookmarkParentURLKeys.insert(key)
                if moveOnChrome.contains(node.syncId) {
                    movedIntoChromeParentURLKeys.insert(key)
                }
            }
        }

        var ephemeralChromeDeletes: [(syncId: String, chromeId: String, node: BrowserBookmarkNode)] = []

        // 3. Add Chrome-only new creations -> create on Safari (skip if identical URL already exists in same folder).
        for cid in chromeOnlyNewIds {
            guard let cFlat = chromeFlat[cid], let syncId = chromeIdToSyncId[cid] else { continue }
            let parentSyncId = resolveChromeParentSyncId(cFlat.parentNativeOrRoot)
            if cFlat.node.nodeType == .bookmark, let norm = URLNormalizer.normalize(cFlat.node.url) {
                let dupKey = "\(parentSyncId)\u{1F}\(norm)"
                if survivingBookmarkParentURLKeys.contains(dupKey) {
                    // If a synced bookmark is being moved into this exact folder on Chrome where an unmatched
                    // duplicate with the same URL already sits, remove the duplicate so Chrome doesn't end up with 2 copies.
                    if movedIntoChromeParentURLKeys.contains(dupKey) {
                        ephemeralChromeDeletes.append((syncId: syncId, chromeId: cid, node: cFlat.node))
                    }
                    continue
                }
                survivingBookmarkParentURLKeys.insert(dupKey)
            }
            recreateOnSafari.insert(syncId)
            resolvedNodes[syncId] = CanonicalNode(
                syncId: syncId,
                chromeId: cid,
                safariUUID: nil,
                parentSyncId: parentSyncId,
                nodeType: cFlat.node.nodeType,
                title: cFlat.node.title,
                url: cFlat.node.url,
                orderIndex: cFlat.orderIndex,
                contentHash: URLNormalizer.contentHash(nodeType: cFlat.node.nodeType, title: cFlat.node.title, url: cFlat.node.url, parentSyncId: parentSyncId),
                lastSyncedAt: now
            )
        }

        // 4. Add Safari-only new creations -> create on Chrome (skip if identical URL already exists in same folder).
        for sid in safariOnlyNewOrdered {
            guard let sFlat = safariFlat[sid], let syncId = safariUUIDToSyncId[sid] else { continue }
            let parentSyncId = resolveSafariParentSyncId(sFlat.parentNativeOrRoot)
            if sFlat.node.nodeType == .bookmark, let norm = URLNormalizer.normalize(sFlat.node.url) {
                let dupKey = "\(parentSyncId)\u{1F}\(norm)"
                if survivingBookmarkParentURLKeys.contains(dupKey) {
                    continue
                }
                survivingBookmarkParentURLKeys.insert(dupKey)
            }
            recreateOnChrome.insert(syncId)
            resolvedNodes[syncId] = CanonicalNode(
                syncId: syncId,
                chromeId: nil,
                safariUUID: sid,
                parentSyncId: parentSyncId,
                nodeType: sFlat.node.nodeType,
                title: sFlat.node.title,
                url: sFlat.node.url,
                orderIndex: sFlat.orderIndex,
                contentHash: URLNormalizer.contentHash(nodeType: sFlat.node.nodeType, title: sFlat.node.title, url: sFlat.node.url, parentSyncId: parentSyncId),
                lastSyncedAt: now
            )
        }

        // 5. Resurrect any deleted ancestor folder that still has surviving children (orphan protection!).
        var deleteFromChromeSet = Set(deleteFromChrome)
        var deleteFromSafariSet = Set(deleteFromSafari)

        func ensureAncestorSurvives(_ syncId: String) {
            if syncId == LogicalRoot.bar.rawValue || syncId == LogicalRoot.menu.rawValue { return }
            if resolvedNodes[syncId] != nil { return }
            guard let base = baseBySyncId[syncId] else { return }

            deleteFromChromeSet.remove(syncId)
            deleteFromSafariSet.remove(syncId)

            let existsOnChrome = base.chromeId.flatMap { chromeFlat[$0] } != nil
            let existsOnSafari = base.safariUUID.flatMap { safariFlat[$0] } != nil
            if !existsOnChrome { recreateOnChrome.insert(syncId) }
            if !existsOnSafari { recreateOnSafari.insert(syncId) }

            resolvedNodes[syncId] = CanonicalNode(
                syncId: base.syncId,
                chromeId: existsOnChrome ? base.chromeId : nil,
                safariUUID: existsOnSafari ? base.safariUUID : nil,
                parentSyncId: base.parentSyncId,
                nodeType: base.nodeType,
                title: base.title,
                url: base.url,
                orderIndex: base.orderIndex,
                contentHash: base.contentHash,
                lastSyncedAt: now
            )
            ensureAncestorSurvives(base.parentSyncId)
        }

        for node in Array(resolvedNodes.values) {
            ensureAncestorSurvives(node.parentSyncId)
        }

        // 6. Cycle detection & breaking for concurrent mutual folder reparenting.
        for syncId in resolvedNodes.keys.sorted() {
            var visited = Set<String>()
            var current = syncId
            var chain: [String] = []
            while current != LogicalRoot.bar.rawValue && current != LogicalRoot.menu.rawValue {
                if visited.contains(current) {
                    // Found cycle! Break by reverting the node in the cycle whose move came from the LWW-losing side (or first with a base parent).
                    summary.cyclesBroken += 1
                    let preferChrome = chromeWinsConflict(chromeTime: chrome.observedAt, safariTime: safari.observedAt)
                    let revertTarget = chain.first { id in
                        guard let base = baseBySyncId[id], let res = resolvedNodes[id] else { return false }
                        if base.parentSyncId == res.parentSyncId { return false }
                        // Prefer reverting the side that loses conflictPreference/LWW
                        if preferChrome {
                            return moveOnChrome.contains(id) // came from Safari
                        } else {
                            return moveOnSafari.contains(id) // came from Chrome
                        }
                    } ?? chain.first { baseBySyncId[$0] != nil } ?? current

                    if let base = baseBySyncId[revertTarget], var reverted = resolvedNodes[revertTarget] {
                        reverted.parentSyncId = base.parentSyncId
                        reverted.contentHash = URLNormalizer.contentHash(
                            nodeType: reverted.nodeType,
                            title: reverted.title,
                            url: reverted.url,
                            parentSyncId: base.parentSyncId
                        )
                        resolvedNodes[revertTarget] = reverted

                        // Adjust move sets against actual browser parents
                        if let cid = reverted.chromeId, let cFlat = chromeFlat[cid],
                           resolveChromeParentSyncId(cFlat.parentNativeOrRoot) != base.parentSyncId {
                            moveOnChrome.insert(revertTarget)
                        } else {
                            moveOnChrome.remove(revertTarget)
                        }
                        if let sid = reverted.safariUUID, let sFlat = safariFlat[sid],
                           resolveSafariParentSyncId(sFlat.parentNativeOrRoot) != base.parentSyncId {
                            moveOnSafari.insert(revertTarget)
                        } else {
                            moveOnSafari.remove(revertTarget)
                        }
                    }
                    break
                }
                visited.insert(current)
                chain.append(current)
                guard let parent = resolvedNodes[current]?.parentSyncId else { break }
                current = parent
            }
        }

        // 7. Folder-level exact interleaved child order 3-way merge.
        var childrenByParent: [String: [String]] = [
            LogicalRoot.bar.rawValue: [],
            LogicalRoot.menu.rawValue: []
        ]
        for node in resolvedNodes.values {
            childrenByParent[node.parentSyncId, default: []].append(node.syncId)
            if node.nodeType == .folder && childrenByParent[node.syncId] == nil {
                childrenByParent[node.syncId] = []
            }
        }

        var nextFolderOrders: [String: [String]] = [:]
        var chromeReorders: [PatchOperation] = []
        var safariReorders: [PatchOperation] = []

        for (folderSyncId, survivingList) in childrenByParent {
            let survivingSet = Set(survivingList)
            let baseOrder = (baseFolderOrders[folderSyncId] ?? []).filter { survivingSet.contains($0) }

            let chromeFolderKey: String? = (folderSyncId == LogicalRoot.bar.rawValue || folderSyncId == LogicalRoot.menu.rawValue)
                ? folderSyncId
                : resolvedNodes[folderSyncId]?.chromeId
            let safariFolderKey: String? = (folderSyncId == LogicalRoot.bar.rawValue || folderSyncId == LogicalRoot.menu.rawValue)
                ? folderSyncId
                : resolvedNodes[folderSyncId]?.safariUUID

            let chromeOrder: [String] = (chromeFolderKey.flatMap { chromeRawOrders[$0] } ?? [])
                .compactMap { chromeIdToSyncId[$0] }
                .filter { survivingSet.contains($0) }
            let safariOrder: [String] = (safariFolderKey.flatMap { safariRawOrders[$0] } ?? [])
                .compactMap { safariUUIDToSyncId[$0] }
                .filter { survivingSet.contains($0) }

            let targetOrder = mergeChildOrder(
                survivingSet: survivingSet,
                baseOrder: baseOrder,
                chromeOrder: chromeOrder,
                safariOrder: safariOrder,
                chromeWins: chromeWinsConflict(chromeTime: chrome.observedAt, safariTime: safari.observedAt)
            )
            nextFolderOrders[folderSyncId] = targetOrder

            // Check if Chrome needs an explicit reorder after creates/moves/deletes.
            let chromeAlreadyInFolder = chromeOrder.filter { !recreateOnChrome.contains($0) && !moveOnChrome.contains($0) }
            let chromeAddedToFolder = targetOrder.filter { !chromeAlreadyInFolder.contains($0) }
            let chromeImplicitAfterOps = chromeAlreadyInFolder + chromeAddedToFolder
            if targetOrder.count > 1 && chromeImplicitAfterOps != targetOrder {
                chromeReorders.append(.reorder(parentSyncId: folderSyncId, orderedChildSyncIds: targetOrder))
                summary.chromeReorders += 1
            }

            // Check if Safari needs an explicit reorder after creates/moves/deletes.
            let safariAlreadyInFolder = safariOrder.filter { !recreateOnSafari.contains($0) && !moveOnSafari.contains($0) }
            let safariAddedToFolder = targetOrder.filter { !safariAlreadyInFolder.contains($0) }
            let safariImplicitAfterOps = safariAlreadyInFolder + safariAddedToFolder
            if targetOrder.count > 1 && safariImplicitAfterOps != targetOrder {
                safariReorders.append(.reorder(parentSyncId: folderSyncId, orderedChildSyncIds: targetOrder))
                summary.safariReorders += 1
            }
        }

        // 8. Assemble Chrome & Safari patch operations and deletion previews.
        var chromeOps: [PatchOperation] = []
        var safariOps: [PatchOperation] = []

        for syncId in recreateOnChrome {
            guard let node = resolvedNodes[syncId] else { continue }
            if node.nodeType == .folder {
                chromeOps.append(.createFolder(syncId: syncId, parentSyncId: node.parentSyncId, title: node.title, index: nil))
            } else {
                chromeOps.append(.createBookmark(syncId: syncId, parentSyncId: node.parentSyncId, title: node.title, url: node.url ?? "", index: nil))
            }
            summary.chromeCreates += 1
        }

        for syncId in recreateOnSafari {
            guard let node = resolvedNodes[syncId] else { continue }
            if node.nodeType == .folder {
                safariOps.append(.createFolder(syncId: syncId, parentSyncId: node.parentSyncId, title: node.title, index: nil))
            } else {
                safariOps.append(.createBookmark(syncId: syncId, parentSyncId: node.parentSyncId, title: node.title, url: node.url ?? "", index: nil))
            }
            summary.safariCreates += 1
        }

        for syncId in updateOnChrome where !recreateOnChrome.contains(syncId) {
            guard let node = resolvedNodes[syncId] else { continue }
            chromeOps.append(.update(syncId: syncId, title: node.title, url: node.url))
            summary.chromeUpdates += 1
        }

        for syncId in updateOnSafari where !recreateOnSafari.contains(syncId) {
            guard let node = resolvedNodes[syncId] else { continue }
            safariOps.append(.update(syncId: syncId, title: node.title, url: node.url))
            summary.safariUpdates += 1
        }

        for syncId in moveOnChrome where !recreateOnChrome.contains(syncId) {
            guard let node = resolvedNodes[syncId] else { continue }
            chromeOps.append(.move(syncId: syncId, newParentSyncId: node.parentSyncId, index: nil))
            summary.chromeMoves += 1
        }

        for syncId in moveOnSafari where !recreateOnSafari.contains(syncId) {
            guard let node = resolvedNodes[syncId] else { continue }
            safariOps.append(.move(syncId: syncId, newParentSyncId: node.parentSyncId, index: nil))
            summary.safariMoves += 1
        }

        chromeOps.append(contentsOf: chromeReorders)
        safariOps.append(contentsOf: safariReorders)

        var chromeDeletePreviews: [DeletionPreviewItem] = []
        var ephemeralChromeIdBySyncId: [String: String] = [:]
        for syncId in deleteFromChrome where deleteFromChromeSet.contains(syncId) {
            chromeOps.append(.delete(syncId: syncId))
            summary.chromeDeletes += 1
            if let base = baseBySyncId[syncId] {
                chromeDeletePreviews.append(DeletionPreviewItem(syncId: syncId, nodeType: base.nodeType, title: base.title, url: base.url))
            }
        }
        for dup in ephemeralChromeDeletes {
            ephemeralChromeIdBySyncId[dup.syncId] = dup.chromeId
            chromeOps.append(.delete(syncId: dup.syncId))
            summary.chromeDeletes += 1
            chromeDeletePreviews.append(DeletionPreviewItem(syncId: dup.syncId, nodeType: dup.node.nodeType, title: dup.node.title, url: dup.node.url))
        }

        var safariDeletePreviews: [DeletionPreviewItem] = []
        for syncId in deleteFromSafari where deleteFromSafariSet.contains(syncId) {
            safariOps.append(.delete(syncId: syncId))
            summary.safariDeletes += 1
            if let base = baseBySyncId[syncId] {
                safariDeletePreviews.append(DeletionPreviewItem(syncId: syncId, nodeType: base.nodeType, title: base.title, url: base.url))
            }
        }

        let finalNodes = assignOrderIndices(nodes: Array(resolvedNodes.values), folderOrders: nextFolderOrders)
        let allKnownForDepth = finalNodes + baseNodes.filter { resolvedNodes[$0.syncId] == nil }

        return MergePlan(
            chromeOperations: sortOperationsTopologically(chromeOps, nodes: allKnownForDepth),
            safariOperations: sortOperationsTopologically(safariOps, nodes: allKnownForDepth),
            nextBaseNodes: finalNodes,
            nextFolderOrders: nextFolderOrders,
            chromeDeletionPreviews: chromeDeletePreviews,
            safariDeletionPreviews: safariDeletePreviews,
            ephemeralChromeIdBySyncId: ephemeralChromeIdBySyncId,
            summary: summary
        )
    }

    // MARK: - Order 3-Way Merge Helper

    private func mergeChildOrder(
        survivingSet: Set<String>,
        baseOrder: [String],
        chromeOrder: [String],
        safariOrder: [String],
        chromeWins: Bool
    ) -> [String] {
        guard !survivingSet.isEmpty else { return [] }

        let baseSet = Set(baseOrder)
        let chromeRelBase = chromeOrder.filter { baseSet.contains($0) }
        let safariRelBase = safariOrder.filter { baseSet.contains($0) }

        let chromeReordered = (chromeRelBase.count == baseOrder.count && chromeRelBase != baseOrder)
        let safariReordered = (safariRelBase.count == baseOrder.count && safariRelBase != baseOrder)

        var result: [String]
        let secondaryOrder: [String]

        if chromeReordered && !safariReordered {
            result = chromeOrder
            secondaryOrder = safariOrder
        } else if !chromeReordered && safariReordered {
            result = safariOrder
            secondaryOrder = chromeOrder
        } else if chromeReordered && safariReordered {
            if chromeWins {
                result = chromeOrder
                secondaryOrder = safariOrder
            } else {
                result = safariOrder
                secondaryOrder = chromeOrder
            }
        } else {
            // Neither reordered existing items: start from baseOrder, weave in Chrome's additions, then Safari's.
            result = baseOrder
            result = weaveOrder(base: result, incoming: chromeOrder)
            secondaryOrder = safariOrder
        }

        result = weaveOrder(base: result, incoming: secondaryOrder)

        // Append any surviving items not present in either side's raw list (e.g. just moved into folder).
        let present = Set(result)
        let remaining = survivingSet.subtracting(present).sorted()
        result.append(contentsOf: remaining)
        return result
    }

    /// Inserts elements from `incoming` that are missing from `base` right after their nearest preceding
    /// shared element in `incoming` (preserving local positional context!).
    private func weaveOrder(base: [String], incoming: [String]) -> [String] {
        var result = base
        var present = Set(result)
        var lastAnchor: String? = nil

        for item in incoming {
            if present.contains(item) {
                lastAnchor = item
            } else {
                if let anchor = lastAnchor, let idx = result.firstIndex(of: anchor) {
                    result.insert(item, at: idx + 1)
                } else {
                    // Item appeared before any shared anchor -> insert at front.
                    result.insert(item, at: 0)
                }
                present.insert(item)
                lastAnchor = item
            }
        }
        return result
    }

    // MARK: - General Helpers

    private func dedupKey(for node: BrowserBookmarkNode) -> String {
        switch node.nodeType {
        case .folder:
            return "F|\(node.title.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .bookmark:
            let normalized = URLNormalizer.normalize(node.url) ?? ""
            return "B|\(normalized)"
        }
    }

    private func topologicalNativeOrder(snapshot: BrowserSnapshot) -> [String] {
        var ordered: [String] = []
        func visit(_ nodes: [BrowserBookmarkNode]) {
            for node in nodes {
                ordered.append(node.nativeId)
                if node.nodeType == .folder {
                    visit(node.children)
                }
            }
        }
        visit(snapshot.rootBarChildren)
        visit(snapshot.rootMenuChildren)
        return ordered
    }

    private func assignOrderIndices(nodes: [CanonicalNode], folderOrders: [String: [String]]) -> [CanonicalNode] {
        var indexLookup: [String: Int] = [:]
        for (_, order) in folderOrders {
            for (idx, syncId) in order.enumerated() {
                indexLookup[syncId] = idx
            }
        }
        return nodes.map { node in
            var copy = node
            copy.orderIndex = indexLookup[node.syncId] ?? node.orderIndex
            return copy
        }.sorted { ($0.parentSyncId, $0.orderIndex, $0.syncId) < ($1.parentSyncId, $1.orderIndex, $1.syncId) }
    }

    /// Ensures deterministic topological execution order:
    /// 1. createFolder (top-down by depth)
    /// 2. createBookmark
    /// 3. update
    /// 4. move (top-down)
    /// 5. reorder
    /// 6. delete (bottom-up by depth)
    private func sortOperationsTopologically(_ ops: [PatchOperation], nodes: [CanonicalNode]) -> [PatchOperation] {
        let byId = Dictionary(nodes.map { ($0.syncId, $0) }, uniquingKeysWith: { first, _ in first })

        func depth(of syncId: String) -> Int {
            var d = 0
            var cur = syncId
            var seen = Set<String>()
            while cur != LogicalRoot.bar.rawValue && cur != LogicalRoot.menu.rawValue {
                if seen.contains(cur) { break }
                seen.insert(cur)
                guard let parent = byId[cur]?.parentSyncId else { break }
                cur = parent
                d += 1
            }
            return d
        }

        var createFolders: [(Int, PatchOperation)] = []
        var createBookmarks: [PatchOperation] = []
        var updates: [PatchOperation] = []
        var moves: [(Int, PatchOperation)] = []
        var reorders: [PatchOperation] = []
        var deletes: [(Int, PatchOperation)] = []

        for op in ops {
            switch op {
            case .createFolder(let syncId, _, _, _):
                createFolders.append((depth(of: syncId), op))
            case .createBookmark:
                createBookmarks.append(op)
            case .update:
                updates.append(op)
            case .move(let syncId, _, _):
                moves.append((depth(of: syncId), op))
            case .reorder:
                reorders.append(op)
            case .delete(let syncId):
                deletes.append((depth(of: syncId), op))
            }
        }

        createFolders.sort { $0.0 < $1.0 }
        moves.sort { $0.0 < $1.0 }
        deletes.sort { $0.0 > $1.0 } // bottom-up

        var result: [PatchOperation] = []
        result.reserveCapacity(ops.count)
        result.append(contentsOf: createFolders.map(\.1))
        result.append(contentsOf: createBookmarks)
        result.append(contentsOf: updates)
        result.append(contentsOf: moves.map(\.1))
        result.append(contentsOf: reorders)
        result.append(contentsOf: deletes.map(\.1))
        return result
    }
}
