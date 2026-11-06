import BLEAudioKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var rx: RxController

    var body: some View {
        TabView {
            DeviceTab(panel: rx.panel)
                .tabItem { Label("裝置", systemImage: "dot.radiowaves.left.and.right") }
            RecordingsView(store: rx.store)
                .tabItem { Label("錄音", systemImage: "waveform") }
            DiagnosticsTab()
                .tabItem { Label("診斷", systemImage: "chart.bar") }
        }
    }
}

// MARK: - 裝置

private struct DeviceTab: View {
    @EnvironmentObject var rx: RxController
    @ObservedObject var panel: VirtualPanelModel

    var body: some View {
        let s = rx.snapshot
        NavigationStack {
            List {
                Section("連線") {
                    Picker("裝置來源", selection: Binding(get: { s.linkKind }, set: { rx.switchLink(to: $0) })) {
                        Text("虛擬裝置").tag(LinkKind.virtual)
                        Text("BLE").tag(LinkKind.ble)
                    }
                    .pickerStyle(.segmented)
                    Row("狀態", s.connection)
                    Row("裝置", s.peripheralName.isEmpty ? "—" : s.peripheralName)
                    if let i = s.deviceInfo { Row("韌體／協定", "\(i.firmware)・v\(i.protoMajor).\(i.protoMinor)") }
                    HStack {
                        Button("連線") { rx.connect() }.buttonStyle(.borderless)
                        Spacer()
                        Button("中斷連線", role: .destructive) { rx.disconnect() }.buttonStyle(.borderless)
                    }
                }

                if s.linkKind == .virtual {
                    Section("虛擬裝置（裝置本身的操作）") { VirtualDevicePanel(model: panel) }
                }

                Section("裝置狀態（以裝置為準）") {
                    if let d = s.device {
                        Row("狀態", d.state == .recording ? "● 錄音中（第 \(d.session) 段）" : "待機",
                            highlight: d.state == .recording)
                        if d.state == .recording {
                            Row("時長", Self.duration(frames: d.frames))
                            Row("標記", "\(d.markers)")
                        }
                        Row("最近變化來源", RxController.label(d.source))
                        Row("電量", "\(d.batteryPercent)%\(d.charging ? "（充電中）" : "")")
                        Row("剩餘可錄", "\(d.freeMinutes / 60) 小時 \(d.freeMinutes % 60) 分")
                        Row("未同步檔案", "\(d.unsyncedFiles)")
                        Row("已對時", d.timeValid ? "是" : "否")
                    } else {
                        Text("尚未收到裝置狀態").foregroundStyle(.secondary)
                    }
                }

                Section("從 App 操作") {
                    let recording = s.device?.state == .recording
                    Button("開始錄音") { rx.startRecording() }.disabled(!s.linkReady || recording)
                    Button("加標記") { rx.addMarker() }.disabled(!s.linkReady || !recording)
                    Button("停止錄音", role: .destructive) { rx.stopRecording() }.disabled(!s.linkReady || !recording)
                    if let e = s.lastError { Text(e).foregroundStyle(.red).font(.callout) }
                    if let w = s.lastWarning { Text(w).foregroundStyle(.orange).font(.callout) }
                }

                if let f = s.liveFile {
                    Section("本次接收（即時串流存檔）") {
                        Row("檔案", f.fileName)
                        Row("已寫入", Self.duration(frames: f.frames))
                        Row("遺失 frame", "\(f.lostFrames)", highlight: f.lostFrames > 0)
                        Row("標記", "\(f.markers.count)")
                        if f.joinedLate { Text("中途才連上：開頭只在裝置上，停止後會從裝置讀完整檔補齊").font(.caption).foregroundStyle(.secondary) }
                    }
                }

                Section("同步（裝置上的檔案 → App）") {
                    Row("進度", s.syncPhase + (s.syncFiles.isEmpty ? "" : "（\(s.syncFiles)）"))
                    if let f = s.syncFraction, s.syncPhase != "閒置" { ProgressView(value: f) }
                    Row("已同步", "\(s.syncCompleted) 段")
                    Row("續傳 / CRC 不符", "\(s.syncResumed) / \(s.syncCRCFailures)", highlight: s.syncCRCFailures > 0)
                    if let l = s.syncLast { Text(l).font(.caption).foregroundStyle(.secondary) }
                    Button("立即同步") { rx.syncNow() }.disabled(!s.linkReady)
                    Text("連上時自動同步；錄音中也可以，即時串流優先。驗過 CRC 並存好後才刪除裝置上的檔案。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .navigationTitle("BLE Audio Rx")
        }
    }

    static func duration(frames: UInt32) -> String {
        let s = Int(frames) * ProtocolV2.frameMs / 1000
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - 診斷

private struct DiagnosticsTab: View {
    @EnvironmentObject var rx: RxController
    /// App 在前景時不讓 iPhone 自動鎖定（T1 前景測試用；App 離開前景就失效）。
    @AppStorage("keepScreenOn") private var keepScreenOn = true

    var body: some View {
        let s = rx.snapshot
        NavigationStack {
            List {
                Section("連線") {
                    Row("狀態", s.connection)
                    Row("MTU", s.mtu > 0 ? "\(s.mtu)" : "—")
                    Row("斷線次數", "\(s.disconnects)")
                }
                Section("串流統計（以 frame 計）") {
                    Row("收到封包", "\(s.received)")
                    Row("收到 frame", "\(s.receivedFrames)")
                    Row("遺失（seq 缺口）", "\(s.lost)", highlight: s.lost > 0)
                    Row("最大單次缺口", "\(s.maxGap)")
                    Row("重複 / 亂序補到", "\(s.duplicates) / \(s.outOfOrder)")
                    Row("段數", "\(s.segments)")
                    Row("最後 seq", s.lastSeq.map(String.init) ?? "—")
                    Row("吞吐量（1 秒）", String(format: "%.2f KB/s", s.kBps1s))
                    Row("吞吐量（平均）", String(format: "%.2f KB/s", s.kBpsAvg))
                }
                Section("系統") {
                    Toggle("前景時保持螢幕常亮", isOn: $keepScreenOn)
                    Row("App 狀態", s.appState)
                    Row("通話", s.callState)
                    Row("Log 檔", s.logFile)
                }
                Section {
                    Button("重設統計") { rx.resetStats() }
                    Button("開新 log 檔") { rx.newLogFile() }
                    ShareLink("分享目前 log 檔", item: StatsLogger.directory.appendingPathComponent(s.logFile))
                        .disabled(s.logFile.isEmpty)
                }
            }
            .monospacedDigit()
            .navigationTitle("診斷")
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = keepScreenOn }
        .onChange(of: keepScreenOn) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
    }
}

struct Row: View {
    let title: String
    let value: String
    var highlight = false

    init(_ title: String, _ value: String, highlight: Bool = false) {
        self.title = title
        self.value = value
        self.highlight = highlight
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(highlight ? .red : .secondary).multilineTextAlignment(.trailing)
        }
    }
}
