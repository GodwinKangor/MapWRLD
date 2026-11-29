import SwiftUI

@main
struct MapWRLDCaptureApp: App {
    @StateObject private var store: CaptureStore
    @StateObject private var queue: UploadQueue
    @Environment(\.scenePhase) private var phase

    init() {
        let store = CaptureStore()
        _store = StateObject(wrappedValue: store)
        _queue = StateObject(wrappedValue: UploadQueue(store: store))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(queue)
                .onAppear { queue.kick() }
        }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { queue.kick() }   // resume interrupted uploads after relaunch/foreground
        }
    }
}
