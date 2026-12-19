import Foundation

/// Foundation owns JSON decoding. This directory holds at most 200 byte ranges,
/// so a large subscription doesn't require two simultaneous trees of objects.
enum SubscriptionDecoder {
    struct Result: Sendable {
        let servers: [Server]
        let rejected: Int
        let archive: ResourceArchive?

        init(_ parsed: ParsedSubscription, index: GeoResourceIndex? = nil) throws {
            servers = parsed.servers
            rejected = parsed.rejected
            if let index, !index.isEmpty {
                archive = ResourceArchive(index: index)
            } else {
                archive = try ResourceArchive(parsed.resources)
            }
        }
    }

    static func decode(_ data: Data) throws -> Result {
        try Task.checkCancellation()
        guard data.count <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.tooLarge }
        if let directory = try temporaryObjects({ try ProfileDirectory.find(in: data) }) {
            return try decode(data, directory: directory)
        }
        // Standard Base64 can be decoded straight from bytes. Wrapped and
        // URL-safe text still use the shared parser's normalization.
        if data.count >= 4, !data.contains(0x3a),
           let bytes = Data(base64Encoded: data),
           let directory = try temporaryObjects({ try ProfileDirectory.find(in: bytes) }) {
            return try decode(bytes, directory: directory)
        }
        return try Result(Server.parseBundle(data))
    }

    private static func decode(_ data: Data, directory: ProfileDirectory) throws -> Result {
        var collector = Server.ProfileCollector(resources: directory.resources, counts: directory.index?.counts)
        var sourceCount = 0
        var seen = Set<String>()
        for range in directory.entries {
            try Task.checkCancellation()
            try temporaryObjects {
                let bytes = data[range]
                let entry = try decodeValue(bytes)
                var batch = try decodeEntry(entry, at: sourceCount)
                sourceCount += batch.profiles.count
                guard sourceCount <= SubscriptionParser.maxProfiles else { throw SubscriptionError.tooLarge }
                // The shared importer assigns default names before eliminating
                // duplicates. Keep the same numbering across entry boundaries.
                batch.profiles.removeAll { profile in
                    switch profile {
                    case .json(let source): return !seen.insert(source.summary.id).inserted
                    case .awg(let source): return !seen.insert("awg:" + source.ini).inserted
                    }
                }
                try collector.consume(batch)
            }
        }
        return try Result(collector.finish(), index: directory.index)
    }

    private static func decodeValue(_ bytes: Data) throws -> Any {
        if let entry = try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed) {
            return entry
        }
        // Some providers send malformed UTF-8 in remarks. Repair just this
        // entry, preserving the legacy importer's replacement character.
        guard String(data: bytes, encoding: .utf8) == nil,
              let value = try? JSONSerialization.jsonObject(with: Data(String(decoding: bytes, as: UTF8.self).utf8),
                                                            options: .fragmentsAllowed) else {
            throw SubscriptionError.invalid
        }
        return value
    }

    private static func temporaryObjects<T>(_ work: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: work)
        #else
        return try work()
        #endif
    }

    private static func decodeEntry(_ entry: Any, at index: Int) throws -> SubscriptionBatch {
        if let map = entry as? ObjectMap {
            let kind = (map["type"] as? String)?.lowercased()
            if kind != "amneziawg" && kind != "wireguard" {
                guard let profile = try? ConfigParser.inspect(document: map, index: index) else {
                    return SubscriptionBatch(rejected: 1)
                }
                return SubscriptionBatch(profiles: [.json(profile)])
            }
            guard let nodes = map["servers"] as? [ObjectMap] else { return SubscriptionBatch(rejected: 1) }
            guard nodes.count <= SubscriptionParser.maxProfiles else { throw SubscriptionError.tooLarge }
            var batch = SubscriptionBatch()
            for node in nodes {
                try Task.checkCancellation()
                let source = node["config"] as? String ?? ""
                let ini = SubscriptionParser.decodeBase64(source).flatMap { String(data: $0, encoding: .utf8) } ?? source
                let name = node["name"] as? String ?? "AmneziaWG"
                if let profile = try? SubscriptionParser.parseAwgIni(raw: ini, name: name) {
                    batch.profiles.append(.awg(profile))
                } else {
                    batch.rejected += 1
                }
            }
            return batch
        } else if !(entry is String) {
            return SubscriptionBatch()
        }
        // Keep the shared URI dispatch without treating a string as a complete subscription.
        let wrapper = [entry]
        return try SubscriptionParser.parseSubscription(data: JSONSerialization.data(withJSONObject: wrapper))
    }
}

private struct ProfileDirectory {
    let resources: ResourceTable
    let index: GeoResourceIndex?
    let entries: [Range<Int>]

    static func find(in data: Data) throws -> Self? {
        try data.withUnsafeBytes { bytes in
            var scanner = Scanner(bytes: bytes)
            if bytes.starts(with: [0xef, 0xbb, 0xbf]) { scanner.offset = 3 }
            try scanner.skipSpaces()
            if scanner.peek == 0x5b {
                // Both WireGuard's [Interface] and [Device] start with '['.
                let start = scanner.offset
                scanner.offset += 1
                try scanner.skipSpaces()
                if scanner.peek == 0x49 || scanner.peek == 0x44 { return nil }
                scanner.offset = start
                let rows = try scanner.entries(base: data.startIndex)
                try scanner.skipSpaces()
                guard scanner.peek == nil else { return nil } // Legacy text path trims Unicode padding.
                return Self(resources: [:], index: nil, entries: rows)
            }
            guard scanner.take(0x7b) else { return nil }
            var section: Range<Int>?
            var resourceSection: Range<Int>?
            var foundProfiles = false
            var foundResources = false
            while true {
                try scanner.skipSpaces()
                if scanner.take(0x7d) { break }
                guard scanner.peek == 0x22 else { return nil }
                let keyStart = scanner.offset
                try scanner.skipValue()
                let key = data[(data.startIndex + keyStart)..<(data.startIndex + scanner.offset)]
                try scanner.skipSpaces()
                guard scanner.take(0x3a) else { return nil }
                try scanner.skipSpaces()
                let escaped = key.count <= 56 && key.contains(0x5c) ? try? JSONDecoder().decode(String.self, from: key) : nil
                let isProfiles = key.elementsEqual("\"profiles\"".utf8) || escaped == "profiles"
                let isResources = key.elementsEqual("\"resources\"".utf8) || escaped == "resources"
                if isProfiles {
                    guard !foundProfiles else { throw SubscriptionError.invalid }
                    foundProfiles = true
                }
                if isResources {
                    guard !foundResources else { throw SubscriptionError.invalid }
                    foundResources = true
                }
                let start = scanner.offset
                let first = scanner.peek
                try scanner.skipValue()
                if isProfiles && first == 0x5b { section = start..<scanner.offset }
                if isResources && first == 0x7b { resourceSection = start..<scanner.offset }
                try scanner.skipSpaces()
                if scanner.take(0x7d) { break }
                guard scanner.take(0x2c) else { return nil }
            }
            guard let section else { return nil }
            try Task.checkCancellation()
            let index = resourceSection.flatMap { range in
                GeoResourceIndex(data[(data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound)])
            }
            // Validate the envelope separately after indexing. If a table has
            // an uncommon encoding, leave it in place for Foundation to parse.
            var omitted = [section]
            if index != nil, let resourceSection { omitted.append(resourceSection) }
            var header = Data()
            header.reserveCapacity(data.count - omitted.reduce(0) { $0 + $1.count - 2 })
            var cursor = data.startIndex
            for range in omitted.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                header.append(data[cursor..<(data.startIndex + range.lowerBound)])
                header.append(contentsOf: range == section ? [0x5b, 0x5d] : [0x7b, 0x7d])
                cursor = data.startIndex + range.upperBound
            }
            header.append(data[cursor...])
            guard let object = try? JSONSerialization.jsonObject(with: header) as? ObjectMap,
                  object["type"] as? String == "idrug-full-profiles" else { return nil }
            guard object["version"] as? Int == 1, let resources = object["resources"] as? ObjectMap,
                  let placeholder = object["profiles"] as? [Any], placeholder.isEmpty else {
                throw SubscriptionError.invalid
            }
            scanner.offset = section.lowerBound
            let rows = try scanner.entries(base: data.startIndex)
            guard scanner.offset == section.upperBound else { throw SubscriptionError.invalid }
            return Self(resources: Server.decodeResourceTable(resources), index: index, entries: rows)
        }
    }

    /// Locate delimiters outside quoted strings. Each entire value is subsequently
    /// validated by Foundation. No recursion, retained pointers or decoded secrets.
    private struct Scanner {
        let bytes: UnsafeRawBufferPointer
        var offset = 0
        var peek: UInt8? { offset < bytes.count ? bytes[offset] : nil }

        mutating func take(_ byte: UInt8) -> Bool {
            guard peek == byte else { return false }
            offset += 1
            return true
        }

        mutating func skipSpaces() throws {
            while let b = peek, b == 32 || b == 10 || b == 13 || b == 9 {
                if offset & 0x3fff == 0 { try Task.checkCancellation() }
                offset += 1
            }
        }

        mutating func skipValue() throws {
            let start = offset
            var quoted = false
            var depth = 0
            while let b = peek {
                if offset & 0x3fff == 0 { try Task.checkCancellation() }
                if quoted {
                    if b == 0x5c {
                        offset += 1
                        guard peek != nil else { throw SubscriptionError.invalid }
                    } else if b == 0x22 {
                        quoted = false
                        if depth == 0 { offset += 1; return }
                    }
                } else if b == 0x22 {
                    quoted = true
                } else if b == 0x7b || b == 0x5b {
                    depth += 1
                    guard depth <= 512 else { throw SubscriptionError.invalid }
                } else if b == 0x7d || b == 0x5d {
                    if depth == 0 { break }
                    depth -= 1
                    if depth == 0 { offset += 1; return }
                } else if b == 0x2c && depth == 0 {
                    break
                }
                offset += 1
            }
            guard offset > start, !quoted, depth == 0 else { throw SubscriptionError.invalid }
        }

        mutating func entries(base: Int) throws -> [Range<Int>] {
            guard take(0x5b) else { throw SubscriptionError.invalid }
            var result = [Range<Int>]()
            repeat {
                try skipSpaces()
                if take(0x5d) { return result }
                guard result.count < SubscriptionParser.maxProfiles else { throw SubscriptionError.tooLarge }
                let start = offset
                try skipValue()
                result.append((base + start)..<(base + offset))
                try skipSpaces()
                if take(0x5d) { return result }
            } while take(0x2c)
            throw SubscriptionError.invalid
        }
    }
}
