import BLEAudioKit
import NotesKit
import SwiftUI
import Translation

/// 一段錄音的詳細頁：播放、摘要、逐字稿（點一句從那裡播）、標記（ADR 0016）。
struct RecordingDetailView: View {
    @ObservedObject var store: RecordingStore
    @ObservedObject var notes: NotesStore
    let id: String
    @State private var shareItem: ShareItem?
    @State private var showSettings = false
    /// 翻譯：設定好 configuration，`.translationTask` 就會給一個 session（第一次會跳模型下載提示）。
    @State private var translateConfig: TranslationSession.Configuration?
    /// 顯示譯文（摘要、草稿、逐字稿一起切換）。
    @State private var showTranslated = false
    /// 長按逐字稿「翻譯這句」：用系統翻譯面板，可選任何語言，不存檔。
    @State private var lineToTranslate: String?

    /// 每次都從清單拿最新的（同步回來後 frames、markers 會變）。
    private var meta: RecordingMeta? { store.items.first { $0.id == id } }

    var body: some View {
        Group {
            if let m = meta { content(m) } else { ContentUnavailableView("錄音已刪除", systemImage: "trash") }
        }
        .navigationBarTitleDisplayMode(.inline)
        .translationPresentation(isPresented: Binding(get: { lineToTranslate != nil },
                                                      set: { if !$0 { lineToTranslate = nil } }),
                                 text: lineToTranslate ?? "")
        .translationTask(translateConfig) { session in
            guard let m = meta else { return }
            await notes.translate(m, using: session)
            if notes.translations[m.id] != nil { showTranslated = true }
        }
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
            if let tr = notes.translations[m.id] {
                Section {
                    Picker("顯示", selection: $showTranslated) {
                        Text("原文").tag(false)
                        Text("譯文（\(TranslatedNotes.displayName(tr.target))）").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
            }
            summarySection(m)
            draftSection(m)
            translationSection(m)
            transcriptSection(m)
        }
        .navigationTitle(title(m))
        .toolbar { ToolbarItem(placement: .primaryAction) { shareMenu(m) } }
        .onAppear { notes.load(m) }
        .task(id: notes.transcripts[m.id]?.locale) {
            if let source = notes.transcripts[m.id]?.locale { await notes.refreshLanguageStatus(source: source) }
        }
        .onChange(of: m.frames) { notes.load(m) }
    }

    // MARK: 摘要

    @ViewBuilder
    private func summarySection(_ m: RecordingMeta) -> some View {
        Section {
            if notes.jobs[m.id] == .summarizing {
                HStack { ProgressView(); Text("Claude 整理中…").foregroundStyle(.secondary) }
            } else if let s = notes.summaries[m.id] {
                summaryContent(shown(s.content, \.summary, m))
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
    private func summaryContent(_ c: Summary.Content) -> some View {
        Text(c.overview)
        ForEach(Array(c.sections.enumerated()), id: \.offset) { _, sec in
            VStack(alignment: .leading, spacing: 4) {
                Text(sec.heading).font(.headline)
                ForEach(sec.points, id: \.self) { Text("・\($0)").font(.subheadline) }
            }
        }
        if !c.decisions.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("決議").font(.headline)
                ForEach(c.decisions, id: \.self) { Label($0, systemImage: "checkmark.seal").font(.subheadline) }
            }
        }
        if !c.todos.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("待辦").font(.headline)
                ForEach(c.todos, id: \.self) { Label($0, systemImage: "circle").font(.subheadline) }
            }
        }
    }

    // MARK: 譯文切換

    private func translationShown(_ m: RecordingMeta) -> TranslatedNotes? {
        showTranslated ? notes.translations[m.id] : nil
    }

    /// 顯示譯文時換成翻譯過的內容（沒翻到的部分用原文）。
    private func shown(_ c: Summary.Content, _ key: KeyPath<TranslatedNotes, Summary.Content?>, _ m: RecordingMeta) -> Summary.Content {
        translationShown(m)?[keyPath: key] ?? c
    }

    private func title(_ m: RecordingMeta) -> String {
        let tr = translationShown(m)
        return tr?.summary?.title ?? notes.summaries[m.id]?.content.title
            ?? tr?.draft?.title ?? notes.drafts[m.id]?.content.title ?? "第 \(m.session) 段"
    }

    // MARK: 翻譯（ADR 0019）

    @ViewBuilder
    private func translationSection(_ m: RecordingMeta) -> some View {
        let t = notes.transcripts[m.id]
        let target = t.map { notes.translationTarget(for: $0) } ?? ""
        let name = TranslatedNotes.displayName(target)
        let existing = notes.translations[m.id]
        Section {
            if let p = notes.translating[m.id] {
                ProgressView("翻成\(name)中…", value: p)
            } else {
                if let t {
                    // 在這裡選語言（ADR 0019 修訂）：選了就記住，下次預設用它。
                    Picker("翻成", selection: Binding(get: { target }, set: { notes.translationTarget = $0 })) {
                        ForEach(languageChoices(source: t.locale, current: target), id: \.self) { id in
                            Text(languageLabel(source: t.locale, target: id)).tag(id)
                        }
                    }
                    .pickerStyle(.menu)
                }
                if let existing, existing.target != target {
                    Text("目前的譯文是\(TranslatedNotes.displayName(existing.target))。")
                        .font(.caption).foregroundStyle(.secondary)
                } else if existing != nil, notes.isTranslationStale(m) {
                    Label("逐字稿、摘要或草稿改過，譯文可能過期", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.caption)
                }
                Button(existing?.target == target ? "重新翻譯" : "翻譯") { startTranslation(m) }
                    .disabled(t == nil)
            }
            if let e = notes.translationErrors[m.id], notes.translating[m.id] == nil {
                Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
            }
        } header: {
            Text("翻譯（手機上・免費）")
        } footer: {
            if notes.transcripts[m.id] == nil {
                Text("要先有逐字稿。")
            } else {
                Text("用 Apple 翻譯在手機上翻逐字稿、摘要與草稿：不用網路、不花錢。「↓」的語言第一次會請你下載模型。口語、專有名詞和辨識錯字會照翻，摘要的譯文最可靠。長按逐字稿任一句可以只翻那句。")
            }
        }
    }

    /// 選單語言：目前的選擇一定在裡面；不支援的不列。
    private func languageChoices(source: String, current: String) -> [String] {
        var ids = TranslatedNotes.choices(source: source).filter { notes.languageStatus(source: source, target: $0) != .unsupported }
        if !ids.contains(current), !TranslatedNotes.sameLanguage(current, source) { ids.insert(current, at: 0) }
        return ids
    }

    private func languageLabel(source: String, target: String) -> String {
        let name = TranslatedNotes.displayName(target)
        switch notes.languageStatus(source: source, target: target) {
        case .installed: return "\(name)　✓ 已下載"
        case .needsDownload: return "\(name)　↓ 需下載"
        default: return name
        }
    }

    private func startTranslation(_ m: RecordingMeta) {
        guard let t = notes.transcripts[m.id] else { return }
        let cfg = TranslationSession.Configuration(source: Locale.Language(identifier: t.locale),
                                                   target: Locale.Language(identifier: notes.translationTarget(for: t)))
        // 同一組語言再翻一次：invalidate 讓 .translationTask 重跑。
        if translateConfig?.source == cfg.source, translateConfig?.target == cfg.target {
            translateConfig?.invalidate()
        } else {
            translateConfig = cfg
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
                summaryContent(shown(d.content, \.draft, m))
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
                let translated = translatedLines(t, m)
                ForEach(Array(t.lines(markerFrames: m.markers).enumerated()), id: \.offset) { _, line in
                    lineRow(line, m, translated: translated)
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

    /// 顯示譯文時：每句開始時間 → 譯文。
    private func translatedLines(_ t: Transcript, _ m: RecordingMeta) -> [Double: String] {
        guard let tr = translationShown(m), tr.segments.count == t.segments.count else { return [:] }
        return Dictionary(zip(t.segments.map(\.start), tr.segments), uniquingKeysWith: { a, _ in a })
    }

    @ViewBuilder
    private func lineRow(_ line: Transcript.Line, _ m: RecordingMeta, translated: [Double: String]) -> some View {
        switch line {
        case .segment(let s):
            Button {
                store.play(m, from: s.start)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(Transcript.timestamp(s.start)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Text(translated[s.start] ?? s.text).foregroundStyle(.primary).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            // List 會把按鈕文字染成藍色；逐字稿要像內文，用 plain 樣式。
            .buttonStyle(.plain)
            .contextMenu {
                let text = translated[s.start] ?? s.text
                Button("翻譯這句", systemImage: "character.bubble") { lineToTranslate = text }
                Button("從這裡播放", systemImage: "play") { store.play(m, from: s.start) }
                Button("拷貝", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
            }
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
            if let tr = notes.translations[m.id], let t = notes.transcripts[m.id] {
                Button("譯文（Markdown）", systemImage: "character.bubble") {
                    share(tr.markdown(transcript: t), name: "譯文-\(tr.target)-S\(m.session).md")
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
