import SwiftUI

@main
struct BLEAudioRxApp: App {
    @StateObject private var rx = RxController()

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(rx)
        }
    }
}
