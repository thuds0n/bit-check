import SwiftUI

@main
struct BitCheckApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 820, minHeight: 560)
        }
        // Wide enough for every table column beside the inspector.
        .defaultSize(width: 1_360, height: 780)
    }
}
