import AVFoundation
import BLEAudioKit
import SwiftUI

enum VirtualSourceKind: String, CaseIterable, Identifiable {
    case speech, tone
    var id: String { rawValue }
    var label: String { self == .speech ? "語音範例" : "合成訊號" }
}

/// 虛擬電子紙的顯示模擬（F9）：畫面模型到了之後，局刷 0.3 s / 全刷 2 s 才換上新畫面；
/// 局刷留殘影，全刷先黑後白清掉殘影。LED 不受刷新影響、立即反應（device-ux.md）。
@MainActor
final class VirtualPanelModel: ObservableObject {
    @Published private(set) var shown: DeviceUI?
    @Published private(set) var ghost: DeviceUI?
    @Published private(set) var refreshing: EPaperRefresh?
    @Published private(set) var flashBlack = false
    @Published private(set) var led: DeviceUI.LED = .off
    @Published private(set) var refreshCount = (partial: 0, full: 0)
    @Published var outOfRange = false { didSet { onOutOfRange?(outOfRange) } }
    @Published var sourceKind = VirtualSourceKind.speech { didSet { if oldValue != sourceKind { onSource?(sourceKind) } } }

    var onPower: ((Bool) -> Void)?
    var onTouch: ((VirtualDevice.TouchZone) -> Void)?
    var onOutOfRange: ((Bool) -> Void)?
    var onSource: ((VirtualSourceKind) -> Void)?

    private var pending: (DeviceUI, EPaperRefresh)?
    private var busy = false
    private var flashKind: DeviceUI.Flash?
    private var flashStart = Date.distantPast

    func receive(_ ui: DeviceUI, _ refresh: EPaperRefresh) {
        led = ui.led
        // 刷新中又來新畫面：只保留最新的（真的驅動也是畫完這張再畫下一張）。
        if let p = pending, p.1 == .full { pending = (ui, .full) } else { pending = (ui, refresh) }
        if !busy { runNext() }
    }

    func flash(_ f: DeviceUI.Flash) {
        flashKind = f
        flashStart = Date()
    }

    private func runNext() {
        guard let (ui, refresh) = pending else { busy = false; return }
        pending = nil
        busy = true
        refreshing = refresh
        Task {
            if refresh == .full {
                flashBlack = true
                try? await Task.sleep(for: .seconds(refresh.duration / 2))
                flashBlack = false
                try? await Task.sleep(for: .seconds(refresh.duration / 2))
                ghost = nil
                shown = ui
                refreshCount.full += 1
            } else {
                try? await Task.sleep(for: .seconds(refresh.duration))
                ghost = shown
                shown = ui
                refreshCount.partial += 1
            }
            refreshing = nil
            runNext()
        }
    }

    /// LED 此刻是否亮（TimelineView 每 50 ms 問一次）。
    func ledLit(at t: Date) -> Bool {
        let base: Bool = switch led {
        case .off: false
        case .on: true
        case .slowBlink: Int(t.timeIntervalSince1970) % 2 == 0
        case .syncPulse: t.timeIntervalSince1970.truncatingRemainder(dividingBy: 3) < 0.1 // 每 3 秒亮 0.1 秒
        }
        let dt = t.timeIntervalSince(flashStart)
        switch flashKind {
        case .ack where dt < 0.6: return Int(dt / 0.1) % 2 == 0 // 快閃 3 下
        case .marker where dt < 0.1: return !base
        default: return base
        }
    }
}

// MARK: - 面板

struct VirtualDevicePanel: View {
    @ObservedObject var model: VirtualPanelModel
    @State private var pressed = false

    var body: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center, spacing: 18) {
                EPaperView(shown: model.shown, ghost: model.ghost, flashBlack: model.flashBlack)
                    .frame(width: 200, height: 200)
                    .scaleEffect(1.1)
                    .frame(width: 220, height: 220)
                    .contentShape(Rectangle())
                    // 觸控分三區（x 三等分，與韌體 FT6336 相同）：播放器的上一段 / 暫停 / 下一段。
                    .onTapGesture(coordinateSpace: .local) { p in
                        model.onTouch?(p.x < 220 / 3 ? .left : p.x >= 220 * 2 / 3 ? .right : .center)
                    }
                    .accessibilityLabel("電子紙觸控區")
                VStack(spacing: 18) {
                    TimelineView(.periodic(from: .now, by: 0.05)) { ctx in
                        Circle()
                            .fill(model.ledLit(at: ctx.date) ? Color.green : Color.gray.opacity(0.25))
                            .frame(width: 16, height: 16)
                            .shadow(color: model.ledLit(at: ctx.date) ? .green : .clear, radius: 6)
                    }
                    Text("LED").font(.caption2).foregroundStyle(.secondary)
                    powerButton
                }
            }
            HStack {
                Text(model.refreshing.map { $0 == .full ? "全刷中…" : "局刷中…" } ?? " ")
                Spacer()
                Text("局刷 \(model.refreshCount.partial)・全刷 \(model.refreshCount.full)")
            }
            .font(.caption).foregroundStyle(.secondary)
            Text("PWR：短按開始・長按 1.5 秒停止／關機・播放中退出\n觸控：錄音中加標記・待機看資訊頁・資訊頁再點播放")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Picker("音訊來源", selection: $model.sourceKind) {
                ForEach(VirtualSourceKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("模擬超出藍牙範圍", isOn: $model.outOfRange)
        }
        .padding(.vertical, 6)
    }

    private var powerButton: some View {
        Text("PWR")
            .font(.caption.bold())
            .frame(width: 54, height: 54)
            .background(Circle().fill(pressed ? Color.gray.opacity(0.5) : Color.gray.opacity(0.2)))
            .overlay(Circle().stroke(Color.gray, lineWidth: 1))
            // 按下 / 放開分開送給裝置，短按 / 長按由裝置判斷（與韌體相同）。
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    model.onPower?(true)
                }
                .onEnded { _ in
                    pressed = false
                    model.onPower?(false)
                })
            .accessibilityLabel("PWR 鍵")
    }
}

// MARK: - 電子紙畫面（200×200 黑白）

struct EPaperView: View {
    let shown: DeviceUI?
    let ghost: DeviceUI?
    let flashBlack: Bool

    private let paper = Color(red: 0.96, green: 0.96, blue: 0.94)
    private let ink = Color(red: 0.07, green: 0.07, blue: 0.07)

    var body: some View {
        ZStack {
            paper
            if let ghost { EPaperContent(ui: ghost, ink: ink).opacity(0.1) }
            if let shown { EPaperContent(ui: shown, ink: ink).background(paper.opacity(0.85)) }
            if flashBlack { ink }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.17)))
    }
}

private struct EPaperContent: View {
    let ui: DeviceUI
    let ink: Color

    var body: some View {
        VStack(spacing: 0) {
            if case .off = ui.screen {} else { statusBar; Rectangle().fill(ink).frame(height: 2) }
            Spacer(minLength: 0)
            main
            Spacer(minLength: 0)
            if let hint {
                Rectangle().fill(ink).frame(height: 2)
                Text(hint).font(.system(size: 12)).padding(.vertical, 5)
            }
        }
        .foregroundStyle(ink)
        .frame(width: 200, height: 200)
    }

    private var statusBar: some View {
        HStack {
            Text(ui.connected ? "BLE ✓" : "BLE ✕")
            Spacer()
            Text(ui.clock.map { $0.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) } ?? "--:--")
            Spacer()
            Text("\(ui.battery)%")
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8).padding(.vertical, 5)
    }

    @ViewBuilder private var main: some View {
        switch ui.screen {
        case let .idle(unsynced):
            VStack(spacing: 6) {
                Text("待機").font(.system(size: 40, weight: .medium))
                Text(unsynced > 0 ? "\(unsynced) 段未同步" : "按 PWR 開始錄音").font(.system(size: 14))
            }
        case let .info(battery, free, fw, name, _):
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.system(size: 16, weight: .medium))
                Text("電量 \(battery)%")
                Text("可錄 \(free / 60) 小時 \(free % 60) 分")
                Text(fw).font(.system(size: 12))
            }
            .font(.system(size: 14))
        case let .playing(_, index, total, paused):
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                VStack(spacing: 6) {
                    Text(paused ? "暫停中" : "▶ 播放中").font(.system(size: 26, weight: .medium))
                    Text("第 \(index) / \(total) 段").font(.system(size: 22))
                }
                Spacer(minLength: 0)
                Rectangle().fill(ink).frame(height: 2)
                // 下方三顆大按鈕，對應觸控的左中右三區
                HStack(spacing: 0) {
                    Image(systemName: "backward.fill").frame(maxWidth: .infinity)
                    Rectangle().fill(ink).frame(width: 2)
                    Image(systemName: paused ? "play.fill" : "pause.fill").frame(maxWidth: .infinity)
                    Rectangle().fill(ink).frame(width: 2)
                    Image(systemName: "forward.fill").frame(maxWidth: .infinity)
                }
                .font(.system(size: 26))
                .frame(height: 56)
            }
        case let .recording(minutes, markers, offline):
            VStack(spacing: 4) {
                Text("● REC").font(.system(size: 24, weight: .medium))
                Text("\(minutes) 分").font(.system(size: 44, weight: .medium))
                Text(markers > 0 ? "標記 \(markers)" : " ").font(.system(size: 13))
                if offline { Text("離線・存在本機").font(.system(size: 13)) }
            }
        case let .syncing(percent, unsynced):
            VStack(spacing: 8) {
                Text("同步中").font(.system(size: 32, weight: .medium))
                ZStack(alignment: .leading) {
                    Rectangle().stroke(ink, lineWidth: 2)
                    Rectangle().fill(ink).frame(width: 150 * CGFloat(percent) / 100)
                }
                .frame(width: 150, height: 14)
                Text("\(percent)%・剩 \(unsynced) 段").font(.system(size: 14))
            }
        case let .off(unsynced, last, battery):
            VStack(spacing: 6) {
                Text("已關機").font(.system(size: 30, weight: .medium))
                if unsynced > 0 { Text("\(unsynced) 段未同步").font(.system(size: 14)) }
                if let last { Text("最後錄音 \(last.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()))").font(.system(size: 12)) }
                Text("電量 \(battery)%").font(.system(size: 12))
            }
        }
    }

    private var hint: String? {
        switch ui.screen {
        case .idle: "短按 PWR 開始"
        case let .info(_, _, _, _, canPlay): canPlay ? "觸控播放錄音" : "10 秒後返回"
        case .playing: nil
        case .recording: "長按 PWR 停止"
        case .syncing: "可照常按 PWR 錄音"
        case .off: nil
        }
    }
}

// MARK: - 虛擬喇叭（ADR 0010 本機試聽）

/// 虛擬裝置的喇叭：收到 `.start` 就把 Opus frame 解碼成 PCM 播出（韌體是 audio task 解碼後寫到 ES8311）。
/// 只有「自己播完」才回報 `onFinished(token)`；被 stop / 換段停掉的不回報。
@MainActor
final class VirtualSpeaker: NSObject, AVAudioPlayerDelegate {
    var onFinished: ((Int) -> Void)?
    private var player: AVAudioPlayer?
    private var token = 0

    func handle(_ cmd: VirtualDevice.Playback) {
        switch cmd {
        case let .start(token, session, frames):
            stop()
            self.token = token
            Task.detached(priority: .userInitiated) {
                let pcm = (try? OpusDecoder())?.decodeAll(frames) ?? []
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("virtual-speaker-\(session).wav")
                try? AudioExport.writeWAV(pcm, to: url)
                await MainActor.run {
                    guard self.token == token, let p = try? AVAudioPlayer(contentsOf: url) else { return }
                    p.delegate = self
                    p.play()
                    self.player = p
                }
            }
        case let .pause(paused):
            if paused { player?.pause() } else { player?.play() }
        case .stop:
            stop()
        }
    }

    private func stop() {
        token += 1 // 還在解碼的那段作廢
        player?.stop()
        player = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard p === self.player else { return }
            self.player = nil
            self.onFinished?(self.token)
        }
    }
}
