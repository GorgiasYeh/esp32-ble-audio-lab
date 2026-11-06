import SwiftUI

@main
struct BLEAudioRxApp: App {
    @StateObject private var ble = RxController()

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble)
        }
    }
}
