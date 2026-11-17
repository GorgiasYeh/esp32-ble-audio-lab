import BLEAudioKit
import NotesKit
import SwiftUI

struct RecordingsView: View {
    @ObservedObject var store: RecordingStore
    @ObservedObject var notes: NotesStore
    @State private var shareItem: ShareItem?
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                if store.items.isEmpty {
                    Text("還沒有錄音。到「裝置」分頁按 PWR 或「開始錄音」。").foregroundStyle(.secondary)
                }
                ForEach(store.items) { m in
                    NavigationLink(value: m.id) { row(m) }
                        .onAppear { notes.load(m) }
                        .swipeActions {
                            Button("刪除", role: .destructive) { store.delete(m) }
                        }
                }
            }
            .monospacedDigit()
            .navigationTitle("錄音")
            .navigationDestination(for: String.self) { RecordingDetailView(store: store, notes: notes, id: $0) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("設定")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView(notes: notes) }
            .refreshable { store.reload() }
            .onAppear { store.reload() }
            .sheet(item: $shareItem) { ActivityView(items: [$0.url]) }
            .alert("錯誤", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
                Button("好") {}
            } message: { Text(store.errorMessage ?? "") }
        }
    }

    private func row(_ m: RecordingMeta) -> some View {
        HStack(spacing: 12) {
            Button {
                store.togglePlay(m)
            } label: {
                Image(systemName: store.playingID == m.id ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title)
            }
            .buttonStyle(.borderless)
            .disabled(store.busyID == m.id)

            VStack(alignment: .leading, spacing: 3) {
                Text(notes.summaries[m.id]?.content.title ?? m.startDate.formatted(date: .abbreviated, time: .shortened))
                    .font(.headline).lineLimit(1)
                if notes.summaries[m.id] != nil {
                    Text(m.startDate.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
                Text("第 \(m.session) 段・\(duration(m.duration))・\(ByteCountFormatter.string(fromByteCount: Int64(m.size), countStyle: .file))")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if m.syncedFromDevice == true { Label("已從裝置同步", systemImage: "checkmark.seal.fill").foregroundStyle(.green) }
                    if !m.markers.isEmpty { Label("\(m.markers.count)", systemImage: "flag.fill") }
                    if m.lostFrames > 0 { Label("缺 \(m.lostFrames) frame", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    if !m.complete { Text("未完整").foregroundStyle(.orange) }
                    if case .transcribing = notes.jobs[m.id] {
                        Label("轉文字中", systemImage: "text.bubble").foregroundStyle(.secondary)
                    } else if notes.summaries[m.id] != nil {
                        Label("摘要", systemImage: "list.bullet.rectangle.fill").foregroundStyle(.blue)
                    } else if notes.transcripts[m.id] != nil {
                        Label("逐字稿", systemImage: "text.bubble.fill").foregroundStyle(.blue)
                    }
                }
                .font(.caption)
                if !m.markers.isEmpty {
                    Text("標記：" + m.markers.map { duration(Double($0) * Double(ProtocolV2.frameMs) / 1000) }.joined(separator: "、"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if store.busyID == m.id {
                ProgressView()
            } else {
                Button {
                    Task { if let url = await store.exportM4A(m) { shareItem = ShareItem(url: url) } }
                } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("分享 m4a")
            }
        }
    }

    private func duration(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct ShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}

/// 系統分享面板（匯出 m4a 後才產生檔案，所以不用 ShareLink）。
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
