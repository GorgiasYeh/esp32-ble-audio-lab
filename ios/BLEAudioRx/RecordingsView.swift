import BLEAudioKit
import NotesKit
import SwiftUI

struct RecordingsView: View {
    @ObservedObject var store: RecordingStore
    @ObservedObject var notes: NotesStore
    @State private var shareItem: ShareItem?
    @State private var showSettings = false
    @State private var selection: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // 窄螢幕（一般 iPhone、摺疊機外螢幕）自動收成堆疊導覽；
        // 寬螢幕（摺疊機展開、iPad）左邊列表、右邊詳細頁。
        NavigationSplitView {
            List(selection: $selection) {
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
            .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 480)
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
        } detail: {
            if let id = selection {
                NavigationStack { RecordingDetailView(store: store, notes: notes, id: id) }
                    .id(id)
            } else {
                ContentUnavailableView("選一段錄音", systemImage: "waveform", description: Text("左邊列表點一段錄音看逐字稿與摘要。"))
            }
        }
    }

    /// 超大字級（輔助使用字級）時改成上下排：文字佔滿寬度，按鈕放到下面一列，
    /// 避免左右兩顆按鈕把中間文字擠成一字一行。
    @ViewBuilder private func row(_ m: RecordingMeta) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                info(m)
                HStack {
                    playButton(m)
                    Spacer()
                    shareButton(m)
                }
            }
        } else {
            HStack(spacing: 12) {
                playButton(m)
                info(m)
                Spacer(minLength: 0)
                shareButton(m)
            }
        }
    }

    private func playButton(_ m: RecordingMeta) -> some View {
        Button {
            store.togglePlay(m)
        } label: {
            Image(systemName: store.playingID == m.id ? "stop.circle.fill" : "play.circle.fill")
                .font(.title)
        }
        .buttonStyle(.borderless)
        .disabled(store.busyID == m.id)
        .accessibilityLabel(store.playingID == m.id ? "停止" : "播放")
    }

    @ViewBuilder private func shareButton(_ m: RecordingMeta) -> some View {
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

    private func info(_ m: RecordingMeta) -> some View {
        let date = m.startDate.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
        return VStack(alignment: .leading, spacing: 3) {
            let title = notes.summaries[m.id]?.content.title ?? notes.drafts[m.id]?.content.title
            Text(title ?? date)
                .font(.headline).lineLimit(2)
            if title != nil {
                Text(date).font(.caption).foregroundStyle(.secondary)
            }
            Text("第 \(m.session) 段・\(duration(m.duration))・\(ByteCountFormatter.string(fromByteCount: Int64(m.size), countStyle: .file).replacingOccurrences(of: " ", with: "\u{00A0}"))")
                .font(.subheadline).foregroundStyle(.secondary)
            // 標籤用 FlowLayout：放不下就整顆換到下一行，不會把字擠成直的。
            FlowLayout(spacing: 8, lineSpacing: 4) {
                if m.syncedFromDevice == true { Label("已同步", systemImage: "checkmark.seal.fill").foregroundStyle(.green) }
                if !m.markers.isEmpty { Label("\(m.markers.count)", systemImage: "flag.fill") }
                if m.lostFrames > 0 { Label("缺 \(m.lostFrames) frame", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                if !m.complete { Text("未完整").foregroundStyle(.orange) }
                if case .transcribing = notes.jobs[m.id] {
                    Label("轉文字中", systemImage: "text.bubble").foregroundStyle(.secondary)
                } else if notes.summaries[m.id] != nil {
                    Label("摘要", systemImage: "list.bullet.rectangle.fill").foregroundStyle(.blue)
                } else if notes.draftJobs[m.id] != nil {
                    Label("整理中", systemImage: "sparkles").foregroundStyle(.secondary)
                } else if notes.drafts[m.id] != nil {
                    Label("草稿", systemImage: "sparkles").foregroundStyle(.purple)
                } else if notes.transcripts[m.id] != nil {
                    Label("逐字稿", systemImage: "text.bubble.fill").foregroundStyle(.blue)
                }
                if notes.translations[m.id] != nil {
                    Label("譯", systemImage: "character.bubble").foregroundStyle(.teal)
                }
            }
            .font(.caption)
            .labelStyle(CompactLabelStyle())
            if !m.markers.isEmpty {
                Text("標記：" + m.markers.map { duration(Double($0) * Double(ProtocolV2.frameMs) / 1000) }.joined(separator: "、"))
                    .font(.caption).foregroundStyle(.secondary)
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

/// 圖示和文字貼近一點（系統 Label 在大字級時中間空很開）。
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// 由左到右排，排不下就換行。每個子 view 用自己的理想寬度，不會被壓縮。
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.indices {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width = r.indices.isEmpty ? size.width : r.width + spacing + size.width
            r.height = max(r.height, size.height)
            r.indices.append(i)
            rows[rows.count - 1] = r
        }
        return rows.filter { !$0.indices.isEmpty }
    }
}
