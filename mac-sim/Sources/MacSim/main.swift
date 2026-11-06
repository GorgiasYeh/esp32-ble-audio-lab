// mac-sim：在 Mac 上模擬 ESP32 BLE 音訊裝置。
// 用法：./run.sh [--autostart] [--wav 檔案路徑]；執行中按 p / l / t 操作裝置（h 看說明）
import Foundation

let args = CommandLine.arguments
let autostart = args.contains("--autostart")
let wav = args.firstIndex(of: "--wav").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
let simulator = Simulator(autostart: autostart, wav: wav)

signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler {
    simulator.shutdown()
    log("結束")
    exit(0)
}
sigint.resume()

// 鍵盤操作：run.sh 把終端機按鍵一個一個寫進 stdin（FIFO）。
let stdin = FileHandle.standardInput
stdin.readabilityHandler = { h in
    let data = h.availableData
    guard !data.isEmpty else { h.readabilityHandler = nil; return } // EOF：沒有接終端機
    for ch in String(decoding: data, as: UTF8.self) { simulator.handleKey(ch) }
}

log("mac-sim 啟動，Ctrl-C 結束")
Simulator.printHelp()
dispatchMain()
