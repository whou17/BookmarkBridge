import BookmarkBridgeCore
import SwiftUI

struct DeletionConfirmView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let approval = model.state.pendingDeletionApproval {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("批量删除保护已触发")
                            .font(.title3.bold())
                        Text("检测到大规模书签删除计划，已自动暂停执行以防云同步异常或误删。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(approval.trips) { trip in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            let sideLabel = trip.targetSide == .safari ? "Safari" : "Chrome"
                            let pct = Int((trip.deleteRatio * 100).rounded())
                            Text("目标端：\(sideLabel) · 计划删除 \(trip.deleteCount) 项（占总数 \(pct)%）")
                                .font(.headline)

                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(trip.previews.prefix(50)) { item in
                                        HStack(spacing: 6) {
                                            Image(systemName: item.nodeType == .folder ? "folder" : "bookmark")
                                                .foregroundStyle(.secondary)
                                            Text(item.title)
                                                .lineLimit(1)
                                            if let url = item.url {
                                                Text(url)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .font(.callout)
                                    }
                                    if trip.previews.count > 50 {
                                        Text("... 以及其余 \(trip.previews.count - 50) 项")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxHeight: 180)
                        }
                    }
                }

                HStack {
                    Spacer()
                    Button("取消本次同步") {
                        model.cancelPendingDeletion()
                        dismiss()
                    }
                    Button("确认删除并继续", role: .destructive) {
                        model.approvePendingDeletion()
                        dismiss()
                    }
                }
            } else {
                Text("当前没有待确认的删除操作。")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("关闭") { dismiss() }
                }
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
