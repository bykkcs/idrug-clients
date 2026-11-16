import Foundation
import Network

public struct StoredSource: Codable, Sendable {
    public var id: String
    public var name: String
    public var kind: SourceKind
    public var url: String?
    public var owner: String?
    public var revision: UInt64
    public var rawPayload: String
}

public final class ProfileLibrary: @unchecked Sendable {
    public static let shared = ProfileLibrary()
    
    private let lock = NSLock()
    private var sourcesList: [StoredSource] = []
    private var cachedProfiles: [String: Profile] = [:]
    private var cachedEntries: [Entry] = []
    private var selectedId: String?
    private var favoriteIds: Set<String> = []
    
    public init() {
        load()
    }
    
    private func load() {
        lock.lock()
        defer { lock.unlock() }
        
        if let storedData = Store.shared.get("profileLibrary") as? [String: Any] {
            if let favs = storedData["favorites"] as? [String] {
                self.favoriteIds = Set(favs)
            }
            self.selectedId = storedData["selected"] as? String
            
            if let srcArray = storedData["sources"] as? [[String: Any]] {
                var loadedSources: [StoredSource] = []
                for s in srcArray {
                    if let id = s["id"] as? String,
                       let name = s["name"] as? String,
                       let kindStr = s["kind"] as? String,
                       let kind = SourceKind(rawValue: kindStr),
                       let payload = s["rawPayload"] as? String {
                        let url = s["url"] as? String
                        let owner = s["owner"] as? String
                        let rev = (s["revision"] as? NSNumber)?.uint64Value ?? 0
                        loadedSources.append(StoredSource(id: id, name: name, kind: kind, url: url, owner: owner, revision: rev, rawPayload: payload))
                    }
                }
                self.sourcesList = loadedSources
            }
        }
        rebuildEntriesLocked()
    }
    
    private func saveLocked() {
        var srcDicts: [[String: Any]] = []
        for s in sourcesList {
            var d: [String: Any] = [
                "id": s.id,
                "name": s.name,
                "kind": s.kind.rawValue,
                "revision": s.revision,
                "rawPayload": s.rawPayload
            ]
            if let url = s.url { d["url"] = url }
            if let owner = s.owner { d["owner"] = owner }
            srcDicts.append(d)
        }
        
        let storedData: [String: Any] = [
            "favorites": Array(favoriteIds),
            "selected": selectedId as Any,
            "sources": srcDicts
        ]
        Store.shared.set("profileLibrary", value: storedData)
    }
    
    private func rebuildEntriesLocked() {
        var entries: [Entry] = []
        var profiles: [String: Profile] = [:]
        
        for src in sourcesList {
            guard let data = src.rawPayload.data(using: .utf8),
                  let batch = try? SubscriptionParser.parseSubscription(data: data) else {
                continue
            }
            
            for p in batch.profiles {
                let rawId: String
                let name: String
                let proto: String
                let label: String
                let key: String
                let transport: String
                
                switch p {
                case .json(let imp):
                    rawId = imp.summary.id
                    name = imp.summary.name
                    let meta = Presentation.extractMetadata(source: src.id, name: name, document: imp.document)
                    proto = meta.protocol
                    label = meta.label
                    key = meta.key
                    transport = meta.transport
                case .awg(let awg):
                    rawId = "awg:\(awg.host):\(awg.port)"
                    name = awg.name
                    proto = "amneziawg"
                    label = awg.name
                    key = "awg:\(src.id):\(awg.name)"
                    transport = "AmneziaWG"
                }
                
                let id = (src.id == "official") ? rawId : "\(src.id)::\(rawId)"
                if selectedId == rawId {
                    selectedId = id
                }
                if favoriteIds.contains(rawId) && id != rawId {
                    favoriteIds.insert(id)
                }
                
                profiles[id] = p
                let isFav = favoriteIds.contains(id)
                let isSel = (selectedId == id)
                
                entries.append(Entry(
                    id: id,
                    name: name,
                    protocol: proto,
                    locationName: label,
                    locationKey: key,
                    transport: transport,
                    sourceId: src.id,
                    sourceName: src.name,
                    kind: src.kind,
                    favorite: isFav,
                    selected: isSel
                ))
            }
        }
        
        // Auto-select first if none selected
        if (selectedId == nil || !entries.contains(where: { $0.id == selectedId })) && !entries.isEmpty {
            selectedId = entries[0].id
            for i in 0..<entries.count {
                entries[i].selected = (entries[i].id == selectedId)
            }
        }
        
        self.cachedProfiles = profiles
        self.cachedEntries = entries
    }
    
    public func entries() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        // Preserve the exact subscription order ( matching Windows library.rs and Android LocationGrouping.kt )
        return cachedEntries
    }
    
    public func sources() -> [SourceSummary] {
        lock.lock()
        defer { lock.unlock() }
        return sourcesList.map { s in
            let count = cachedEntries.filter { $0.sourceId == s.id }.count
            return SourceSummary(id: s.id, name: s.name, kind: s.kind, profileCount: count, refreshable: s.kind == .remote || s.kind == .official)
        }
    }
    
    public func profile(id: String) -> Profile? {
        lock.lock()
        defer { lock.unlock() }
        return cachedProfiles[id]
    }
    
    public func allProfiles() -> [Profile] {
        lock.lock()
        defer { lock.unlock() }
        return Array(cachedProfiles.values)
    }
    
    public func selectedProfile() -> Profile? {
        lock.lock()
        defer { lock.unlock() }
        guard let sel = selectedId else { return nil }
        return cachedProfiles[sel]
    }
    
    public func selectedEntry() -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let sel = selectedId else { return nil }
        return cachedEntries.first(where: { $0.id == sel })
    }
    
    public func select(id: String) {
        lock.lock()
        selectedId = id
        for i in 0..<cachedEntries.count {
            cachedEntries[i].selected = (cachedEntries[i].id == id)
        }
        saveLocked()
        lock.unlock()
    }
    
    public func favorite(id: String, value: Bool) {
        lock.lock()
        if value {
            favoriteIds.insert(id)
        } else {
            favoriteIds.remove(id)
        }
        for i in 0..<cachedEntries.count {
            if cachedEntries[i].id == id {
                cachedEntries[i].favorite = value
            }
        }
        saveLocked()
        lock.unlock()
    }
    
    public func addSource(
        existingId: String? = nil,
        name: String,
        kind: SourceKind,
        url: String?,
        owner: String?,
        rawBytes: Data
    ) throws {
        guard let payload = String(data: rawBytes, encoding: .utf8) else {
            throw SubscriptionError.invalid
        }
        let batch = try SubscriptionParser.parseSubscription(data: rawBytes)
        guard !batch.profiles.isEmpty else {
            throw SubscriptionError.invalid
        }
        
        lock.lock()
        defer { lock.unlock() }
        
        if let existingId = existingId,
           let idx = sourcesList.firstIndex(where: { $0.id == existingId }) {
            sourcesList[idx].rawPayload = payload
            sourcesList[idx].revision &+= 1
            if let url = url { sourcesList[idx].url = url }
            if let owner = owner { sourcesList[idx].owner = owner }
        } else if let url = url,
                  let idx = sourcesList.firstIndex(where: { $0.url == url && $0.owner == owner }) {
            sourcesList[idx].rawPayload = payload
            sourcesList[idx].revision &+= 1
        } else {
            let newId = existingId ?? (kind == .official ? "official" : UUID().uuidString.lowercased())
            let newSource = StoredSource(
                id: newId,
                name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Подписка" : name,
                kind: kind,
                url: url,
                owner: owner,
                revision: 1,
                rawPayload: payload
            )
            if kind == .official {
                sourcesList.removeAll { $0.kind == .official }
                sourcesList.insert(newSource, at: 0)
            } else {
                sourcesList.append(newSource)
            }
        }
        
        rebuildEntriesLocked()
        saveLocked()
    }
    
    public func importText(_ text: String, name: String = "Импорт") async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SubscriptionError.invalid
        }
        
        if trimmed.lowercased().hasPrefix("https://") {
            guard let url = URL(string: trimmed), let host = url.host else {
                throw SubscriptionError.invalid
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 20
            req.setValue("iDRUG-Connections-macOS/0.1.12", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw SubscriptionError.invalid
            }
            try addSource(name: host, kind: .remote, url: trimmed, owner: nil, rawBytes: data)
        } else {
            guard let data = trimmed.data(using: .utf8) else {
                throw SubscriptionError.invalid
            }
            try addSource(name: name, kind: .manual, url: nil, owner: nil, rawBytes: data)
        }
    }
    
    public func removeSource(id: String) {
        lock.lock()
        sourcesList.removeAll { $0.id == id }
        rebuildEntriesLocked()
        saveLocked()
        lock.unlock()
    }
    
    public func retainAccount(owner: String?) {
        lock.lock()
        sourcesList.removeAll { $0.kind == .official && $0.owner != owner }
        rebuildEntriesLocked()
        saveLocked()
        lock.unlock()
    }
    
    public func refreshAllRemotes() async {
        let currentSources: [StoredSource] = {
            lock.lock()
            defer { lock.unlock() }
            return sourcesList.filter { $0.kind == .remote && $0.url != nil }
        }()
        
        for src in currentSources {
            guard let urlStr = src.url, let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 20
            req.setValue("iDRUG-Connections-macOS/0.1.12", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                try? addSource(existingId: src.id, name: src.name, kind: .remote, url: src.url, owner: src.owner, rawBytes: data)
            }
        }
    }
    
    // MARK: - TCP Ping / Latency Measurement
    
    public func measureLatency(for entryId: String) async -> UInt64? {
        guard let prof = profile(id: entryId) else { return nil }
        let endpoint: (host: String, port: UInt16)?
        switch prof {
        case .awg(let awg):
            endpoint = (awg.host, awg.port)
        case .json(let imp):
            endpoint = imp.primaryEndpoint()
        }
        guard let ep = endpoint, !ep.host.isEmpty, ep.port > 0 else { return nil }
        return await tcpPing(host: ep.host, port: ep.port, timeout: 2.5)
    }
    
    private func tcpPing(host: String, port: UInt16, timeout: TimeInterval) async -> UInt64? {
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "pw.idrug.macos.ping.\(UUID().uuidString)")
            let nwHost = NWEndpoint.Host(host)
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: nil)
                return
            }
            let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
            let start = DispatchTime.now()
            var finished = false
            let finishLock = NSLock()
            
            func complete(_ result: UInt64?) {
                finishLock.lock()
                defer { finishLock.unlock() }
                guard !finished else { return }
                finished = true
                conn.cancel()
                continuation.resume(returning: result)
            }
            
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let elapsedNs = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
                    let ms = max(1, elapsedNs / 1_000_000)
                    complete(ms)
                case .failed, .cancelled:
                    complete(nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                complete(nil)
            }
        }
    }
}
