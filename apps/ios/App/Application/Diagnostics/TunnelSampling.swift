import Foundation
import UIKit
@preconcurrency import NetworkExtension

extension Client {
    private static let jsonDecoder = JSONDecoder()
    private static let jsonEncoder = JSONEncoder()

    /// One cancellable SwiftUI task controls the cadence. The existing IPC
    /// queue serializes it with manual refreshes from the diagnostics screen.
    func sampleTraffic(mode: TrafficSampling.Mode) async {
        guard !Task.isCancelled else { return }
        traffic.setVisible(mode == .visible)
        guard var delay = mode.firstDelay(now: Date(), lastMemory: measurements.lastLoggedMemory,
                                          lastJournal: measurements.lastJournalSnapshot) else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            let start = ContinuousClock.now
            if let request = poll(periodicSnapshot: mode == .diagnostics) {
                await TrafficSampling.waitForRequest(request)
            } else if status == .connected, vpnIssue == nil {
                // A manual or previous mode's query is still in flight. Its
                // result may satisfy the diagnostic deadline, so check again.
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let next = mode.firstDelay(now: Date(), lastMemory: measurements.lastLoggedMemory,
                                                 lastJournal: measurements.lastJournalSnapshot) else { return }
                delay = next
                continue
            }
            guard !Task.isCancelled, let interval = traffic.sampling.interval(
                mode: mode, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
            ) else { return }
            delay = max(.milliseconds(250), interval - start.duration(to: .now))
        }
    }

    @discardableResult func poll(diagnostics: Bool = false, periodicSnapshot: Bool = false) -> Task<Void, Never>? {
        guard UIApplication.shared.applicationState == .active else { return nil }
        sync()
        guard status == .connected, vpnIssue == nil else {
            if diagnostics { sampleAppMemory() }
            return nil
        }
        if diagnostics {
            // Do not blank the last dated sample while waiting for the IPC reply.
            sampleAppMemory()
        }
        guard measurements.pollQueue.enqueue(diagnostics: diagnostics) else { return nil }
        if vpn.activeIPCPort == 0 { restoreIPCFromManager() }
        let connectionDate = started
        let token = vpn.activeIPCToken
        let revision = measurements.journalClearRevision
        let sessionID = measurements.diagnosticSession?.id
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let includeDiagnostics = self.measurements.pollQueue.takeSampleRequest()
            // The interval is measured between requests, while lastLoggedMemory
            // records completion. A slow reply must not skip every other minute.
            let detailed = includeDiagnostics || periodicSnapshot ||
                Date().timeIntervalSince(self.measurements.lastLoggedMemory) >= 60
            let result: (Data, String)?
            if !Task.isCancelled, UIApplication.shared.applicationState == .active {
                result = await self.queryTunnel(
                    xpcPayload: Data([detailed ? 6 : 1]), httpPath: detailed ? "/stats" : "/stats?traffic=1"
                )
            } else {
                result = nil
            }
            let manual = includeDiagnostics && revision == self.measurements.journalClearRevision
            switch TrafficSampling.finishRequest(
                &self.measurements.pollQueue, foreground: UIApplication.shared.applicationState == .active,
                cancelled: Task.isCancelled, includedManual: manual
            ) {
            case .discard:
                return
            case .refresh:
                self.poll(diagnostics: true)
                return
            case .apply:
                break
            }
            guard self.status == .connected, self.started == connectionDate,
                  self.vpn.activeIPCToken == token, self.measurements.diagnosticSession?.id == sessionID,
                  revision == self.measurements.journalClearRevision else { return }
            guard let (data, ch) = result else { return }
            self.noteIPCChannel(ch)

            var sent: UInt64 = 0
            var received: UInt64 = 0
            var currentMem: UInt64 = 0
            var highMem: UInt64 = 0
            var systemPeak: UInt64 = 0

            var decoded: TunnelIPC.Stats?
            if data.first == 0x7B, let stats = try? Self.jsonDecoder.decode(TunnelIPC.Stats.self, from: data) {
                decoded = stats
                sent = stats.sent
                received = stats.received
                currentMem = stats.mem
                highMem = max(stats.high, stats.mem, stats.peak)
                systemPeak = stats.peak
            } else if let values = try? Self.jsonDecoder.decode([UInt64].self, from: data), values.count >= 2 {
                sent = values[0]
                received = values[1]
                if values.count >= 4 {
                    currentMem = values[2]
                    highMem = values[3]
                    systemPeak = values.count >= 5 ? values[4] : 0
                }
            } else {
                return
            }

            self.traffic.record(sent: sent, received: received)

            if detailed, let stats = decoded, let perf = stats.perf {
                self.measurements.diagnosticSession?.performance.record(
                    perf, at: Date(), physical: currentMem, heap: stats.heap,
                    sent: sent, received: received, xpc: ch == "xpc"
                )
            }

            if currentMem > 0, detailed {
                let now = Date()
                self.measurements.lastLoggedMemory = now
                let peak = max(highMem, currentMem)
                let peakLabel = systemPeak > 0 ? String(localized: "пик процесса") : String(localized: "пик замеров")
                var extraGo = ""
                if let stats = decoded, stats.heap > 0 || stats.goroutines > 0 {
                    var flows = ""
                    if let tcp = stats.tcp, let udp = stats.udp {
                        flows = " · tcp=\(tcp) udp=\(udp)"
                    }
                    if let dw = stats.dw { flows += " dw=\(dw)" }
                    extraGo = " · Go \(self.memoryText(stats.heap)) (goroutines=\(stats.goroutines)\(flows))"
                }
                let measured = "\(self.memoryText(currentMem)) · \(peakLabel) \(self.memoryText(peak))\(extraGo)"
                let budget = peak >= 40_000_000 ? " · " + String(localized: "пик VPN достиг порога предупреждения 40 МБ") : ""
                var sample = TunnelMemorySnapshot(
                    currentBytes: currentMem, peakBytes: peak, systemPeak: systemPeak > 0,
                    heapBytes: decoded?.heap, goroutines: decoded?.goroutines, tcp: decoded?.tcp, udp: decoded?.udp
                )
                sample.dw = decoded?.dw
                self.measurements.diagnosticSession?.memory = sample
                if let saved = try? Self.jsonEncoder.encode(sample) {
                    UserDefaults.standard.set(saved, forKey: "vpn.lastMemory")
                }
                let delta = currentMem >= self.measurements.lastJournalMemoryBytes
                    ? currentMem - self.measurements.lastJournalMemoryBytes
                    : self.measurements.lastJournalMemoryBytes - currentMem
                if includeDiagnostics || self.measurements.lastJournalMemoryAt == .distantPast
                    || peak > self.measurements.lastJournalPeakBytes || delta >= 3_000_000
                    || now.timeIntervalSince(self.measurements.lastJournalMemoryAt) >= 300 {
                    self.measurements.lastJournalMemoryAt = now
                    self.measurements.lastJournalMemoryBytes = currentMem
                    self.measurements.lastJournalPeakBytes = max(self.measurements.lastJournalPeakBytes, peak)
                    self.record("VPN \(measured)\(budget) · peakBytes=\(peak)")
                }
                let display = includeDiagnostics || self.log.memorySample != nil
                let paired = self.sampleAppMemory(tunnel: currentMem, display: display)
                if display {
                    self.log.memorySample = .init(
                        details: measured + budget,
                        pairedTotal: paired ? self.measurements.combinedFootprint.current.map { self.memoryText($0) } : nil,
                        pairedMaximum: self.measurements.combinedFootprint.maximum.map { self.memoryText($0) }
                    )
                }
            }

            // Periodically snapshot tunnel logs into UserDefaults so pre-crash core logs survive unexpected drops.
            let journalAge = Date().timeIntervalSince(self.measurements.lastJournalSnapshot)
            guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
            if periodicSnapshot || journalAge >= 60 {
                self.measurements.lastJournalSnapshot = Date()
                await self.snapshotTunnelJournal()
            }
        }
    }
}
