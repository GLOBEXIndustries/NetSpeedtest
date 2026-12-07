import Foundation
import SwiftUI

@main
struct ScorpioApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var theme = AppTheme()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(theme)
                .tint(theme.accent)
                .onAppear {
                    FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        FlamethrowerManager.shared.processPendingShortcutCommandsIfNeeded()
                    }
                }
        }
    }
}

@MainActor
final class AppTheme: ObservableObject {
    // Text and icons use a brighter green; filled actions retain the original
    // green so their white labels remain legible.
    let accent = Color("ReadableAccent")
    let action = Color("AccentColor")
    let stopAction = Color.red
    let metric = Color.red
    let buttonText = Color.white
}
