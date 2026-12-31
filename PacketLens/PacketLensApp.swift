import SwiftUI

@main
struct PacketLensApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var tunnel = TunnelController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(tunnel)
                .preferredColorScheme(.dark)
        }
    }
}
