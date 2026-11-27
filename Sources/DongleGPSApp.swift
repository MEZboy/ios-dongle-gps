import SwiftUI

@main
struct DongleGPSApp: App {
    @StateObject private var manager = AccessoryGPSManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(manager)
        }
    }
}
