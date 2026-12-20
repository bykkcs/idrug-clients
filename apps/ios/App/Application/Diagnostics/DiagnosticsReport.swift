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
        let cutoff = ClientLog.cutoff
        log.expireHistory(before: cutoff)
        if let memorySample = log.memorySample, memorySample.capturedAt > cutoff {
            lines.append("PacketTunnel \(memorySample.details) sampledAt=\(memorySample.capturedAt.ISO8601Format())")
        } else if let last = log.lastMemory, let at = last.capturedAt {
            lines.append("PacketTunnel (last available sample, any session) sampledAt=\(TunnelCheckpoint.reportTime(at)) " + last.description)
        }
        if let ipcChannelName = log.ipcChannelName { lines.append("IPC=\(ipcChannelName)") }
        if let session = measurements.diagnosticSession {
            lines.append(contentsOf: session.performanceLines(after: cutoff))
        }
        lines.append("PacketTunnel (checkpoints)\n" + DiagnosticSummary(log.tunnelEvents).description)
        if let lastDisconnect = log.lastDisconnect {
            lines.append("Last disconnect \(TunnelCheckpoint.reportTime(lastDisconnect.endedAt))\n" + lastDisconnect.lines.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }
}

extension Client {
    /// Stream directly to a temporary file. The report never copies untrusted
    /// free-text log lines from UserDefaults or raw Xray output.
    func exportJournal() async throws -> URL {
        let revision = measurements.journalClearRevision
        if let request = poll(diagnostics: true) {
            await TrafficSampling.waitForRequest(request)
        }
        try Task.checkCancellation()
        guard revision == measurements.journalClearRevision else { throw CancellationError() }
        // poll() synchronizes NetworkExtension status and may restore the session.
        let session = measurements.diagnosticSession?.id
        let writer = try DiagnosticExport()
        do {
            try await writer.write("iDrug technical log v2 · UTC · \(TunnelJournal.timestamp(Date()))\n")
            try await writer.write(diagnosticsReport + "\n\nApp archive · newest first\n")
            var position: UInt64?
            repeat {
                try Task.checkCancellation()
                let page = try await AppEventArchive.shared.page(before: position)
                try await writer.write(page.lines.joined(separator: "\n") + "\n")
                position = page.next
            } while position != nil
            try await writer.write("\nPacketTunnel archive · newest first · bytes · GC/alloc per process, traffic/loss per tunnel\n")
            try await writer.write("wait · ms · DNS RCODE or HTTP status · -1 transport error · -2 cancellation\n")
            if status == .connected, await purgePendingHistory() {
                var cursor: UInt64 = 0
                repeat {
                    try Task.checkCancellation()
                    var request = Data([7])
                    request.append(contentsOf: String(cursor).utf8)
                    guard measurements.journalClearRevision == revision, measurements.diagnosticSession?.id == session,
                          let (data, _) = await queryTunnel(xpcPayload: request, httpPath: "/history?before=\(cursor)"),
                          let page = TunnelHistoryPage(data, before: cursor) else {
                        try await writer.write("PacketTunnel archive incomplete · IPC unavailable or session changed\n")
                        break
                    }
                    try await writer.write(page.body)
                    cursor = page.next
                } while cursor != 0
            } else {
                try await writer.write("PacketTunnel archive unavailable · provider offline or clear pending\n")
            }
            guard revision == measurements.journalClearRevision else { throw CancellationError() }
            let file = try await writer.finish()
            try Task.checkCancellation()
            guard revision == measurements.journalClearRevision else { throw CancellationError() }
            return file
        } catch {
            await writer.discard()
            throw error
        }
    }
}
