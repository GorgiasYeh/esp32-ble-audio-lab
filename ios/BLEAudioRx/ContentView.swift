import BLEAudioKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var rx: RxController

    var body: some View {
        TabView {
            DeviceTab(panel: rx.panel)
                .tabItem { Label("裝置", systemImage: "dot.radiowaves.left.and.right") }
            RecordingsView(store: rx.store, notes: rx.notes)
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

                if s.linkKind == .ble {
                    PairingSection(setup: rx.setup)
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
                        Row("目前缺 frame", "\(f.lostFrames)", highlight: f.lostFrames > 0)
                        Row("補傳補回", "\(f.recoveredFrames ?? 0) frame")
                        Row("標記", "\(f.markers.count)")
                        if f.joinedLate { Text("中途才連上：開頭由補傳要回來；停止後也會從裝置讀完整檔").font(.caption).foregroundStyle(.secondary) }
                    }
                }

                Section("補傳（斷線、掉包的缺口）") {
                    Row("進行中", s.resendInFlight ?? "—")
                    Row("請求次數", "\(s.resendRequests)")
                    Row("補回 frame（本次統計）", "\(s.recoveredFrames)")
                    Text("發現 seq 缺口就向裝置要那一段（一次最多 200 個 frame），即時串流優先；錄完後仍以裝置上的完整檔為正本。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if s.faultSupported {
                    FaultSection(fault: s.fault, ready: s.linkReady) { rx.setFault($0) }
                }

                Section("同步（裝置上的檔案 → App）") {
                    Row("進度", s.syncPhase + (s.syncFiles.isEmpty ? "" : "（\(s.syncFiles)）"))
                    if let f = s.syncFraction, s.syncPhase != "閒置" { ProgressView(value: f) }
                    Row("已同步", "\(s.syncCompleted) 段")
                    Row("續傳 / 缺塊重讀 / CRC 不符", "\(s.syncResumed) / \(s.syncRereads) / \(s.syncCRCFailures)",
                        highlight: s.syncCRCFailures > 0)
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

// MARK: - 故障注入（F7）

/// 虛擬裝置的 setFault：掉包、隨機斷線、降速。設定存在裝置上（重連後仍有效）。
private struct FaultSection: View {
    let fault: VirtualDevice.Fault
    let ready: Bool
    let apply: (VirtualDevice.Fault) -> Void

    var body: some View {
        Section("故障注入（只有虛擬裝置）") {
            Picker("掉包", selection: binding(\.dropPermille)) {
                Text("無").tag(UInt16(0))
                Text("5%").tag(UInt16(50))
                Text("10%").tag(UInt16(100))
                Text("20%").tag(UInt16(200))
            }
            Picker("隨機斷線", selection: binding(\.disconnectAfterMs)) {
                Text("不斷").tag(UInt32(0))
                Text("約每 10 秒").tag(UInt32(10000))
                Text("約每 30 秒").tag(UInt32(30000))
            }
            Picker("降速", selection: binding(\.throttlePercent)) {
                Text("無").tag(UInt8(0))
                Text("50%").tag(UInt8(50))
                Text("80%").tag(UInt8(80))
            }
            if fault.isActive {
                Button("全部關閉") { apply(VirtualDevice.Fault()) }.disabled(!ready)
            }
            Text("掉包只影響 Audio 與 File（狀態與指令回應不丟）；斷線後約 0.5 秒自動重連。P4 驗收：10% 掉包 + 隨機斷線下錄完，最終檔案缺 0 frame。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(!ready)
    }

    private func binding<T>(_ key: WritableKeyPath<VirtualDevice.Fault, T>) -> Binding<T> {
        Binding(get: { fault[keyPath: key] }, set: { v in
            var f = fault
            f[keyPath: key] = v
            apply(f)
        })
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
                    Row("補傳補回", "\(s.recoveredFrames)")
                    Row("段數", "\(s.segments)")
                    Row("最後 seq", s.lastSeq.map(String.init) ?? "—")
                    Row("吞吐量（1 秒）", String(format: "%.2f KB/s", s.kBps1s))
                    Row("吞吐量（平均）", String(format: "%.2f KB/s", s.kBpsAvg))
                }
                Section("協定自我測試（F8）") {
                    Button(s.selfTestRunning ? "測試中…" : "執行自我測試（約 6 秒）") { rx.runSelfTest() }
                        .disabled(!s.linkReady || s.selfTestRunning)
                    if let sum = s.selfTestSummary {
                        let ok = s.selfTestChecks.allSatisfy { $0.outcome == .pass } && !s.selfTestChecks.isEmpty
                        Text(sum).font(.headline).foregroundStyle(ok ? .green : .red)
                    }
                    ForEach(s.selfTestChecks) { c in
                        HStack(alignment: .top) {
                            Image(systemName: c.outcome == .pass ? "checkmark.circle.fill"
                                : c.outcome == .fail ? "xmark.circle.fill" : "minus.circle")
                                .foregroundStyle(c.outcome == .pass ? .green : c.outcome == .fail ? .red : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(c.id). \(c.title)").font(.callout)
                                Text(c.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let url = s.selfTestReport { ShareLink("分享測試報告", item: url) }
                    Text("依 ble-gatt.md 逐條驗收目前連線的裝置（虛擬裝置、mac-sim 或 ESP32）。裝置要在待機；會錄約 3 秒的測試段，驗完只刪除那一段，其他檔案不動。板子到貨後先跑這個。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("配對（ADR 0012）") {
                    Row("已設定的裝置", s.setupDevice ?? "—")
                    Button("移除裝置並重新設定", role: .destructive) { rx.resetSetup() }
                        .disabled(!AccessorySetup.isAvailable)
                    Text("只清 iPhone 這邊（移除配件與綁定），再打開選擇器。裝置那邊用「連線設定 > 重置」清。")
                        .font(.caption).foregroundStyle(.secondary)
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

// MARK: - 配對（ADR 0012）

/// 裝置頁的配對區：首次設定、解除配對、兩邊不一致時的提示。
private struct PairingSection: View {
    @EnvironmentObject var rx: RxController
    @ObservedObject var setup: AccessorySetup
    @State private var confirmUnpair = false

    var body: some View {
        let s = rx.snapshot
        Section("配對") {
            if s.pairingLost {
                Label("裝置已重置或已移除這支手機", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("在裝置上：資訊頁 → 連線設定 → 配對新手機，再按下方「重新設定」。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("重新設定") { rx.resetSetup() }.disabled(!AccessorySetup.isAvailable)
            } else if s.pairingFailed {
                Label("配對沒有完成", systemImage: "lock.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
                Text("裝置可能不在可配對狀態：資訊頁 → 連線設定 → 配對新手機，再連一次。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let name = s.setupDevice {
                Row("裝置", name)
                Button("解除配對", role: .destructive) { confirmUnpair = true }
                    .disabled(s.unpairing)
                    .confirmationDialog("解除配對？", isPresented: $confirmUnpair, titleVisibility: .visible) {
                        Button("解除配對", role: .destructive) { rx.unpairDevice() }
                    } message: {
                        Text("裝置與這支 iPhone 都會刪掉配對資料；要再用需重新設定。裝置上的錄音不受影響。")
                    }
            } else if AccessorySetup.isAvailable {
                Button(setup.pickerShown ? "選擇器開啟中…" : "新增裝置") { rx.addDevice() }
                    .disabled(setup.pickerShown)
                Text("裝置要在可配對狀態（第一次開機，或資訊頁 → 連線設定 → 配對新手機）。mac-sim 也從這裡新增。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("模擬器沒有配件選擇器（也沒有藍牙），請用虛擬裝置。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if s.setupDevice == nil, s.linkReady, !RxController.accessoryOnly {
                Button("解除配對（開發模式）", role: .destructive) { rx.unpairDevice() }.disabled(s.unpairing)
            }
            if let e = setup.lastError {
                Text(e).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
