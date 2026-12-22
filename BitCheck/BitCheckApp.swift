import SwiftUI

@main
struct BitCheckApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 980, minHeight: 480)
        }
        // Wide enough for every default table column beside the inspector.
        .defaultSize(width: 1_240, height: 720)
    }
}
