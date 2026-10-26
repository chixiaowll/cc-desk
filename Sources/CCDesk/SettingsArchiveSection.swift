import SwiftUI
import CCDeskCore

/// 设置 › 通用 › 对话备份（设计 §33）：开关、立即备份、在访达中显示、上次备份结果。
struct SettingsArchiveSection: View {
    let archiver: TranscriptArchiver
    @AppStorage(TranscriptArchiver.enabledKey) private var enabled = true
    @State private var running = false
    @State private var result: String?

    var body: some View {
        Section(L("settings.archive")) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(L("settings.archive.toggle"), isOn: $enabled)
                SettingsNote(text: L("settings.archive.note"))
            }
            HStack(spacing: 8) {
                Button(L("settings.archive.runNow")) {
                    running = true
                    archiver.runNow { stats in
                        running = false
                        result = L("settings.archive.result", stats.scanned, stats.cloned)
                    }
                }
                .disabled(!enabled || running)
                Button(L("files.menu.reveal")) {
                    try? FileManager.default.createDirectory(at: archiver.archiveRoot, withIntermediateDirectories: true)
                    FileActions.reveal(archiver.archiveRoot.path)
                }
                if running { ProgressView().controlSize(.small) }
                if let result { SettingsStatus(text: result, tone: .success) }
            }
        }
    }
}
