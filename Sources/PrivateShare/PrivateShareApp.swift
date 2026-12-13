import SwiftUI
import AppKit

@main
struct PrivateShareApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("PrivateShare") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
    }
}
