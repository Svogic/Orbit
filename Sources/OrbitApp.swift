import SwiftUI

@main
struct OrbitApp: App {
    init() {
        DebugLog.installCrashHandler()
        DebugLog.log("Orbit launch")
    }

    var body: some Scene {
        WindowGroup {
            Sphere360ToolView()
                .toolAccent(CU.Palette.sphere)
                .preferredColorScheme(.dark)
        }
    }
}
