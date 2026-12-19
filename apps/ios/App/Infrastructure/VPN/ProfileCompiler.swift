import Foundation

/// Runs synchronously on ProfileWork. No configuration or credentials are
/// reused across attempts. Only the compiled geographic index is cacheable.
enum ProfileCompiler {
    struct Result: Sendable {
        let payload: Data
        let smart: Bool
        let summary: String
        var fallbackNote: String?
    }

    private static func coreLastError() -> String {
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = buf.withUnsafeMutableBytes { DrugLastError($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return "" }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    static func prepare(_ current: Server, dns: String, archive source: ResourceArchive?,
                        preferences: SitePolicy, managed: Bool) throws -> Result {
        let routing = preferences.resolved(for: current, managed: managed)
        // Untrusted subscription archives must not redefine iDrug's direct domains.
        let archive = routing.smart ? nil : source
        let useGeo = managed || archive == nil
        let smart = !current.wire && (routing.smart || (current.isSmart && !routing.global))
        if current.wire {
            let payload = try current.preparedConfig(dns: dns, archive: archive, policy: routing)
            let compressed = try (payload as NSData).compressed(using: .lzfse) as Data
            return Result(payload: compressed, smart: false, summary: "Wire · cfg=\(payload.count / 1024)КиБ · lzfse=\(compressed.count / 1024)КиБ")
        }
        if !smart {
            let jsonPayload = try current.preparedConfig(dns: dns, archive: archive, policy: routing)
            guard let jsonLen = Int32(exactly: jsonPayload.count) else { throw SubscriptionError.tooLarge }
            var pbLen: Int32 = 0
            let ptr: UnsafeMutableRawPointer? = jsonPayload.withUnsafeBytes { rawPtr in
                DrugCompile(rawPtr.baseAddress, jsonLen, &pbLen)
            }
            guard let ptr, pbLen > 0 else {
                let detail = Self.coreLastError()
                let message = detail.isEmpty
                    ? "Не удалось собрать профиль VPN."
                    : "Ошибка сборки профиля: \(detail)"
                throw ApiError.networkError(message)
            }
            let binary = Data(bytesNoCopy: ptr, count: Int(pbLen), deallocator: .free)
            let compressed = try (binary as NSData).compressed(using: .lzfse) as Data
            return Result(payload: compressed, smart: false, summary: "Direct · pb=\(binary.count / 1024)КиБ · lzfse=\(compressed.count / 1024)КиБ")
        }

        let cfgData = try autoreleasepool { try current.compactConfig(dns: dns, policy: routing) }
        func compile(_ resData: Data) throws -> Data {
            guard let cfgLen = Int32(exactly: cfgData.count),
                  let resLen = Int32(exactly: resData.count) else { throw SubscriptionError.tooLarge }
            var count: Int32 = 0
            let ptr: UnsafeMutableRawPointer? = cfgData.withUnsafeBytes { cfgPtr in
                resData.withUnsafeBytes { resPtr in
                    DrugCompilePackage(cfgPtr.baseAddress, cfgLen, resPtr.baseAddress, resLen, &count)
                }
            }
            guard let ptr, count > 0 else {
                let detail = Self.coreLastError()
                let message = detail.isEmpty
                    ? "Не удалось собрать Smart. Обновите подписку."
                    : "Ошибка сборки Smart: \(detail)"
                throw ApiError.networkError(message)
            }
            return Data(bytesNoCopy: ptr, count: Int(count), deallocator: .free)
        }

        func package(_ inputs: SmartGeo.Inputs, source: String, note: String? = nil) throws -> Result {
            let binary: Data
            let hit: Bool
            // Drain the decrypted cache buffer before compression or a fresh compile.
            let reused: Data? = autoreleasepool {
                guard let geo = inputs.cachedGeo(Vault.readDocument("compiled-geo")) else { return nil }
                return try? compile(geo)
            }
            if let reused {
                binary = reused
                hit = true
            } else {
                binary = try autoreleasepool {
                    let resources = try autoreleasepool { try inputs.resources() }
                    Server.releaseBundledGeo()
                    return try compile(resources)
                }
                autoreleasepool {
                    if let entry = inputs.makeEntry(package: binary, config: cfgData) {
                        try? Vault.saveDocument("compiled-geo", entry)
                    }
                }
                hit = false
            }
            let compressed = try (binary as NSData).compressed(using: .lzfse) as Data
            let mode = routing.smart ? "Smart iDrug" : "Smart"
            let stats = "\(mode) · \(source) · geoCache=\(hit) · cfg=\(cfgData.count / 1024)КиБ · pkg=\(binary.count / 1024)КиБ · lzfse=\(compressed.count / 1024)КиБ"
            return Result(payload: compressed, smart: true, summary: stats, fallbackNote: note)
        }

        var note: String?
        if useGeo, let inputs = SmartGeo.cachedInputs(archive: archive) {
            do {
                return try autoreleasepool { try package(inputs, source: "API") }
            } catch {
                // This note is persisted in the journal. Native compiler errors
                // can include text from the selected provider configuration.
                note = "код \((error as NSError).code)"
            }
        }
        return try package(SmartGeo.Inputs(archive: archive, api: nil), source: "база", note: note)
    }
}
