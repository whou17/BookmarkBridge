import AppKit
import BookmarkBridgeCore
import Foundation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    @Published var state: CoordinatorStateSnapshot
    @Published var launchAtLogin: Bool = false

    private let coordinator: SyncCoordinator?
    private let startupError: String?

    init() {
        do {
            let sqlite = try SQLiteStore()
            let coord = SyncCoordinator(sqliteStore: sqlite)
            self.coordinator = coord
            self.startupError = nil
            self.state = coord.currentSnapshot()
            self.launchAtLogin = Self.currentLaunchAtLoginStatus()

            coord.onStateChanged = { [weak self] newState in
                Task { @MainActor in
                    self?.state = newState
                }
            }
            coord.start()
        } catch {
            self.coordinator = nil
            self.startupError = error.localizedDescription
            self.state = CoordinatorStateSnapshot(
                status: .error("初始化数据库失败: \(error.localizedDescription)"),
                lastSyncedAt: nil,
                autoSyncEnabled: false,
                safariWritePolicy: .deferWhileSafariRunning,
                conflictPreference: .chrome,
                hasFullDiskAccess: false,
                availableProfiles: [],
                boundProfileDir: nil,
                connectedClients: [],
                deferredSafariOperationCount: 0,
                pendingDeletionApproval: nil,
                recentLogs: []
            )
        }
    }

    var menuBarIconName: String {
        switch state.status {
        case .missingPermission, .error, .pendingDeletionApproval:
            return "exclamationmark.triangle"
        case .deferredSafariWrite:
            return "book.closed"
        case .syncing:
            return "book.closed.circle.fill"
        default:
            return "book.closed.fill"
        }
    }

    var statusHeadline: String {
        switch state.status {
        case .idle:
            if !state.isChromeConnected {
                return "等待 Chrome 扩展连接"
            }
            if let last = state.lastSyncedAt {
                return "已同步 · \(Self.relativeTimeString(from: last))"
            }
            return "已就绪 · 尚未同步"
        case .syncing:
            return "正在同步书签..."
        case .missingPermission:
            return "缺少完全磁盘访问权限"
        case .waitingForChrome:
            return "Chrome 扩展未连接"
        case .pendingDeletionApproval:
            return "批量删除保护已触发（待确认）"
        case .deferredSafariWrite(let count):
            return "待写入 Safari（\(count) 项，退出 Safari 后自动落盘）"
        case .error(let msg):
            return "异常：\(msg)"
        }
    }

    func syncNow() {
        coordinator?.triggerManualSync()
    }

    func flushDeferredSafari() {
        coordinator?.flushDeferredSafariWrites(force: true)
    }

    func setAutoSync(_ enabled: Bool) {
        coordinator?.setAutoSyncEnabled(enabled)
    }

    func setSafariWritePolicy(_ policy: SafariWritePolicy) {
        coordinator?.setSafariWritePolicy(policy)
    }

    func setConflictPreference(_ pref: ConflictPreference) {
        coordinator?.setConflictPreference(pref)
    }

    func toggleProfile(_ directoryName: String) {
        coordinator?.toggleBoundProfile(directoryName)
    }

    func selectProfile(_ directoryName: String) {
        coordinator?.selectBoundProfile(directoryName)
    }

    func refreshProfiles() {
        coordinator?.refreshProfiles()
    }

    func recheckPermissions() {
        coordinator?.recheckPermissions()
    }

    func approvePendingDeletion() {
        coordinator?.approvePendingDeletion()
    }

    func cancelPendingDeletion() {
        coordinator?.cancelPendingDeletion()
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func openBackupsFolder() {
        let url = coordinator?.backupManager.backupsDirectory ?? BackupManager.defaultBackupsDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    func exportHTMLForSafariImport() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = "导出书签给 Safari 原生导入"
        panel.message = "导出后请在 Safari 顶部菜单点击「文件 -> 导入自 -> 书签 HTML 文件...」，即可安全同步至 iCloud 与 iPhone。"
        panel.nameFieldStringValue = "BookmarkBridge-Safari-Export.html"
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try coordinator?.exportBookmarksHTML(to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "导出书签 HTML 失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = Self.currentLaunchAtLoginStatus()
        } catch {
            launchAtLogin = Self.currentLaunchAtLoginStatus()
        }
    }

    private static func currentLaunchAtLoginStatus() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    private static func relativeTimeString(from timestamp: TimeInterval) -> String {
        let diff = max(0, Date().timeIntervalSince1970 - timestamp)
        if diff < 60 { return "刚刚" }
        if diff < 3600 { return "\(Int(diff / 60)) 分钟前" }
        if diff < 86400 { return "\(Int(diff / 3600)) 小时前" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }
}
