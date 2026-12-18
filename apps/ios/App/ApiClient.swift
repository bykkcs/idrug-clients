import CryptoKit
import Foundation
import os

public enum ApiError: LocalizedError {
    case loginRequired
    case stale
    case expired
    case invalidResponse
    case invalidInput
    case serverError(Int)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .loginRequired: return "Сначала войдите в аккаунт"
        case .stale: return "Аккаунт изменился. Обновите экран."
        case .expired: return "Сессия истекла. Войдите снова."
        case .invalidResponse: return "Сервер вернул некорректный ответ"
        case .invalidInput: return "Некорректные параметры запроса"
        case .serverError(let code): return "Сервер ответил \(code)"
        case .networkError(let msg): return msg
        }
    }
}

private final class BoundedTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class TransferState {
        var buffer = Data()
        var response: URLResponse?
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        let limit: Int
        init(limit: Int) { self.limit = limit }
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: [Int: TransferState]())

    func register(taskID: Int, limit: Int) {
        state.withLock { s in
            s[taskID] = TransferState(limit: limit)
        }
    }

    func attach(taskID: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
        state.withLock { s in
            // Cancellation can remove the suspended URLSessionTask before attachment.
            guard let entry = s[taskID] else { return false }
            entry.continuation = continuation
            return true
        }
    }

    func cancel(taskID: Int) {
        finish(taskID: taskID, result: .failure(CancellationError()))
    }

    private func finish(taskID: Int, result: Result<(Data, URLResponse), Error>) {
        let cont: CheckedContinuation<(Data, URLResponse), Error>? = state.withLock { s in
            guard let entry = s.removeValue(forKey: taskID) else { return nil }
            entry.buffer = Data()
            entry.response = nil
            let c = entry.continuation
            entry.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url,
              let next = request.url,
              !original.path.hasPrefix("/api/v1/support/"),
              next.scheme == "https", next.user == nil, next.password == nil,
              original.host == next.host,
              original.port == next.port
        else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let taskID = dataTask.taskIdentifier
        let allowed = state.withLock { s -> Bool in
            guard let entry = s[taskID] else { return false }
            if response.expectedContentLength > Int64(entry.limit) {
                return false
            }
            entry.response = response
            if response.expectedContentLength > 0 {
                entry.buffer.reserveCapacity(Int(min(response.expectedContentLength, Int64(entry.limit))))
            }
            return true
        }
        if allowed {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
            finish(taskID: taskID, result: .failure(SubscriptionError.tooLarge))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskID = dataTask.taskIdentifier
        let exceeded = state.withLock { s -> Bool in
            guard let entry = s[taskID] else { return false }
            if entry.buffer.count + data.count > entry.limit {
                return true
            }
            entry.buffer.append(data)
            return false
        }
        if exceeded {
            dataTask.cancel()
            finish(taskID: taskID, result: .failure(SubscriptionError.tooLarge))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        if let error {
            finish(taskID: taskID, result: .failure(error))
            return
        }
        let outcome: (CheckedContinuation<(Data, URLResponse), Error>?, Result<(Data, URLResponse), Error>) = state.withLock { s in
            guard let entry = s.removeValue(forKey: taskID) else {
                return (nil, .failure(ApiError.invalidResponse))
            }
            let c = entry.continuation
            entry.continuation = nil
            guard let resp = entry.response else {
                entry.buffer = Data()
                return (c, .failure(ApiError.invalidResponse))
            }
            let data = entry.buffer
            entry.buffer = Data()
            entry.response = nil
            return (c, .success((data, resp)))
        }
        outcome.0?.resume(with: outcome.1)
    }
}

@MainActor
public final class ApiClient {
    public static let shared = ApiClient()

    private let baseURL = "https://idrug.pw"
    private let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        ?? (Bundle.main.object(forInfoDictionaryKey: "IDrugRelease") as? String)
        ?? "1.1.2"

    public init() {}

    public func defaultHeaders(token: String? = nil, guestToken: String? = nil) throws -> [String: String] {
        let mode = UserDefaults.standard.object(forKey: "hwid") as? Int ?? 1
        guard let service = URL(string: baseURL) else { throw ApiError.invalidInput }
        let deviceHeaders = try ReleasePolicy.deviceHeaders(mode: mode, url: service) { try Vault.identity() }
        let model = "iPhone"
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVerStr = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        var headers: [String: String] = [
            "User-Agent": "iDrugConnections/\(appVersion) (iOS; \(model))",
            "X-Device-OS": "iOS",
            "X-Device-Model": model,
            "X-Ver-OS": osVerStr,
            "X-iDrug-Capabilities": "full-profiles-v1",
            "Cache-Control": "no-store",
            "Accept": "application/json"
        ]
        headers.merge(deviceHeaders) { _, value in value }
        if let token = token, !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }
        if let guest = guestToken, !guest.isEmpty {
            headers["X-iDrug-Guest-Token"] = guest
            headers["X-iDrug-Client"] = "ios"
        }
        return headers
    }

    func subscriptionRequest(url: URL, partnerHWID: Bool) throws -> URLRequest {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.host != nil else {
            throw ApiError.invalidInput
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let version = [os.majorVersion, os.minorVersion, os.patchVersion].map(String.init).joined(separator: ".")
        let mode = UserDefaults.standard.object(forKey: "hwid") as? Int ?? 1
        var fields: [String: String]
        if (mode != 1 && mode != 2) || (!partnerHWID && !SubscriptionIdentity.trusted(url)) {
            fields = ["User-Agent": "iDrugConnections/\(appVersion) (iOS; private)"]
        } else {
            let identity = try Vault.identity()
            fields = SubscriptionIdentity.headers(url: url, installation: identity, os: version, partnerHWID: partnerHWID)
            if mode == 2 && fields["X-Hwid"] != nil {
                fields["X-Hwid"] = SubscriptionIdentity.scopedID(url, identity)
                fields["X-Device-Model"] = "iOS"
            }
        }
        for (k, v) in fields { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    func fetchSubscriptionBytes(url: URL, partnerHWID: Bool) async throws -> (Data, Usage?, String?, String?) {
        let request = try subscriptionRequest(url: url, partnerHWID: partnerHWID)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.bounded(request, limit: SubscriptionParser.maxImportBytes, cookies: false)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw ApiError.invalidResponse }
        let headers = ["X-iDrug-Error-Code", "X-iDrug-Sub-Status", "X-iDrug-Message"].compactMap { http.value(forHTTPHeaderField: $0) }
        if let message = SubscriptionIdentity.problem(headers: headers, data: data) {
            throw ApiError.networkError(message)
        }
        guard (200...299).contains(http.statusCode) else { throw ApiError.serverError(http.statusCode) }
        guard !data.isEmpty else { throw ApiError.invalidResponse }
        let usage = http.value(forHTTPHeaderField: "subscription-userinfo").map(Usage.init)
        let notice = SubscriptionNotice.text(
            announce: http.value(forHTTPHeaderField: "announce"),
            description: http.value(forHTTPHeaderField: "profile-description")
        )
        let title = SubscriptionNotice.title(http.value(forHTTPHeaderField: "profile-title"))
        return (data, usage, notice, title)
    }

    public func request(
        path: String,
        method: String = "GET",
        body: Data? = nil,
        contentType: String = "application/json",
        token: String? = nil,
        guestToken: String? = nil
    ) async throws -> Data {
        guard path.hasPrefix("/"),
              let url = URL(string: "\(baseURL)\(path)"),
              url.scheme == "https",
              url.host == "idrug.pw",
              url.user == nil,
              url.password == nil,
              url.port == nil else {
            throw ApiError.invalidInput
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = method
        let headers = try defaultHeaders(token: token, guestToken: guestToken)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if path.hasPrefix("/api/v1/support/") {
            req.setValue("ios", forHTTPHeaderField: "X-iDrug-Client")
            req.setValue("ios", forHTTPHeaderField: "X-iDrug-Channel")
            req.setValue("iDrug Connections", forHTTPHeaderField: "X-iDrug-Client-Name")
            req.setValue(appVersion, forHTTPHeaderField: "X-App-Version")
        }
        if body != nil {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }

        do {
            let (data, response) = try await Self.bounded(req, limit: 4 * 1024 * 1024, cookies: false)
            guard let http = response as? HTTPURLResponse else {
                throw ApiError.invalidResponse
            }
            if http.statusCode == 401 {
                throw ApiError.expired
            }
            guard (200...299).contains(http.statusCode) else {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let detail = (obj["detail"] as? String)
                        ?? (obj["message"] as? String)
                        ?? (obj["error"] as? String)
                    if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw ApiError.networkError("\(detail) (HTTP \(http.statusCode))")
                    }
                }
                throw ApiError.serverError(http.statusCode)
            }
            return data
        } catch let err as ApiError {
            throw err
        } catch let err as SubscriptionError {
            throw err
        } catch {
            try Task.checkCancellation()
            throw ApiError.networkError(error.localizedDescription)
        }
    }

    private nonisolated static func makeSessionPool(cookies: Bool) -> (session: URLSession, delegate: BoundedTransferDelegate) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = cookies
        config.httpMaximumConnectionsPerHost = 4
        let delegate = BoundedTransferDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        return (session, delegate)
    }

    private nonisolated static let noCookiePool = makeSessionPool(cookies: false)
    private nonisolated static let cookiePool = makeSessionPool(cookies: true)

    nonisolated static func bounded(_ req: URLRequest, limit: Int, cookies: Bool) async throws -> (Data, URLResponse) {
        var request = req
        if request.timeoutInterval <= 0 {
            request.timeoutInterval = 20
        }
        let pool = cookies ? cookiePool : noCookiePool
        let task = pool.session.dataTask(with: request)
        let taskID = task.taskIdentifier
        pool.delegate.register(taskID: taskID, limit: limit)

        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
            } catch {
                pool.delegate.cancel(taskID: taskID)
                task.cancel()
                throw error
            }
            return try await withCheckedThrowingContinuation { continuation in
                if pool.delegate.attach(taskID: taskID, continuation: continuation) {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            pool.delegate.cancel(taskID: taskID)
            task.cancel()
        }
    }

    // MARK: - Endpoints

    public func getProfile(token: String) async throws -> [String: Any] {
        let data = try await request(path: "/api/v1/me", token: token)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ApiError.invalidResponse
        }
        return json
    }

    public func getDevices(token: String) async throws -> [String: Any] {
        let data = try await request(path: "/api/v1/me/devices", token: token)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ApiError.invalidResponse
        }
        return json
    }

    public func deleteDevice(id: String, token: String) async throws {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else {
            throw ApiError.invalidInput
        }
        _ = try await request(path: "/api/v1/me/devices/\(id)", method: "DELETE", token: token)
    }

    public func getReferrals(token: String) async throws -> [String: Any] {
        let data = try await request(path: "/api/v1/referrals", token: token)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func validatePromo(duration: UInt32, code: String, token: String?) async throws -> PromoQuote {
        let body = try JSONSerialization.data(withJSONObject: ["duration": duration, "code": code])
        let data = try await request(path: "/api/promos/validate", method: "POST", body: body, token: token)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let p = json["promo"] as? [String: Any],
              let finalPrice = (p["final_price_rub"] as? NSNumber)?.uint64Value,
              let discount = (p["discount_rub"] as? NSNumber)?.uint64Value,
              let bonusDays = (p["bonus_days"] as? NSNumber)?.uint64Value else {
            throw ApiError.invalidResponse
        }
        return PromoQuote(code: code, duration: duration, finalPriceRub: finalPrice, discountRub: discount, bonusDays: bonusDays)
    }

    #if IDRUG_SIDELOAD
    public func createPayment(duration: UInt32, promoCode: String, token: String?) async throws -> URL {
        guard let token, !token.isEmpty else { throw ApiError.loginRequired }
        var components = URLComponents()
        var items = [
            URLQueryItem(name: "location", value: "vless_bundle"),
            URLQueryItem(name: "duration", value: String(duration)),
            URLQueryItem(name: "source", value: "web")
        ]
        let trimmedPromo = promoCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPromo.isEmpty {
            items.append(URLQueryItem(name: "promo_code", value: trimmedPromo))
        }
        components.queryItems = items
        let body = Data((components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let data = try await request(
            path: "/api/pay",
            method: "POST",
            body: body,
            contentType: "application/x-www-form-urlencoded;charset=UTF-8",
            token: token
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawURL = (json["payment_url"] as? String) ?? (json["paymentUrl"] as? String),
              let url = ReleasePolicy.paymentURL(rawURL) else {
            throw ApiError.invalidResponse
        }
        return url
    }

    #endif

    nonisolated private static func geoAsset(_ name: String, limit: Int) async throws -> Data {
        let base = URL(string: "https://idrug.pw/api/v1/routing/incy-direct/")!
        var request = URLRequest(url: base.appendingPathComponent(name), timeoutInterval: 25)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await bounded(request, limit: limit, cookies: false)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw ApiError.invalidResponse }
        guard http.statusCode == 200 else { throw ApiError.serverError(http.statusCode) }
        return data
    }

    nonisolated private static func geoHash(_ name: String) async throws -> String {
        let data = try await geoAsset(name + ".sha256", limit: 256)
        guard let raw = String(data: data, encoding: .ascii),
              let hash = raw.split(whereSeparator: \.isWhitespace).first.map(String.init),
              hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { throw SubscriptionError.invalid }
        return hash.lowercased()
    }

    nonisolated static func fetchGeo() async throws -> (count: Int, changed: Bool) {
        async let ipDigest = geoHash("geoip.dat")
        async let siteDigest = geoHash("geosite.dat")
        let (ipHash, siteHash) = try await (ipDigest, siteDigest)
        let currentCount = try await ProfileWork.shared.perform { () throws -> Int? in
            try Task.checkCancellation()
            guard let old = SmartGeo.cached(), old.ipHash == ipHash, old.siteHash == siteHash else { return nil }
            return old.count
        }
        if let currentCount { return (currentCount, false) }
        try Task.checkCancellation()
        let downloads = try await downloadGeo()
        let count = try await ProfileWork.shared.saveGeo(consume downloads, ipHash: ipHash, siteHash: siteHash)
        return (count, true)
    }

    // End both child tasks before the index and binary plist are built.
    nonisolated private static func downloadGeo() async throws -> GeoDownloads {
        async let ipDownload = geoAsset("geoip.dat", limit: 4 * 1024 * 1024)
        async let siteDownload = geoAsset("geosite.dat", limit: 4 * 1024 * 1024)
        return try await GeoDownloads(ip: ipDownload, site: siteDownload)
    }

    // MARK: - Support

    public func getSupportGuestSession(previous: String?) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [:])
        let data = try await request(path: "/api/v1/support/guest-session", method: "POST", body: body, guestToken: previous)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty else {
            throw ApiError.invalidResponse
        }
        return token
    }

    private func supportJSON(_ path: String, _ token: String?, _ guest: String?, body: [String: String]? = nil) async throws -> ObjectMap {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let data = try await request(path: "/api/v1/support/" + path, method: body == nil ? "GET" : "POST", body: payload, token: token, guestToken: guest)
        if data.isEmpty && body != nil { return [:] }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? ObjectMap else { throw ApiError.invalidResponse }
        return json
    }

    func conversation(_ token: String?, _ guest: String?) async throws -> SupportTicket? {
        do {
            let obj = try await supportJSON("conversation", token, guest)
            if obj["conversation"] is NSNull { return nil }
            return SupportPayload.ticket(obj)
        } catch ApiError.serverError(404) {
            let obj = try await supportJSON("tickets", token, guest)
            let rows = obj["tickets"] as? [ObjectMap] ?? []
            guard let active = rows.lazy.compactMap(SupportPayload.ticket).first(where: { $0.status == "open" }) else { return nil }
            let full = try await supportJSON("tickets/\(active.id)?after_id=0", token, guest)
            return SupportPayload.ticket(full) ?? active
        }
    }

    func send(_ text: String, category: String, token: String?, guest: String?, current: UInt64?) async throws -> SupportTicket? {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4000).contains(message.unicodeScalars.count) else { throw ApiError.invalidInput }
        let body = ["message": message, "category": category]
        let reply: ObjectMap
        do {
            reply = try await supportJSON("messages", token, guest, body: body)
        } catch ApiError.serverError(404) {
            if let current {
                reply = try await supportJSON("tickets/\(current)/messages", token, guest, body: ["message": message])
            } else {
                reply = try await supportJSON("tickets", token, guest, body: body)
            }
        }
        guard let result = SupportPayload.ticket(reply), !result.messages.isEmpty else { return nil }
        return result
    }
}

private struct GeoDownloads: Sendable {
    let ip: Data
    let site: Data
}

private extension ProfileWork {
    // Keep conversion and cache replacement on the same actor without a suspension point.
    func saveGeo(_ files: consuming GeoDownloads, ipHash: String, siteHash: String) throws -> Int {
        // Only the native output needs to survive into indexing and serialization.
        let decoded = try autoreleasepool { [files = consume files] in
            try Task.checkCancellation()
            try SmartGeo.verify(files.ip, digest: ipHash)
            try SmartGeo.verify(files.site, digest: siteHash)
            try Task.checkCancellation()
            var size: Int32 = 0
            let pointer = files.ip.withUnsafeBytes { a in
                files.site.withUnsafeBytes { b in
                    DrugGeoTables(a.baseAddress, Int32(a.count), b.baseAddress, Int32(b.count), &size)
                }
            }
            guard let pointer, size > 0 else { throw SubscriptionError.invalid }
            return Data(bytesNoCopy: pointer, count: Int(size), deallocator: .free)
        }
        return try perform {
            try Task.checkCancellation()
            let snapshot = try autoreleasepool {
                try SmartGeo.Asset(ipHash: ipHash, siteHash: siteHash, json: decoded)
            }
            try Task.checkCancellation()
            try SmartGeo.save(snapshot)
            return snapshot.count
        }
    }
}
