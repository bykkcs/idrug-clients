import Foundation
import Network
import AppKit

@MainActor
public final class AccountManager: ObservableObject {
    public static let shared = AccountManager()
    
    private var jwt: String?
    private var userId: String?
    private var cachedProfile: [String: Any]?
    private var listener: NWListener?
    
    public init() {
        self.jwt = Store.shared.getString("jwt")
        self.userId = Store.shared.getString("userId")
        self.cachedProfile = Store.shared.get("profile") as? [String: Any]
    }
    
    public var isSignedIn: Bool {
        jwt != nil && !(jwt?.isEmpty ?? true)
    }
    
    public var currentToken: String? {
        jwt
    }
    
    public var currentProfile: [String: Any] {
        cachedProfile ?? [:]
    }
    
    public func gamingProfile() throws -> Profile {
        guard isSignedIn else { throw ApiError.loginRequired }
        let prof = currentProfile
        var rawAwg = prof["gaming_profile"] as? String
            ?? prof["awg_config"] as? String
        if rawAwg == nil, let sub = prof["subscription"] as? [String: Any] {
            rawAwg = sub["awg_config"] as? String
        }
        if rawAwg == nil {
            rawAwg = Store.shared.getString("awgConfig")
        }
        guard let text = rawAwg, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ApiError.invalidResponse
        }
        guard let data = text.data(using: .utf8) else { throw ApiError.invalidResponse }
        let batch = try SubscriptionParser.parseSubscription(data: data)
        guard let profile = batch.profiles.first, case .awg = profile else {
            throw ApiError.invalidResponse
        }
        return profile
    }
    
    public func refresh() async throws -> [String: Any] {
        guard let token = currentToken else { throw ApiError.loginRequired }
        let profile = try await ApiClient.shared.getProfile(token: token)
        
        self.cachedProfile = profile
        Store.shared.set("profile", value: profile)
        
        // Refresh official subscription if available
        if let sub = profile["subscription"] as? [String: Any],
           let subUrl = sub["subscription_url"] as? String, !subUrl.isEmpty {
            Store.shared.set("subscriptionUrl", value: subUrl)
            if let url = URL(string: subUrl) {
                do {
                    let data = try await ApiClient.shared.fetchSubscriptionBytes(url: url, isOfficial: true)
                    try ProfileLibrary.shared.addSource(
                        name: "iDRUG",
                        kind: .official,
                        url: subUrl,
                        owner: userId,
                        rawBytes: data
                    )
                } catch {
                    print("[Account] Failed to fetch official subscription: \(error)")
                }
            }
        }
        
        return profile
    }
    
    public func logout() async {
        self.jwt = nil
        self.userId = nil
        self.cachedProfile = nil
        Store.shared.remove(["jwt", "userId", "profile", "subscriptionUrl", "configsRaw", "selectedVlessRaw", "vlessRaw", "vlessProfile", "awgConfig"])
        
        ProfileLibrary.shared.removeOfficialSource()
    }
    
    // MARK: - Deep Link Handler
    
    public func handleAuthUrl(_ url: URL) async {
        guard let urlComps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = urlComps.queryItems else { return }
        var fields: [String: String] = [:]
        for item in queryItems {
            fields[item.name] = item.value
        }
        guard let token = fields["jwt"], let uid = fields["id"] else { return }
        do {
            let profile = try await ApiClient.shared.getProfile(token: token)
            self.jwt = token
            self.userId = uid
            self.cachedProfile = profile
            Store.shared.setMany([
                "jwt": token,
                "userId": uid,
                "profile": profile
            ])
            _ = try? await self.refresh()
        } catch {
            print("[Account] Failed to handle auth URL: \(error)")
        }
    }
    
    // MARK: - OAuth Loopback Login Flow
    
    public func startLoginFlow() async throws {
        // Generate random state nonce
        var randomBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        let nonce = Data(randomBytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        
        // Setup local NWListener strictly bound to loopback interface
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        
        let resumed = AtomicFlag()
        let authHandled = AtomicFlag()
        let deviceId = Store.shared.getString("deviceId") ?? Store.getMachineHWID()
        
        return try await withCheckedThrowingContinuation { continuation in
            // Enforce 120s timeout on OAuth callback listener
            DispatchQueue.global().asyncAfter(deadline: .now() + 120.0) {
                if resumed.testAndSet() {
                    listener.cancel()
                    continuation.resume(throwing: ApiError.networkError("Время ожидания авторизации истекло (таймаут 120 сек)"))
                }
            }
            
            listener.stateUpdateHandler = { state in
                if case .ready = state {
                    guard let port = listener.port?.rawValue else { return }
                    let callbackUrl = "http://127.0.0.1:\(port)/auth?state=\(nonce)"
                    var loginUrlComps = URLComponents(string: "https://idrug.pw/login")!
                    loginUrlComps.queryItems = [
                        URLQueryItem(name: "redirect", value: callbackUrl),
                        URLQueryItem(name: "hwid", value: deviceId),
                        URLQueryItem(name: "device_id", value: deviceId),
                        URLQueryItem(name: "device_os", value: "macOS"),
                        URLQueryItem(name: "platform", value: "macos"),
                        URLQueryItem(name: "client", value: "desktop")
                    ]
                    
                    if let targetUrl = loginUrlComps.url {
                        DispatchQueue.main.async {
                            NSWorkspace.shared.open(targetUrl)
                        }
                    }
                } else if case .failed(let err) = state {
                    if resumed.testAndSet() {
                        continuation.resume(throwing: err)
                    }
                }
            }
            
            listener.newConnectionHandler = { connection in
                guard authHandled.testAndSet() else {
                    // Reject subsequent connections
                    connection.cancel()
                    return
                }
                
                connection.start(queue: .global())
                Self.readRequest(connection: connection) { rawData in
                    guard let rawData = rawData else {
                        connection.cancel()
                        return
                    }
                    
                    // Check if browser attempted TLS handshake (HTTPS upgrade)
                    if rawData.first == 0x16 {
                        // Immediately close TLS probe so browser falls back to HTTP without delay
                        connection.cancel()
                        return
                    }
                    
                    guard let reqStr = String(data: rawData, encoding: .utf8) else {
                        connection.cancel()
                        return
                    }
                    
                    let lines = reqStr.components(separatedBy: "\r\n")
                    guard let reqLine = lines.first else {
                        connection.cancel()
                        return
                    }
                    
                    // Handle CORS / Private Network Access preflight OPTIONS request
                    if reqLine.hasPrefix("OPTIONS") {
                        Self.respondOptions(connection: connection)
                        return
                    }
                    
                    guard reqLine.hasPrefix("GET /auth") else {
                        Self.respondAndClose(connection: connection, success: false, query: "")
                        return
                    }
                    
                    let parts = reqLine.components(separatedBy: " ")
                    guard parts.count >= 2 else {
                        Self.respondAndClose(connection: connection, success: false, query: "")
                        return
                    }
                    let pathPart = parts[1]
                    guard let urlComps = URLComponents(string: "http://127.0.0.1\(pathPart)"),
                          let queryItems = urlComps.queryItems else {
                        Self.respondAndClose(connection: connection, success: false, query: "")
                        return
                    }
                    
                    var fields: [String: String] = [:]
                    for item in queryItems {
                        fields[item.name] = item.value
                    }
                    
                    let queryStr = urlComps.query ?? ""
                    
                    guard fields["state"] == nonce,
                          let token = fields["jwt"],
                          let uid = fields["id"] else {
                        Self.respondAndClose(connection: connection, success: false, query: queryStr)
                        return
                    }
                    
                    // Respond with styled confirmation page and trigger deep link
                    Self.respondAndClose(connection: connection, success: true, query: queryStr)
                    
                    // Give the browser time to finish reading before stopping listener
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
                        listener.cancel()
                    }
                    
                    Task { @MainActor in
                        do {
                            let profile = try await ApiClient.shared.getProfile(token: token)
                            AccountManager.shared.jwt = token
                            AccountManager.shared.userId = uid
                            AccountManager.shared.cachedProfile = profile
                            Store.shared.setMany([
                                "jwt": token,
                                "userId": uid,
                                "profile": profile
                            ])
                            _ = try? await AccountManager.shared.refresh()
                            if resumed.testAndSet() {
                                continuation.resume()
                            }
                        } catch {
                            if resumed.testAndSet() {
                                continuation.resume(throwing: error)
                            }
                        }
                    }
                }
            }
            
            listener.start(queue: .global())
        }
    }
    
    // MARK: - Loopback Network Helpers
    
    private nonisolated static func readRequest(connection: NWConnection, accumulated: Data = Data(), completion: @escaping @Sendable (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, isComplete, error in
            guard let data = data, error == nil else {
                completion(accumulated.isEmpty ? nil : accumulated)
                return
            }
            var current = accumulated
            current.append(data)
            
            if current.first == 0x16 {
                completion(current)
                return
            }
            
            if current.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) != nil || isComplete {
                completion(current)
            } else {
                readRequest(connection: connection, accumulated: current, completion: completion)
            }
        }
    }
    
    private nonisolated static func respondOptions(connection: NWConnection) {
        let resp = "HTTP/1.1 200 OK\r\n" +
            "Access-Control-Allow-Origin: *\r\n" +
            "Access-Control-Allow-Methods: GET, OPTIONS\r\n" +
            "Access-Control-Allow-Headers: *\r\n" +
            "Access-Control-Allow-Private-Network: true\r\n" +
            "Access-Control-Max-Age: 86400\r\n" +
            "Content-Length: 0\r\n" +
            "Connection: close\r\n\r\n"
        connection.send(content: resp.data(using: .utf8), completion: .contentProcessed({ _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                connection.cancel()
            }
        }))
    }
    
    private nonisolated static func respondAndClose(connection: NWConnection, success: Bool, query: String) {
        let msg = success ? "Вход выполнен" : "Ошибка авторизации"
        let subMsg = success ? "Возвращаемся в приложение iDRUG Connections..." : "Не удалось завершить вход. Попробуйте снова."
        let queryPart = query.isEmpty ? "" : "?\(query)"
        let deepLink = "idrug://auth\(queryPart)"
        
        let html = """
        <!doctype html>
        <html lang="ru">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>iDRUG Connections</title>
          <style>
            body { margin: 0; padding: 0; background: #121318; color: #e3e2ea; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; display: flex; align-items: center; justify-content: center; height: 100vh; }
            .card { background: #1a1b21; border: 1px solid #303036; border-radius: 20px; padding: 40px; text-align: center; max-width: 420px; box-shadow: 0 16px 32px rgba(0,0,0,0.4); }
            .icon { width: 56px; height: 56px; border-radius: 28px; background: \(success ? "#4f378b" : "#93000a"); color: \(success ? "#d0bcff" : "#ffdad6"); display: inline-flex; align-items: center; justify-content: center; font-size: 26px; font-weight: bold; margin-bottom: 20px; }
            h2 { margin: 0 0 10px; font-size: 22px; font-weight: 600; }
            p { color: #c4c5d0; font-size: 14px; line-height: 1.5; margin: 0 0 24px; }
            a.btn { display: inline-block; background: #d0bcff; color: #381e72; padding: 12px 28px; border-radius: 12px; font-weight: 600; text-decoration: none; font-size: 14px; }
          </style>
        </head>
        <body>
          <div class="card">
            <div class="icon">\(success ? "✓" : "!")</div>
            <h2>\(msg)</h2>
            <p>\(subMsg)</p>
            \(success ? "<a class=\"btn\" href=\"\(deepLink)\">Открыть iDRUG Connections</a>" : "")
          </div>
          \(success ? "<script>window.location.href = \"\(deepLink)\"; setTimeout(function(){ window.close(); }, 2000);</script>" : "")
        </body>
        </html>
        """
        
        let header = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/html; charset=utf-8\r\n" +
            "Content-Length: \(html.utf8.count)\r\n" +
            "Access-Control-Allow-Origin: *\r\n" +
            "Access-Control-Allow-Methods: GET, OPTIONS\r\n" +
            "Access-Control-Allow-Headers: *\r\n" +
            "Access-Control-Allow-Private-Network: true\r\n" +
            "Cache-Control: no-store, no-cache, must-revalidate\r\n" +
            "Connection: close\r\n\r\n"
        
        let fullResp = header + html
        connection.send(content: fullResp.data(using: .utf8), completion: .contentProcessed({ _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                connection.cancel()
            }
        }))
    }
}
