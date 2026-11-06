import BLEAudioKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var ble: RxController
    /// App 在前景時不讓 iPhone 自動鎖定（T1 前景測試用；不影響手機設定，App 離開前景就失效）。
    @AppStorage("keepScreenOn") private var keepScreenOn = true

    var body: some View {
        let s = ble.snapshot
        NavigationStack {
            List {
                Section("連線") {
                    Picker("裝置來源", selection: Binding(
                        get: { s.linkKind },
                        set: { ble.switchLink(to: $0) }
                    )) {
                        Text("虛擬裝置").tag(LinkKind.virtual)
                        Text("BLE").tag(LinkKind.ble)
                    }
                    .pickerStyle(.segmented)
                    row("狀態", s.connection)
                    row("裝置", s.peripheralName.isEmpty ? "—" : s.peripheralName)
                    row("MTU", s.mtu > 0 ? "\(s.mtu)" : "—")
                    row("裝置串流中", s.deviceStreaming.map { $0 ? "是" : "否" } ?? "—")
                    row("斷線次數", "\(s.disconnects)")
                }
                Section("統計") {
                    row("收到封包", "\(s.received)")
                    row("遺失（seq 缺口）", "\(s.lost)", highlight: s.lost > 0)
                    row("最大單次缺口", "\(s.maxGap)")
                    row("重複 / 亂序補到", "\(s.duplicates) / \(s.outOfOrder)")
                    row("段數（seq 歸零）", "\(s.segments)")
                    row("最後 seq", s.lastSeq.map(String.init) ?? "—")
                    row("吞吐量（1 秒）", String(format: "%.2f KB/s", s.kBps1s))
                    row("吞吐量（平均）", String(format: "%.2f KB/s", s.kBpsAvg))
                }
                Section("系統") {
                    Toggle("前景時保持螢幕常亮", isOn: $keepScreenOn)
                    row("App 狀態", s.appState)
                    row("通話", s.callState)
                    row("Log 檔", s.logFile)
                }
                Section {
                    Button("連線") { ble.connect() }
                    Button("中斷連線", role: .destructive) { ble.disconnect() }
                    Button("送出 開始 (0x01)") { ble.sendStart() }
                    Button("送出 停止 (0x02)") { ble.sendStop() }
                    Button("重設統計") { ble.resetStats() }
                    Button("開新 log 檔") { ble.newLogFile() }
                    ShareLink("分享目前 log 檔",
                              item: StatsLogger.directory.appendingPathComponent(s.logFile))
                        .disabled(s.logFile.isEmpty)
                }
            }
            .monospacedDigit()
            .navigationTitle("BLE Audio Rx")
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = keepScreenOn }
        .onChange(of: keepScreenOn) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
    }

    private func row(_ title: String, _ value: String, highlight: Bool = false) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(highlight ? .red : .secondary)
        }
    }
}
