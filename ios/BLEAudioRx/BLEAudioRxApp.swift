import SwiftUI

@main
struct BLEAudioRxApp: App {
    @StateObject private var ble = BLEManager()

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble)
        }
    }
}
