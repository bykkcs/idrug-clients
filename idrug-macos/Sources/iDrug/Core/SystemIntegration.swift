import Foundation
import AppKit
import ServiceManagement

public enum SystemIntegration {
    public static func runningApps() -> [String] {
        let ws = NSWorkspace.shared
        let apps = ws.runningApplications
        var names: Set<String> = []
        for app in apps {
            if app.activationPolicy == .regular {
                if let name = app.localizedName, !name.isEmpty {
                    names.insert(name)
                }
            }
        }
        return names.sorted()
    }
    
    public static func setLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                print("[SystemIntegration] Failed to set launch at login: \(error)")
            }
        }
    }
    
    public static func openURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
    
    @MainActor
    public static func exportDiagnostics() -> URL? {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("idrug-connections", isDirectory: true)
        let diagUrl = appSupport.appendingPathComponent("diagnostics-\(Int(Date().timeIntervalSince1970)).json")
        
        let report: [String: Any] = [
            "os": "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "app_version": "0.1.6",
            "device_id": Store.shared.getString("deviceId") ?? "",
            "phase": ConnectionManager.shared.status.phase.rawValue,
            "public_ip": ConnectionManager.shared.publicIp ?? "none",
            "sources_count": ProfileLibrary.shared.sources().count,
            "entries_count": ProfileLibrary.shared.entries().count,
            "running_apps": runningApps(),
            "timestamp": ISO8601DateFormatter().string(from: Date())
        ]
        
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        
        try? data.write(to: diagUrl)
        return diagUrl
    }
}
