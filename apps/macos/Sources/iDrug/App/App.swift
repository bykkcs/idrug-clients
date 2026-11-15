import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var appState: AppState?
    
    func applicationWillTerminate(_ notification: Notification) {
        ConnectionManager.shared.stopBlockingForTermination()
    }
    
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let state = appState else { return true }
        if state.closeBehavior == "ask" {
            state.showCloseConfirmModal = true
            return false
        } else if state.closeBehavior == "tray" {
            sender.orderOut(nil)
            return false
        }
        return true
    }
    
    func windowWillMiniaturize(_ notification: Notification) {
        guard let state = appState, state.minimizeToTray,
              let window = notification.object as? NSWindow else { return }
        DispatchQueue.main.async {
            window.orderOut(nil)
        }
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
                    appDelegate.appState = appState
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
                window.delegate = appDelegate
                window.isMovableByWindowBackground = true
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.minSize = NSSize(width: 1024, height: 700)
                if appState.startMinimized {
                    if appState.minimizeToTray {
                        window.orderOut(nil)
                    } else {
                        window.miniaturize(nil)
                    }
                }
            }
        }
    }
}
