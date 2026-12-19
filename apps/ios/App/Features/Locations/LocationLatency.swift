import SwiftUI

/// The connection screen observes start and finish. Only affected location
/// sections receive intermediate TCP results. No subscription per row.
@MainActor final class LocationLatency: ObservableObject {
    @MainActor final class Readings: ObservableObject {
        @Published private(set) var values = [String: Int]()

        func accept(_ batch: [String: Int]) {
            guard batch.contains(where: { values[$0.key] != $0.value }) else { return }
            values.merge(batch) { _, latest in latest }
        }

        func replace(_ current: [String: Int]) {
            guard values != current else { return }
            values = current
        }
    }

    private let empty = Readings()
    private var groups = [LocationProbeSection: Readings]()
    @Published private(set) var running = false
    private(set) var hasReadings = false
    private var task: Task<Void, Never>?

    func readings(for section: LocationSection) -> Readings {
        if !running && !hasReadings { return empty }
        return readings(for: LocationProbeSection(section))
    }

    private func readings(for key: LocationProbeSection) -> Readings {
        if let current = groups[key] { return current }
        let current = Readings()
        groups[key] = current
        return current
    }

    private var visible = false

    func setVisible(_ visible: Bool) {
        self.visible = visible
        if !visible { cancel() }
    }

    func cancel() { task?.cancel() }

    func libraryChanged(_ catalog: LocationCatalogue) {
        cancel()
        guard hasReadings else {
            groups.removeAll()
            return
        }
        // The unfiltered catalogue preserves previous measurements when a
        // favorite is hidden or the provider moves a location to Smart.
        var old = [String: Int]()
        for group in groups.values { old.merge(group.values) { _, new in new } }
        var active = [LocationProbeSection: Readings]()
        var retained = false
        for group in catalog.groups.values {
            for section in group.sections {
                let key = LocationProbeSection(section)
                var values = [String: Int]()
                if !old.isEmpty {
                    for row in section.servers {
                        if let value = old[row.id] { values[row.id] = value }
                    }
                }
                guard groups[key] != nil || !values.isEmpty else { continue }
                let current = readings(for: key)
                current.replace(values)
                active[key] = current
                retained = retained || !values.isEmpty
            }
        }
        groups = active
        if hasReadings != retained {
            objectWillChange.send()
            hasReadings = retained
        }
    }

    func start(client: Client, favoritesOnly: Bool, only row: LocationRow?) {
        guard visible, !running else { return }
        let revision = client.library.revision
        // A star toggle changes the filtered catalogue without replacing the library.
        let presentation = client.libraryRevision
        let catalog = client.locationCatalogue(favoritesOnly: favoritesOnly)
        let targets = catalog.probeTargets(client.library.servers, only: row)
        guard !targets.isEmpty else { return }
        running = true
        task = Task { [weak self] in
            defer {
                self?.task = nil
                self?.running = false
            }
            await LocationProbeQueue.run(
                targets: targets,
                isCurrent: {
                    client.library.revision == revision && (!favoritesOnly || client.libraryRevision == presentation)
                },
                server: { client.library.servers[$0] },
                measure: { try await $0.measure() },
                publish: { [weak self] batch in
                    guard let self else { return }
                    for (key, values) in batch { self.readings(for: key).accept(values) }
                    // The running flag already reserves badge space.
                    // Publish once when the whole run finishes.
                    self.hasReadings = true
                }
            )
        }
    }
}
