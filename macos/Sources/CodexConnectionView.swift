import AppKit
import SwiftUI

@MainActor struct CodexConnectionView: View {
    @ObservedObject var connection: CodexConnection
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(connection.status, systemImage: connection.busy ? "sparkles" : "terminal")
                Spacer()
                if connection.busy || connection.checking { ProgressView().controlSize(.small) }
            }
            if !connection.version.isEmpty { Text(connection.version).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary) }
            HStack {
                Button("重新检查") { Task { await connection.refresh() } }.disabled(connection.checking || connection.busy)
                if connection.enabled {
                    Button("断开画布连接") { connection.stop() }
                } else {
                    Button("启用画布连接") { connection.start() }
                        .disabled(!connection.installed || !connection.loggedIn || connection.checking)
                }
                if !connection.loggedIn {
                    Button("复制登录命令") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("codex login", forType: .string) }
                }
            }
            Text("在 Studio 当前画布中选择「Codex 生图」，生成后保存到本画布素材并插入画布。")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }.task { await connection.refresh() }
    }
}
