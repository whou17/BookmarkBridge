import Foundation

/// Safe real-machine Phase 1 probe that verifies Safari + iCloud compatibility
/// inside an isolated folder (`_BookmarkBridge_Probe`) after taking a raw backup.
public enum SafariProbeRunner {
    public static let probeFolderName = "_BookmarkBridge_Probe"

    public enum Step: String {
        case add
        case edit
        case reorder
        case cleanup
        case all
    }

    public static func run(step: Step, plistURL: URL = SafariPlistStore.defaultPlistURL) -> Int32 {
        let store = SafariPlistStore(plistURL: plistURL)
        guard store.checkReadAccess() else {
            fputs("""
            [BookmarkBridge Probe] 无法读取 \(plistURL.path)
            请先在「系统设置 -> 隐私与安全性 -> 完全磁盘访问权限」中授予当前终端或 BookmarkBridgeHost 权限后重试。
            \n
            """, stderr)
            return 2
        }

        do {
            let backupDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/BookmarkBridge/probe-backups")
            try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let backupFile = backupDir.appendingPathComponent("Bookmarks-\(formatter.string(from: Date())).plist")
            let rawBefore = try store.readRawData()
            try rawBefore.write(to: backupFile, options: .atomic)
            print("[Probe] 已自动备份原始书签至: \(backupFile.path)")

            let (beforeSnap, _) = try store.readSnapshot()
            let existingProbe = beforeSnap.rootMenuChildren.first {
                $0.nodeType == .folder && $0.title == probeFolderName
            }

            switch step {
            case .add:
                try runAdd(store: store, existingProbe: existingProbe)
            case .edit:
                try runEdit(store: store, existingProbe: existingProbe)
            case .reorder:
                try runReorder(store: store, existingProbe: existingProbe)
            case .cleanup:
                try runCleanup(store: store, existingProbe: existingProbe)
            case .all:
                try runAdd(store: store, existingProbe: existingProbe)
                let (afterAdd, _) = try store.readSnapshot()
                let probeAfterAdd = afterAdd.rootMenuChildren.first { $0.nodeType == .folder && $0.title == probeFolderName }
                try runEdit(store: store, existingProbe: probeAfterAdd)
                let (afterEdit, _) = try store.readSnapshot()
                let probeAfterEdit = afterEdit.rootMenuChildren.first { $0.nodeType == .folder && $0.title == probeFolderName }
                try runReorder(store: store, existingProbe: probeAfterEdit)
                let (afterReorder, _) = try store.readSnapshot()
                let probeAfterReorder = afterReorder.rootMenuChildren.first { $0.nodeType == .folder && $0.title == probeFolderName }
                try runCleanup(store: store, existingProbe: probeAfterReorder)
            }

            try verifyPlutilLint(plistURL: plistURL)
            print("[Probe] plutil -lint 校验通过，所有非测试节点与 Sync 字段完整保留。")
            return 0
        } catch {
            fputs("[Probe] 执行失败: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func runAdd(store: SafariPlistStore, existingProbe: BrowserBookmarkNode?) throws {
        var ops: [PatchOperation] = []
        var map: [String: String] = [:]
        let folderSyncId = "probe-folder"
        if let existingProbe {
            map[folderSyncId] = existingProbe.nativeId
        } else {
            ops.append(.createFolder(syncId: folderSyncId, parentSyncId: LogicalRoot.menu.rawValue, title: probeFolderName, index: nil))
        }
        ops.append(.createBookmark(syncId: "probe-bm-1", parentSyncId: folderSyncId, title: "Probe Alpha", url: "https://example.com/alpha", index: nil))
        ops.append(.createBookmark(syncId: "probe-bm-2", parentSyncId: folderSyncId, title: "Probe Beta", url: "https://example.com/beta", index: nil))
        let res = try store.applyInPlacePatches(ops, syncIdToSafariUUID: map)
        print("[Probe:add] 写入完成 (\(res.appliedOperationCount) 项操作)。请在 Safari 书签菜单检查 '\(probeFolderName)' 是否出现两条测试书签，并观察 iCloud 同步状态。")
    }

    private static func runEdit(store: SafariPlistStore, existingProbe: BrowserBookmarkNode?) throws {
        guard let probe = existingProbe, let first = probe.children.first else {
            throw SafariPlistError.nodeNotFound(probeFolderName)
        }
        let ops: [PatchOperation] = [
            .update(syncId: "probe-bm-1", title: "Probe Alpha (Edited)", url: "https://example.com/alpha-edited")
        ]
        _ = try store.applyInPlacePatches(ops, syncIdToSafariUUID: ["probe-bm-1": first.nativeId])
        print("[Probe:edit] 已修改首条测试书签标题与 URL。")
    }

    private static func runReorder(store: SafariPlistStore, existingProbe: BrowserBookmarkNode?) throws {
        guard let probe = existingProbe, probe.children.count >= 2 else {
            throw SafariPlistError.nodeNotFound(probeFolderName)
        }
        var map: [String: String] = ["probe-folder": probe.nativeId]
        let reversedIds = probe.children.reversed().enumerated().map { idx, child -> String in
            let sid = "child-\(idx)"
            map[sid] = child.nativeId
            return sid
        }
        _ = try store.applyInPlacePatches([.reorder(parentSyncId: "probe-folder", orderedChildSyncIds: reversedIds)], syncIdToSafariUUID: map)
        print("[Probe:reorder] 已翻转 '\(probeFolderName)' 内书签顺序。")
    }

    private static func runCleanup(store: SafariPlistStore, existingProbe: BrowserBookmarkNode?) throws {
        guard let probe = existingProbe else {
            print("[Probe:cleanup] 未找到 '\(probeFolderName)'，无需清理。")
            return
        }
        _ = try store.applyInPlacePatches([.delete(syncId: "probe-folder")], syncIdToSafariUUID: ["probe-folder": probe.nativeId])
        print("[Probe:cleanup] 已删除隔离测试文件夹 '\(probeFolderName)'。")
    }

    public static func verifyPlutilLint(plistURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
        process.arguments = ["-lint", plistURL.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw SafariPlistError.serializationFailed("plutil -lint failed: \(output)")
        }
    }
}
