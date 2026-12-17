import SwiftUI

@main
struct PocketApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.pairing == nil {
                    PairView()
                } else {
                    ChatView()
                }
            }
            .environment(model)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.wake() }
            }
            .onOpenURL { model.opened($0) }
        }
    }
}
