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
    private let session: URLSession
    
    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }
    
    public func defaultHeaders(token: String? = nil, guestToken: String? = nil) -> [String: String] {
        let deviceId = Store.shared.getString("deviceId") ?? Store.getMachineHWID()
        let model = Store.getMachineModel()
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVerStr = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        
        var headers: [String: String] = [
            "User-Agent": "iDrugConnections/0.1 (macOS; \(model))",
            "X-Hwid": deviceId,
            "X-iDRUG-Device-ID": deviceId,
            "X-Device-Id": deviceId,
            "X-Device-OS": "macOS",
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
            headers["X-iDrug-Client"] = "desktop"
        }
        return headers
    }
    
    nonisolated public static func isTrustedOrigin(url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return host == "idrug.pw" || host.hasSuffix(".idrug.pw") || host == "api.idrug.pw"
    }
    
    private final class SafeSubscriptionRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let originalURL = task.originalRequest?.url,
                  let redirectURL = request.url else {
                completionHandler(request)
                return
            }
            
            var safeRequest = request
            // If cross-host redirect or redirecting away from trusted origin, strip sensitive tokens
            if originalURL.host?.lowercased() != redirectURL.host?.lowercased() || !ApiClient.isTrustedOrigin(url: redirectURL) {
                safeRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                safeRequest.setValue(nil, forHTTPHeaderField: "X-Hwid")
                safeRequest.setValue(nil, forHTTPHeaderField: "X-iDRUG-Device-ID")
                safeRequest.setValue(nil, forHTTPHeaderField: "X-Device-Id")
                safeRequest.setValue(nil, forHTTPHeaderField: "X-iDrug-Guest-Token")
            }
            completionHandler(safeRequest)
        }
    }
    
    public func fetchSubscriptionBytes(url: URL, isOfficial: Bool = false) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 25
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("iDRUG-Client/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        
        // Strictly protect user credentials: JWT and HWID are only attached for official trusted endpoints
        if isOfficial && Self.isTrustedOrigin(url: url) {
            let token = AccountManager.shared.currentToken
            let headers = defaultHeaders(token: token)
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        
        let subSession = URLSession(configuration: .ephemeral, delegate: SafeSubscriptionRedirectDelegate(), delegateQueue: nil)
        defer { subSession.invalidateAndCancel() }
        
        do {
            let (data, response) = try await subSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw ApiError.invalidResponse
            }
            if (200...299).contains(http.statusCode) {
                if let bodyStr = String(data: data, encoding: .utf8) {
                    let lower = bodyStr.lowercased()
                    if lower.contains("hwid_required") || lower.contains("hwid_limit") || lower.contains("нужен клиент с поддержкой hwid") {
                        throw ApiError.serverError(http.statusCode)
                    }
                }
                return data
            }
            if http.statusCode == 401 {
                throw ApiError.expired
            }
            throw ApiError.serverError(http.statusCode)
        } catch let err as ApiError {
            throw err
        } catch {
            throw ApiError.networkError(error.localizedDescription)
        }
    }
    
    public func request(
        path: String,
        method: String = "GET",
        body: Data? = nil,
        contentType: String = "application/json",
        token: String? = nil,
        guestToken: String? = nil
    ) async throws -> Data {
        guard let url = URL(string: "\(baseURL)\(path)") else {
            throw ApiError.invalidInput
        }
        
        var req = URLRequest(url: url)
        req.httpMethod = method
        let headers = defaultHeaders(token: token, guestToken: guestToken)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if body != nil {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw ApiError.invalidResponse
            }
            if http.statusCode == 401 {
                throw ApiError.expired
            }
            guard (200...299).contains(http.statusCode) else {
                throw ApiError.serverError(http.statusCode)
            }
            return data
        } catch let err as ApiError {
            throw err
        } catch {
            throw ApiError.networkError(error.localizedDescription)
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
        _ = try await request(path: "/api/v1/me/devices/\(id)", method: "DELETE", token: token)
    }
    
    public func getFamily(token: String) async throws -> [String: Any] {
        let data = try await request(path: "/api/v1/family", token: token)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    
    public func inviteFamily(token: String) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: [:])
        let data = try await request(path: "/api/v1/family/invites", method: "POST", body: body, token: token)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    
    public func removeFamily(id: String, token: String) async throws {
        guard let enc = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return }
        _ = try await request(path: "/api/v1/family/members/\(enc)", method: "DELETE", token: token)
    }
    
    public func leaveFamily(token: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: [:])
        _ = try await request(path: "/api/v1/family/leave", method: "POST", body: body, token: token)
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
    
    public func createPayment(duration: UInt32, promoCode: String, token: String?) async throws -> URL {
        var params = [
            "location=vless_bundle",
            "duration=\(duration)",
            "source=macos"
        ]
        if !promoCode.isEmpty {
            params.append("promo_code=\(promoCode.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? promoCode)")
        }
        let formBody = params.joined(separator: "&").data(using: .utf8)
        let data = try await request(
            path: "/api/pay",
            method: "POST",
            body: formBody,
            contentType: "application/x-www-form-urlencoded;charset=UTF-8",
            token: token
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawUrl = (json["payment_url"] as? String) ?? (json["paymentUrl"] as? String),
              let url = URL(string: rawUrl) else {
            throw ApiError.invalidResponse
        }
        return url
    }
    
    public func getRoutingRules() async throws -> SmartRules {
        let data = try await request(path: "/api/v1/routing/rules")
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxyCurrent = json["proxyCurrent"] as? [String: Any] else {
            throw ApiError.invalidResponse
        }
        let suffixes = (proxyCurrent["domainSuffixes"] as? [String]) ?? []
        let keywords = (proxyCurrent["domainKeywords"] as? [String]) ?? []
        let ipv4 = (proxyCurrent["ipv4Cidrs"] as? [String]) ?? []
        let ipv6 = (proxyCurrent["ipv6Cidrs"] as? [String]) ?? []
        return SmartRules(domainSuffixes: suffixes, domainKeywords: keywords, ipv4Cidrs: ipv4, ipv6Cidrs: ipv6)
    }
    
    // MARK: - Support
    
    public func getSupportGuestSession() async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [:])
        let data = try await request(path: "/api/v1/support/guest-session", method: "POST", body: body)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty else {
            throw ApiError.invalidResponse
        }
        return token
    }
    
    public func getSupportConversation(token: String?, guestToken: String?) async throws -> SupportTicket? {
        let data = try await request(path: "/api/v1/support/conversation", token: token, guestToken: guestToken)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parseTicket(json["conversation"] as? [String: Any])
    }
    
    public func sendSupportMessage(message: String, category: String, token: String?, guestToken: String?) async throws -> SupportTicket {
        let body = try JSONSerialization.data(withJSONObject: ["message": message, "category": category])
        let data = try await request(path: "/api/v1/support/messages", method: "POST", body: body, token: token, guestToken: guestToken)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ticket = parseTicket(json["conversation"] as? [String: Any]) else {
            throw ApiError.invalidResponse
        }
        return ticket
    }
    
    public func closeSupportConversation(token: String?, guestToken: String?) async throws {
        let body = try JSONSerialization.data(withJSONObject: [:])
        _ = try await request(path: "/api/v1/support/conversation/close", method: "POST", body: body, token: token, guestToken: guestToken)
    }
    
    private func parseTicket(_ dict: [String: Any]?) -> SupportTicket? {
        guard let dict = dict,
              let id = (dict["id"] as? NSNumber)?.uint64Value else { return nil }
        let status = dict["status"] as? String ?? ""
        let category = dict["category"] as? String ?? ""
        var messages: [ChatMessage] = []
        if let msgArr = dict["messages"] as? [[String: Any]] {
            for m in msgArr {
                if let mid = (m["id"] as? NSNumber)?.uint64Value {
                    let sender = m["sender"] as? String ?? ""
                    let body = m["body"] as? String ?? ""
                    let created = m["created_at"] as? String ?? ""
                    messages.append(ChatMessage(id: mid, sender: sender, body: body, createdAt: created))
                }
            }
        }
        return SupportTicket(id: id, status: status, category: category, messages: messages)
    }
}
