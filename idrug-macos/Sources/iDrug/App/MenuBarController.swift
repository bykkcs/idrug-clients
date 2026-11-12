import AppKit
import Combine

@MainActor
public final class MenuBarController: NSObject {
    public static let shared = MenuBarController()
    
    private var statusItem: NSStatusItem?
    private weak var appState: AppState?
    private var cancellables = Set<AnyCancellable>()
    
    public func setup(appState: AppState) {
        self.appState = appState
        
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "shield.fill", accessibilityDescription: "iDRUG")
        }
        
        updateMenu(item: item)
        self.statusItem = item
        
        ConnectionManager.shared.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard let self = self, let item = item else { return }
                self.updateStatusIcon(item: item, phase: status.phase)
                self.updateMenu(item: item)
            }
            .store(in: &cancellables)
    }
    
    private func updateStatusIcon(item: NSStatusItem, phase: Phase) {
        guard let btn = item.button else { return }
        switch phase {
        case .connected:
            btn.image = NSImage(systemSymbolName: "bolt.shield.fill", accessibilityDescription: "iDRUG: Подключено")
        case .preparing, .verifying, .recovering:
            btn.image = NSImage(systemSymbolName: "shield", accessibilityDescription: "iDRUG: Подключение…")
        case .idle, .stopping, .failed:
            btn.image = NSImage(systemSymbolName: "shield.fill", accessibilityDescription: "iDRUG: Отключено")
        }
    }
    
    private func updateMenu(item: NSStatusItem) {
        let menu = NSMenu()
        
        let phase = ConnectionManager.shared.status.phase
        let statusTitle: String
        switch phase {
        case .connected:
            statusTitle = "iDRUG: Подключено"
        case .preparing, .verifying:
            statusTitle = "iDRUG: Подключение…"
        case .failed:
            statusTitle = "iDRUG: Ошибка соединения"
        default:
            statusTitle = "iDRUG: Отключено"
        }
        
        let titleItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(NSMenuItem.separator())
        
        let toggleTitle = (phase == .connected) ? "Отключить VPN" : "Подключить VPN"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleConnection), keyEquivalent: "t")
        toggleItem.target = self
        menu.addItem(toggleItem)
        
        let openItem = NSMenuItem(title: "Открыть главное окно", action: #selector(openMainWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)
        
        menu.addItem(NSMenuItem.separator())
        
        let quitItem = NSMenuItem(title: "Выход", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        item.menu = menu
    }
    
    @objc private func toggleConnection() {
        Task { @MainActor in
            appState?.togglePower()
        }
    }
    
    @objc private func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first {
            window.makeKeyAndOrderFront(nil)
        }
    }
    
    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
