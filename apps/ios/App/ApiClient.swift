import Foundation
import CryptoKit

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
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config, delegate: SafeSubscriptionRedirectDelegate(), delegateQueue: nil)
    }

    public func defaultHeaders(token: String? = nil, guestToken: String? = nil) throws -> [String: String] {
        let deviceId = try Vault.identity()
        let model = "iPhone"
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVerStr = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        var headers: [String: String] = [
            "User-Agent": "iDrugConnections/1.0.0 (iOS; \(model))",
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

    private final class SafeSubscriptionRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let original = task.originalRequest?.url, let next = request.url,
                  next.scheme == "https", original.host == next.host, original.port == next.port
            else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    func subscriptionRequest(url: URL, partnerHWID: Bool) throws -> URLRequest {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.host != nil else { throw ApiError.invalidInput }
        var request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:25)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let version = [os.majorVersion,os.minorVersion,os.patchVersion].map(String.init).joined(separator:".")
        let mode = UserDefaults.standard.object(forKey:"hwid") as? Int ?? 1
        let identity = try Vault.identity()
        var fields = SubscriptionIdentity.headers(url:url,installation:identity,os:version,partnerHWID:partnerHWID)
        if mode == 0 { fields = ["User-Agent":"iDrugConnections/1.0.0 (iOS; private)"] }
        else if mode == 2 && fields["X-Hwid"] != nil {
            fields["X-Hwid"] = SubscriptionIdentity.scopedID(url,identity)
            fields["X-Device-Model"] = "iOS"
        }
        for (k,v) in fields { request.setValue(v,forHTTPHeaderField:k) }
        request.setValue("application/json, text/plain, */*",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        return request
    }

    func fetchSubscriptionBytes(url: URL, partnerHWID: Bool) async throws -> (Data, Usage?) {
        let request = try subscriptionRequest(url:url,partnerHWID:partnerHWID)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let subSession = URLSession(configuration:config,delegate:SafeSubscriptionRedirectDelegate(),delegateQueue:nil)
        defer { subSession.invalidateAndCancel() }
        let (data, response) = try await Self.bounded(subSession,request,limit:SubscriptionParser.maxImportBytes)
        guard let http = response as? HTTPURLResponse else { throw ApiError.invalidResponse }
        let headers = ["X-iDrug-Error-Code","X-iDrug-Sub-Status","X-iDrug-Message"].compactMap { http.value(forHTTPHeaderField:$0) }
        if let message = SubscriptionIdentity.problem(headers:headers,data:data) { throw ApiError.networkError(message) }
        guard (200...299).contains(http.statusCode) else { throw ApiError.serverError(http.statusCode) }
        guard !data.isEmpty else { throw ApiError.invalidResponse }
        return (data,http.value(forHTTPHeaderField:"subscription-userinfo").map(Usage.init))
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
        let headers = try defaultHeaders(token: token, guestToken: guestToken)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if body != nil {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }

        do {
            let (data, response) = try await Self.bounded(session,req,limit:4*1024*1024)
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
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else { throw ApiError.invalidInput }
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
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else { throw ApiError.invalidInput }
        let enc = id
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
            "source=ios"
        ]
        if !promoCode.isEmpty {
            params.append("promo_code=\(promoCode.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? promoCode)")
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
              let url = URL(string: rawUrl), url.scheme == "https", url.host != nil else {
            throw ApiError.invalidResponse
        }
        return url
    }

    nonisolated private static func bounded(_ client: URLSession, _ req: URLRequest, limit: Int) async throws -> (Data,URLResponse) {
        let (stream,response) = try await client.bytes(for:req)
        guard response.expectedContentLength <= Int64(limit) else {
            stream.task.cancel()
            throw SubscriptionError.tooLarge
        }
        var data = Data()
        data.reserveCapacity(Int(max(0,response.expectedContentLength)))
        for try await byte in stream {
            if data.count >= limit { stream.task.cancel(); throw SubscriptionError.tooLarge }
            data.append(byte)
        }
        return (data,response)
    }

    func syncRoutingRules() async throws {
        let prefs = UserDefaults.standard
        var req = URLRequest(url:URL(string:baseURL+"/api/v1/routing/rules")!)
        req.setValue("iDrugConnections/1.0.0 (iOS)",forHTTPHeaderField:"User-Agent")
        if let etag = prefs.string(forKey:"smartETag"), FileManager.default.fileExists(atPath:RoutingSet.cacheURL.path) {
            req.setValue(etag,forHTTPHeaderField:"If-None-Match")
        }
        let (data,response) = try await Self.bounded(session,req,limit:RoutingSet.maxBytes)
        guard let http = response as? HTTPURLResponse else { throw ApiError.invalidResponse }
        if http.statusCode == 304 {
            guard let digest = prefs.string(forKey:"smartHash"),
                  let cached = try? Data(contentsOf:RoutingSet.cacheURL),
                  SHA256.hash(data:cached).map({String(format:"%02x",$0)}).joined() == digest
            else { prefs.removeObject(forKey:"smartETag"); throw ApiError.invalidResponse }
            prefs.set(Date(),forKey:"smartDate")
            return
        }
        guard http.statusCode == 200, let hash = http.value(forHTTPHeaderField:"X-iDrug-Routing-SHA256")?.lowercased()
        else { throw ApiError.invalidResponse }
        let version = try await Task.detached {
            let set = try RoutingSet.checked(data,digest:hash)
            try data.write(to:RoutingSet.cacheURL,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            return set.version
        }.value
        prefs.set(hash,forKey:"smartHash")
        prefs.set(version,forKey:"smartVersion")
        prefs.set(http.value(forHTTPHeaderField:"ETag"),forKey:"smartETag")
        prefs.set(Date(),forKey:"smartDate")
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
