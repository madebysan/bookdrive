import SwiftUI

@main
struct ShelfIOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let screenshotMode = AppStoreScreenshotMode.current {
                AppStoreScreenshotRootView(mode: screenshotMode)
            } else {
                MainAppView()
            }
            #else
            MainAppView()
            #endif
        }
    }
}

/// The real app. Reads the shared services here rather than in `ShelfIOSApp`, so the
/// screenshot fixture, which builds its own throwaway set, never creates them.
private struct MainAppView: View {
    let persistence = PersistenceController.shared
    @ObservedObject private var auth = AppServices.shared.auth
    @ObservedObject private var appVM = AppServices.shared.appVM
    @AppStorage("appearance") private var appearance: Int = 0
    @Environment(\.scenePhase) private var scenePhase

    private var preferredColorScheme: ColorScheme? {
        switch appearance {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }

    var body: some View {
        RootView()
            .environment(\.managedObjectContext, persistence.container.viewContext)
            .environmentObject(auth)
            .environmentObject(appVM)
            .preferredColorScheme(preferredColorScheme)
            .onOpenURL { url in
                // Handle Google Sign-In OAuth redirect
                _ = auth.handleURL(url)
            }
            .onChange(of: scenePhase) { _, phase in
                // Ask iOS for an overnight run to pick up new books and unread files
                if phase == .background, appVM.state == .ready {
                    BackgroundSync.shared.scheduleCatchUp()
                }
            }
    }
}
