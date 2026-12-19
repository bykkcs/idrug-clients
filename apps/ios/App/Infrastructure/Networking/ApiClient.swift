import Foundation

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

@MainActor
public final class ApiClient {
    public static let shared = ApiClient()

    private let baseURL = "https://idrug.pw"
    private let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        ?? (Bundle.main.object(forInfoDictionaryKey: "IDrugRelease") as? String)
        ?? "1.1.2"

    public init() {}

    public func defaultHeaders(token: String? = nil, guestToken: String? = nil) throws -> [String: String] {
        let deviceId = try Vault.identity()
        let model = "iPhone"
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVerStr = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        var headers: [String: String] = [
            "User-Agent": "iDrugConnections/\(appVersion) (iOS; \(model))",
            "X-Hwid": deviceId,
            "X-iDRUG-Device-ID": deviceId,
            "X-Device-Id": deviceId,
            "X-Device-OS": "iOS",
            "X-Device-Model": model,
            "X-Ver-OS": osVerStr,
            "X-iDrug-Capabilities": "full-profiles-v1",
            "Cache-Control": "no-store",
            "Accept": "application/json"
        ]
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
        if mode == 0 || (!partnerHWID && !SubscriptionIdentity.trusted(url)) {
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
                // Preserve status even when a server supplies a JSON error body.
                // Support uses 404 to select its older tickets endpoint.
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
        guard let quote = AccountResponse.quote(data, duration: duration, code: code) else {
            throw ApiError.invalidResponse
        }
        return quote
    }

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
        let body = Data((components.percentEncodedQuery ?? "").utf8)
        let data = try await request(
            path: "/api/pay",
            method: "POST",
            body: body,
            contentType: "application/x-www-form-urlencoded;charset=UTF-8",
            token: token
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawURL = (json["payment_url"] as? String) ?? (json["paymentUrl"] as? String),
              let url = AccountResponse.webURL(rawURL) else {
            throw ApiError.invalidResponse
        }
        return url
    }
}
