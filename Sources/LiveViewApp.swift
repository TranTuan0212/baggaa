import SwiftUI

@main
struct LiveViewApp: App {
    @StateObject private var store = SessionStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if !store.isAuthenticated {
                    LoginView()
                } else if store.role == "publisher" {
                    PublisherView()
                } else {
                    ViewerView()
                }
            }
            .environmentObject(store)
            .preferredColorScheme(.dark)
            .task {
                await store.restoreSessionOnline()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    Task { await store.verifyOnlineOnForeground() }
                }
            }
        }
    }
}
