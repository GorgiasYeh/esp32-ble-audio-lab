import NotesKit
import SwiftUI

/// 設定：Claude API key（存鑰匙圈）、測試連線（ADR 0016）；裝置上草稿（ADR 0018）。
struct SettingsView: View {
    @ObservedObject var notes: NotesStore
    @Environment(\.dismiss) private var dismiss
    @State private var keyInput = ""
    @State private var status: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if notes.hasAPIKey {
                        Label("已儲存（在這台裝置的鑰匙圈）", systemImage: "key.fill").foregroundStyle(.green)
                        Button(testing ? "測試中…" : "測試連線") { test() }.disabled(testing)
                        Button("刪除金鑰", role: .destructive) { notes.deleteKey(); status = nil }
                    }
                    SecureField(notes.hasAPIKey ? "換一把金鑰（sk-ant-…）" : "貼上金鑰（sk-ant-…）", text: $keyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("儲存") { save() }.disabled(keyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let status { Text(status).font(.footnote) }
                } header: {
                    Text("Claude API key")
                } footer: {
                    Text("用來產生摘要（\(Summarizer.defaultModel)）。到 platform.claude.com → API Keys 建立。只存在這台 iPhone 的鑰匙圈，不會同步到 iCloud。產生摘要時會把逐字稿送到 Anthropic。")
                }

                Section {
                    if let why = notes.draftUnavailableReason {
                        Label(why, systemImage: "iphone.slash").foregroundStyle(.secondary)
                    } else {
                        Toggle("轉完文字自動產生草稿", isOn: $notes.autoDraft)
                    }
                    LabeledContent("模型", value: "Apple 裝置上模型")
                } header: {
                    Text("摘要草稿（手機上）")
                } footer: {
                    Text("用 Apple Intelligence 在手機上整理重點：免費、離線，逐字稿不離開手機。品質比 Claude 摘要差，只整理重點，不產生決議與待辦（ADR 0018）。")
                }

                Section("轉文字") {
                    LabeledContent("引擎", value: "Apple SpeechTranscriber（裝置上）")
                    LabeledContent("語言", value: AppleTranscriber.defaultLocale)
                }
            }
            .navigationTitle("設定")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private func save() {
        do {
            try notes.saveKey(keyInput)
            keyInput = ""
            test()
        } catch {
            status = "儲存失敗：\(error.localizedDescription)"
        }
    }

    private func test() {
        testing = true
        status = nil
        Task {
            defer { testing = false }
            do {
                try await notes.verifyKey()
                status = "✓ 金鑰可以用"
            } catch {
                status = "✗ \(error.localizedDescription)"
            }
        }
    }
}
