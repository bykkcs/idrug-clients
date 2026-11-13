import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        ConnectionManager.shared.disconnect()
        ProcessCleanupManager.cleanup()
        SystemProxyManager.shared.disableProxy()
    }
}

@main
struct iDrugApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()
    
    var body: some Scene {
        WindowGroup {
            MainWindowView(appState: appState)
                .frame(minWidth: 1024, minHeight: 700)
                .onAppear {
                    MenuBarController.shared.setup(appState: appState)
                    configureWindow()
                }
                .onOpenURL { url in
                    appState.handleDeepLink(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 800)
    }
    
    private func configureWindow() {
        DispatchQueue.main.async {
            if let window = NSApp.windows.first {
                window.isMovableByWindowBackground = true
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.minSize = NSSize(width: 1024, height: 700)
            }
        }
    }
}
