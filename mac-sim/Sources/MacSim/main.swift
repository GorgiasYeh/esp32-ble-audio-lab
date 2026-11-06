// mac-sim：在 Mac 上模擬 ESP32 BLE 音訊裝置。
// 用法：swift run MacSim [--autostart]
import Foundation

let autostart = CommandLine.arguments.contains("--autostart")
let simulator = Simulator(autostart: autostart)

signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler {
    simulator.shutdown()
    log("結束")
    exit(0)
}
sigint.resume()

log("mac-sim 啟動，Ctrl-C 結束")
dispatchMain()
