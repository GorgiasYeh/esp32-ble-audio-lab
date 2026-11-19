import BLEAudioKit
import NotesKit
import SwiftUI

/// 一段錄音的詳細頁：播放、摘要、逐字稿（點一句從那裡播）、標記（ADR 0016）。
struct RecordingDetailView: View {
    @ObservedObject var store: RecordingStore
    @ObservedObject var notes: NotesStore
    let id: String
    @State private var shareItem: ShareItem?
    @State private var showSettings = false

    /// 每次都從清單拿最新的（同步回來後 frames、markers 會變）。
    private var meta: RecordingMeta? { store.items.first { $0.id == id } }

    var body: some View {
        Group {
            if let m = meta { content(m) } else { ContentUnavailableView("錄音已刪除", systemImage: "trash") }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $shareItem) { ActivityView(items: [$0.url]) }
        .sheet(isPresented: $showSettings) { SettingsView(notes: notes) }
        .alert("錯誤", isPresented: Binding(get: { notes.errorMessage != nil }, set: { if !$0 { notes.errorMessage = nil } })) {
            Button("好") {}
        } message: { Text(notes.errorMessage ?? "") }
    }

    private func content(_ m: RecordingMeta) -> some View {
        List {
            Section {
                HStack {
                    Button {
                        store.togglePlay(m)
                    } label: {
                        Label(store.playingID == m.id ? "停止" : "播放",
                              systemImage: store.playingID == m.id ? "stop.circle.fill" : "play.circle.fill")
                    }
                    .disabled(store.busyID == m.id)
                    Spacer()
                    Text(Transcript.timestamp(m.duration)).foregroundStyle(.secondary).monospacedDigit()
                }
            } header: {
                Text(m.startDate.formatted(date: .abbreviated, time: .shortened))
            }
            summarySection(m)
            draftSection(m)
            transcriptSection(m)
        }
        .navigationTitle(notes.summaries[m.id]?.content.title ?? notes.drafts[m.id]?.content.title ?? "第 \(m.session) 段")
        .toolbar { ToolbarItem(placement: .primaryAction) { shareMenu(m) } }
        .onAppear { notes.load(m) }
        .onChange(of: m.frames) { notes.load(m) }
    }

    // MARK: 摘要

    @ViewBuilder
    private func summarySection(_ m: RecordingMeta) -> some View {
        Section {
            if notes.jobs[m.id] == .summarizing {
                HStack { ProgressView(); Text("Claude 整理中…").foregroundStyle(.secondary) }
            } else if let s = notes.summaries[m.id] {
                summaryContent(s)
                if notes.isSummaryStale(m) {
                    Label("逐字稿更新過，摘要可能過期", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                }
                Button("重新產生摘要") { notes.summarize(m) }.disabled(notes.transcripts[m.id] == nil)
            } else if !notes.hasAPIKey {
                Button("設定 Claude API key 才能產生摘要") { showSettings = true }
            } else {
                Button("產生摘要") { notes.summarize(m) }
                    .disabled(notes.transcripts[m.id] == nil || notes.jobs[m.id] != nil)
            }
        } header: {
            Text("摘要（Claude）")
        } footer: {
            if let s = notes.summaries[m.id] {
                Text("\(s.model)・輸入 \(s.inputTokens) / 輸出 \(s.outputTokens) tokens・\(s.createdAt.formatted(date: .omitted, time: .shortened))")
            } else if notes.transcripts[m.id] == nil {
                Text("要先有逐字稿。")
            } else {
                Text("會把逐字稿送到 Claude（約 US$0.01／3 分鐘）。")
            }
        }
    }

    /// 摘要內容：Claude 摘要與草稿共用（草稿的決議／待辦永遠是空的，不會顯示）。
    @ViewBuilder
    private func summaryContent(_ s: Summary) -> some View {
        Text(s.content.overview)
        ForEach(Array(s.content.sections.enumerated()), id: \.offset) { _, sec in
            VStack(alignment: .leading, spacing: 4) {
                Text(sec.heading).font(.headline)
                ForEach(sec.points, id: \.self) { Text("・\($0)").font(.subheadline) }
            }
        }
        if !s.content.decisions.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("決議").font(.headline)
                ForEach(s.content.decisions, id: \.self) { Label($0, systemImage: "checkmark.seal").font(.subheadline) }
            }
        }
        if !s.content.todos.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("待辦").font(.headline)
                ForEach(s.content.todos, id: \.self) { Label($0, systemImage: "circle").font(.subheadline) }
            }
        }
    }

    // MARK: 草稿（ADR 0018）

    @ViewBuilder
    private func draftSection(_ m: RecordingMeta) -> some View {
        Section {
            if let p = notes.draftJobs[m.id] {
                if p.total > 0 {
                    ProgressView("手機上整理中…（第 \(p.step)／\(p.total) 步）", value: Double(p.step - 1), total: Double(p.total))
                } else {
                    HStack { ProgressView(); Text("排隊中…").foregroundStyle(.secondary) }
                }
            } else if let d = notes.drafts[m.id] {
                summaryContent(d)
                if notes.isDraftStale(m) {
                    Label("逐字稿更新過，草稿可能過期", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                }
                Button("重新產生草稿") { notes.draft(m) }
                    .disabled(notes.transcripts[m.id] == nil || notes.draftUnavailableReason != nil)
            } else if let why = notes.draftUnavailableReason {
                Label(why, systemImage: "iphone.slash").foregroundStyle(.secondary)
            } else {
                Button("產生草稿") { notes.draft(m) }.disabled(notes.transcripts[m.id] == nil)
            }
            if let e = notes.draftErrors[m.id], notes.draftJobs[m.id] == nil {
                Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
            }
        } header: {
            Text("草稿（手機上・免費）")
        } footer: {
            if let d = notes.drafts[m.id] {
                Text("Apple 裝置上模型・\(d.createdAt.formatted(date: .omitted, time: .shortened))・小模型可能把例子歸錯，重要內容請對照逐字稿或 Claude 摘要。")
            } else {
                Text("用 Apple Intelligence 在這台手機上整理：不用網路、不花錢，逐字稿不離開手機。只整理重點，不產生決議與待辦。")
            }
        }
    }

    // MARK: 逐字稿

    @ViewBuilder
    private func transcriptSection(_ m: RecordingMeta) -> some View {
        Section {
            if case .transcribing(let p) = notes.jobs[m.id] {
                ProgressView("轉文字中…", value: p)
            } else if let t = notes.transcripts[m.id] {
                if notes.isStale(m) {
                    Button("錄音更新過，重新轉文字") { notes.transcribe(m) }.foregroundStyle(.orange)
                }
                if t.segments.isEmpty {
                    Text("沒有辨識到說話的內容。").foregroundStyle(.secondary)
                }
                ForEach(Array(t.lines(markerFrames: m.markers).enumerated()), id: \.offset) { _, line in
                    lineRow(line, m)
                }
            } else {
                Button("轉文字") { notes.transcribe(m) }
            }
        } header: {
            Text("逐字稿")
        } footer: {
            if let t = notes.transcripts[m.id] {
                Text("\(t.locale)・裝置上辨識・點一句從那裡播放")
            }
        }
    }

    @ViewBuilder
    private func lineRow(_ line: Transcript.Line, _ m: RecordingMeta) -> some View {
        switch line {
        case .segment(let s):
            Button {
                store.play(m, from: s.start)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(Transcript.timestamp(s.start)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Text(s.text).foregroundStyle(.primary).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            // List 會把按鈕文字染成藍色；逐字稿要像內文，用 plain 樣式。
            .buttonStyle(.plain)
        case .marker(let i, let t):
            Label("標記 \(i)・\(Transcript.timestamp(t))", systemImage: "flag.fill")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    // MARK: 分享

    private func shareMenu(_ m: RecordingMeta) -> some View {
        Menu {
            Button("音檔（m4a）", systemImage: "waveform") {
                Task { if let url = await store.exportM4A(m) { shareItem = ShareItem(url: url) } }
            }
            if let t = notes.transcripts[m.id] {
                Button("逐字稿（文字）", systemImage: "text.alignleft") {
                    share(t.plainText(markerFrames: m.markers), name: "逐字稿-S\(m.session).txt")
                }
            }
            if let s = notes.summaries[m.id] {
                Button("摘要（Markdown）", systemImage: "list.bullet.rectangle") {
                    share(s.markdown, name: "摘要-S\(m.session).md")
                }
            }
            if let d = notes.drafts[m.id] {
                Button("草稿（Markdown）", systemImage: "sparkles") {
                    share(d.markdown, name: "草稿-S\(m.session).md")
                }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .accessibilityLabel("分享")
    }

    private func share(_ text: String, name: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            shareItem = ShareItem(url: url)
        } catch {
            notes.errorMessage = "分享失敗：\(error.localizedDescription)"
        }
    }
}
