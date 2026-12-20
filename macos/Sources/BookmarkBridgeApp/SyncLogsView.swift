import BookmarkBridgeCore
import SwiftUI

struct SyncLogsView: View {
    @ObservedObject var model: AppModel

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近 50 条同步日志")
                    .font(.headline)
                Spacer()
                Button("打开备份目录") {
                    model.openBackupsFolder()
                }
            }

            if model.state.recentLogs.isEmpty {
                Spacer()
                HStack {
                    Spacer()
                    Text("暂无同步记录")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Spacer()
            } else {
                List(model.state.recentLogs) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(color(for: entry.level))
                            .frame(width: 8, height: 8)
                            .padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(Self.formatter.string(from: Date(timeIntervalSince1970: entry.timestamp)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text("[\(entry.source.rawValue)/\(entry.action)]")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.summary)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 360)
    }

    private func color(for level: SyncLogLevel) -> Color {
        switch level {
        case .info: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
