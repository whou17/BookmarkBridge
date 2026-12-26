import AppKit
import BookmarkBridgeCore
import SwiftUI

@main
struct BookmarkBridgeApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra("BookmarkBridge", systemImage: model.menuBarIconName) {
            // 1. Status Header
            Text(model.statusHeadline)
                .disabled(true)

            if let boundName = model.state.boundProfileDisplayName {
                let totalSelected = model.state.boundProfileDirs.count
                let onlineActive = model.state.activeClientCount
                Text("Chrome 同步目标：\(boundName)（\(onlineActive)/\(totalSelected) 在线）")
                    .disabled(true)
            }

            Divider()

            // 2. Urgent Action Alerts (Permission / Circuit Breaker / Deferred Safari Queue)
            if !model.state.hasFullDiskAccess {
                Button("授予完全磁盘访问权限...") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "permission-guide")
                }
            }

            if model.state.pendingDeletionApproval != nil {
                Button("审核批量删除保护...") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "deletion-confirm")
                }
            }

            if model.state.deferredSafariOperationCount > 0 {
                Button("立即写入暂存的 Safari 变更（\(model.state.deferredSafariOperationCount) 项）") {
                    model.flushDeferredSafari()
                }
            }

            // 3. Core Sync Controls
            Button("立即同步") {
                model.syncNow()
            }
            .disabled(!model.state.hasFullDiskAccess || model.state.status == .syncing)

            Toggle(
                "开启自动同步",
                isOn: Binding(
                    get: { model.state.autoSyncEnabled },
                    set: { model.setAutoSync($0) }
                )
            )

            Divider()

            // 4. Chrome Multi-Profile Selection
            Menu("Chrome 配置文件（可多选）") {
                if model.state.availableProfiles.isEmpty {
                    Text("未检测到本地 Chrome 配置文件")
                        .disabled(true)
                } else {
                    ForEach(model.state.availableProfiles) { profile in
                        Button {
                            model.toggleProfile(profile.directoryName)
                        } label: {
                            let isSelected = model.state.isProfileBound(profile.directoryName)
                            let isOnline = model.state.isProfileOnline(profile.directoryName)
                            let prefix = isSelected ? "✓ " : "   "
                            let emailPart = profile.email.map { " (\($0))" } ?? ""
                            let onlinePart = isOnline ? " · 在线" : ""
                            Text("\(prefix)\(profile.displayName) [\(profile.directoryName)]\(emailPart)\(onlinePart)")
                        }
                    }
                }
                Divider()
                Button("刷新配置文件列表") {
                    model.refreshProfiles()
                }
            }

            // 5. Sync Policies
            Menu("Safari 同步模式") {
                Button {
                    model.setSafariWritePolicy(.iCloudSafeReadOnly)
                } label: {
                    Text("\(model.state.safariWritePolicy == .iCloudSafeReadOnly ? "✓ " : "   ")iCloud 安全模式：只读 Safari，Chrome 多账号互通（推荐）")
                }
                Divider()
                Button {
                    model.setSafariWritePolicy(.deferWhileSafariRunning)
                } label: {
                    Text("\(model.state.safariWritePolicy == .deferWhileSafariRunning ? "✓ " : "   ")双向写回：Safari 退出时落盘（仅未开 iCloud 时建议）")
                }
                Button {
                    model.setSafariWritePolicy(.live)
                } label: {
                    Text("\(model.state.safariWritePolicy == .live ? "✓ " : "   ")双向写回：Safari 运行中实时落盘（仅未开 iCloud 时建议）")
                }
            }

            Menu("冲突平局默认偏好") {
                Button {
                    model.setConflictPreference(.chrome)
                } label: {
                    Text("\(model.state.conflictPreference == .chrome ? "✓ " : "   ")优先保留 Chrome")
                }
                Button {
                    model.setConflictPreference(.safari)
                } label: {
                    Text("\(model.state.conflictPreference == .safari ? "✓ " : "   ")优先保留 Safari")
                }
            }

            Toggle(
                "开机自动启动",
                isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                )
            )

            Divider()

            // 6. Maintenance & Quit
            Button("导出书签给 Safari 导入 (HTML)...") {
                model.exportHTMLForSafariImport()
            }

            Button("查看同步日志...") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "sync-logs")
            }

            Button("打开自动备份目录") {
                model.openBackupsFolder()
            }

            Divider()

            Button("退出 BookmarkBridge") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }

        Window("完全磁盘访问权限引导", id: "permission-guide") {
            PermissionGuideView(model: model)
        }
        .windowResizability(.contentSize)

        Window("批量删除保护确认", id: "deletion-confirm") {
            DeletionConfirmView(model: model)
        }
        .windowResizability(.contentSize)

        Window("BookmarkBridge 同步日志", id: "sync-logs") {
            SyncLogsView(model: model)
        }
    }
}
