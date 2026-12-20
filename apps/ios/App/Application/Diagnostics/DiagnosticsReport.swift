import Foundation
@preconcurrency import NetworkExtension

extension Client {
    var diagnosticsReport: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let killSwitch = UserDefaults.standard.bool(forKey: "killSwitch")
        var lines = [
            "iDrug Connections iOS \(version) (\(build)) · Xray 26.10.21 · AmneziaWG 3.1.20260814",
            "\(label) · \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "KillSwitch=\(killSwitch) · verbose=\(log.coreLogVerbose)",
            "SmartGeo=\(geoSummary)"
        ]
        let summary = librarySummary
        lines.append("Library servers=\(library.servers.count) configBytes=\(summary.configBytes) storedConfigBytes=\(summary.storedBytes) retainedConfigBytes=\(summary.retainedBytes) archiveBytes=\(summary.archiveBytes) retainedArchiveBytes=\(summary.retainedArchiveBytes) readWindowBytes=\(subscriptions.libraryStore.readWindowBytes)")
        if let current { lines.append("Selected: smart=\(current.isSmart) wire=\(current.wire)") }
        let preferences = !vpnLoaded ? "pending" : (vpnIssue == nil ? "available" : "unavailable")
        let demand = manager.map { $0.isOnDemandEnabled ? "on" : "off" } ?? "unknown"
        lines.append("NetworkExtension preferences=\(preferences) status=\(status.rawValue) onDemand=\(demand)")
        lines.append("App memorySource=task_vm_info.phys_footprint unit=bytes")
        #if targetEnvironment(simulator)
        lines.append("App buildTarget=iphonesimulator")
        #else
        lines.append("App buildTarget=iphoneos runtime=unverified")
        #endif
        for phase in DiagnosticState.AppPhase.allCases {
            if let point = measurements.memoryPoints[phase] {
                let cpu = point.cpuMS.map { " processCpuMs=\($0)" } ?? ""
                let peak = point.peak >= point.current ? String(point.peak) : "unavailable"
                lines.append("App \(phase.rawValue) currentBytes=\(point.current) lifetimePeakBytes=\(peak)\(cpu)")
            }
        }
        if let idleReading = measurements.idleReading {
            lines.append("App idleWithoutVPN currentBytes=\(idleReading.current) targetBytes=\(IdleMemoryBudget.target)")
            lines.append("App idleBeforeBytes=\(idleReading.before) allocatorReleasedBytes=\(idleReading.released) mallocInUseBytes=\(idleReading.mallocInUse)")
        }
        if let maximum = measurements.combinedFootprint.maximum {
            lines.append("App+PacketTunnel maxSampleBytes=\(maximum) targetBytes=\(CombinedFootprint.target)")
        }
        if let memorySample = log.memorySample {
            lines.append("PacketTunnel \(memorySample.details) sampledAt=\(memorySample.capturedAt.ISO8601Format())")
        } else if let saved = UserDefaults.standard.data(forKey: "vpn.lastMemory"),
                  let last = try? JSONDecoder().decode(TunnelMemorySnapshot.self, from: saved) {
            lines.append("PacketTunnel (last available sample, any session) " + last.description)
        }
        if let ipcChannelName = log.ipcChannelName { lines.append("IPC=\(ipcChannelName)") }
        if let session = measurements.diagnosticSession {
            lines.append(contentsOf: session.performanceLines)
        }
        lines.append("App (history)\n" + DiagnosticSummary(log.journal).description)
        lines.append("PacketTunnel (history)\n" + DiagnosticSummary(log.tunnelEvents).description)
        if let lastDisconnect = log.lastDisconnect {
            lines.append("Last disconnect\n" + lastDisconnect.lines.joined(separator: "\n"))
        } else if let previousCrash = log.previousCrash {
            lines.append("Last disconnect (legacy)\n" + DiagnosticSummary(previousCrash).description)
        }
        return lines.joined(separator: "\n")
    }
}
