import SwiftUI

struct PermissionGuideView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 32))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("需要完全磁盘访问权限")
                        .font(.title3.bold())
                    Text("用于读取并原位更新 ~/Library/Safari/Bookmarks.plist")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("操作步骤：")
                    .font(.headline)
                Text("1. 点击下方「打开系统设置」前往「隐私与安全性 -> 完全磁盘访问权限」。")
                Text("2. 点击列表左下角「+」添加并勾选 BookmarkBridge.app。")
                Text("3. 授权完成后点击下方「重新检测」即可开始同步。")
                Text("提示：如果重新本地编译且未使用固定 Keychain 证书签名，macOS 可能会重置该权限，重新勾选一次即可。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .font(.callout)

            HStack {
                if model.state.hasFullDiskAccess {
                    Label("权限已就绪", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("重新检测") {
                    model.recheckPermissions()
                    if model.state.hasFullDiskAccess {
                        dismiss()
                    }
                }
                Button("打开系统设置") {
                    model.openFullDiskAccessSettings()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}
