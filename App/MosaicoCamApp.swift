import SwiftUI

@main
struct MosaicoCamApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("MosaicoCam", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 1440, height: 860)
    }
}
