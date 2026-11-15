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
        var list = cachedEntries
        list.sort { a, b in
            if a.favorite != b.favorite { return a.favorite && !b.favorite }
            if (a.kind == .official) != (b.kind == .official) { return a.kind == .official }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return list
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
            sourcesList[idx].name = name
            sourcesList[idx].url = url
            sourcesList[idx].owner = owner
            sourcesList[idx].revision &+= 1
            sourcesList[idx].rawPayload = payload
            rebuildEntriesLocked()
            saveLocked()
            return
        }
        
        if kind == .official {
            let rev = (sourcesList.first(where: { $0.id == "official" })?.revision ?? 0) &+ 1
            sourcesList.removeAll(where: { $0.id == "official" || $0.kind == .official })
            sourcesList.insert(
                StoredSource(id: "official", name: name, kind: .official, url: url, owner: owner, revision: rev, rawPayload: payload),
                at: 0
            )
        } else if kind == .remote, let url = url,
                  let idx = sourcesList.firstIndex(where: { $0.kind == .remote && $0.url == url && $0.owner == owner }) {
            sourcesList[idx].name = name
            sourcesList[idx].revision &+= 1
            sourcesList[idx].rawPayload = payload
        } else {
            let srcId = "source-\(UUID().uuidString.prefix(8).lowercased())"
            sourcesList.append(StoredSource(id: srcId, name: name, kind: kind, url: url, owner: owner, revision: 1, rawPayload: payload))
        }
        
        rebuildEntriesLocked()
        saveLocked()
    }
    
    public func importFromText(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            guard let url = URL(string: trimmed) else { throw SubscriptionError.invalid }
            let data = try await ApiClient.shared.fetchSubscriptionBytes(url: url, isOfficial: false)
            let host = url.host ?? "Подписка"
            try addSource(name: host, kind: .remote, url: trimmed, owner: nil, rawBytes: data)
        } else {
            guard let data = trimmed.data(using: .utf8) else { throw SubscriptionError.invalid }
            try addSource(name: "Импорт", kind: .manual, url: nil, owner: nil, rawBytes: data)
        }
    }
    
    public func refreshExternal() async throws {
        let remotes: [StoredSource] = lock.withLock {
            return sourcesList.filter { $0.kind == .remote || $0.kind == .official }
        }
        for src in remotes {
            guard let urlStr = src.url, let url = URL(string: urlStr) else { continue }
            do {
                let isOfficial = (src.kind == .official)
                let data = try await ApiClient.shared.fetchSubscriptionBytes(url: url, isOfficial: isOfficial)
                try addSource(existingId: src.id, name: src.name, kind: src.kind, url: urlStr, owner: src.owner, rawBytes: data)
            } catch {
                print("[Library] Failed to refresh source \(src.name): \(error)")
            }
        }
    }
    
    public func removeSource(id: String) {
        lock.lock()
        sourcesList.removeAll(where: { $0.id == id })
        rebuildEntriesLocked()
        saveLocked()
        lock.unlock()
    }
    
    public func removeOfficialSource() {
        removeSource(id: "official")
    }
    
    // MARK: - Latency Measurement
    
    public func measureLatencies() async -> [String: UInt64] {
        let targets: [(id: String, host: String, port: UInt16)] = lock.withLock {
            var list: [(String, String, UInt16)] = []
            for e in cachedEntries {
                if let p = cachedProfiles[e.id], let ep = p.primaryEndpoint() {
                    list.append((e.id, ep.host, ep.port))
                }
            }
            return list
        }
        
        return await withTaskGroup(of: (String, UInt64?).self) { group in
            for target in targets {
                group.addTask {
                    let ms = await Self.pingEndpoint(host: target.host, port: target.port)
                    return (target.id, ms)
                }
            }
            var results: [String: UInt64] = [:]
            for await (id, ms) in group {
                if let ms = ms {
                    results[id] = ms
                }
            }
            return results
        }
    }
    
    private static func pingEndpoint(host: String, port: UInt16) async -> UInt64? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let conn = NWConnection(to: endpoint, using: .tcp)
        
        return await withCheckedContinuation { continuation in
            let start = Date()
            let atomicResumed = AtomicFlag()
            
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if atomicResumed.testAndSet() {
                        let elapsed = UInt64(Date().timeIntervalSince(start) * 1000)
                        conn.cancel()
                        continuation.resume(returning: max(1, min(9999, elapsed)))
                    }
                case .failed, .cancelled:
                    if atomicResumed.testAndSet() {
                        conn.cancel()
                        continuation.resume(returning: nil)
                    }
                default:
                    break
                }
            }
            
            conn.start(queue: .global())
            
            // 1.5s timeout
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                if atomicResumed.testAndSet() {
                    conn.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

public final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    public init() {}
    public func testAndSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
