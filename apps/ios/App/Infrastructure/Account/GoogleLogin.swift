import FirebaseAnalytics
@preconcurrency import FirebaseAuth
import FirebaseCore
@preconcurrency import GoogleSignIn
import UIKit

@MainActor final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        if UserDefaults.standard.bool(forKey: "analytics") {
            Self.configureFirebaseIfNeeded()
        }
        return true
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        GIDSignIn.sharedInstance.handle(url)
    }

    static func configureFirebaseIfNeeded() {
        guard FirebaseApp.app() == nil,
              Bundle.main.url(forResource: "GoogleService-Info", withExtension: "plist") != nil else { return }
        FirebaseApp.configure()
        Analytics.setAnalyticsCollectionEnabled(UserDefaults.standard.bool(forKey: "analytics"))
    }

    static func changeAnalytics(_ enabled: Bool) {
        if enabled { configureFirebaseIfNeeded() }
        if FirebaseApp.app() != nil {
            Analytics.setAnalyticsCollectionEnabled(enabled)
        }
    }
}

extension Client {
    func renewFirebaseSessionToken() async throws -> String? {
        AppDelegate.configureFirebaseIfNeeded()
        guard let app = FirebaseApp.app(),
              let user = Auth.auth().currentUser else { return nil }
        let firebaseToken = try await user.getIDToken(forcingRefresh: true)
        let bundleId = app.options.bundleID
        let versionCode = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 16
        let body: [String: Any] = [
            "idToken": firebaseToken,
            "redirect": "ios",
            "platform": "ios",
            "packageName": bundleId,
            "versionCode": versionCode
        ]
        let data = try await ApiClient.shared.request(
            path: "/auth/firebase",
            method: "POST",
            body: JSONSerialization.data(withJSONObject: body)
        )
        // A malformed success response is not proof that the account is gone.
        // refresh(_:) clears the saved session when renewal returns nil.
        guard let jwt = SessionExchange.token(data) else { throw ApiError.invalidResponse }
        return jwt
    }

    func googleLogin() {
        guard !signedIn else { return }
        startGoogle(linkToken: nil)
    }

    func linkGoogle() {
        guard signedIn, !profile.links.google, let token = Vault.token, !token.isEmpty else { return }
        startGoogle(linkToken: token)
    }

    private func startGoogle(linkToken: String?) {
        guard !busy, !loginActive else { return }
        AppDelegate.configureFirebaseIfNeeded()
        guard let config = FirebaseApp.app()?.options,
              let id = config.clientID, !id.isEmpty else {
            record("Firebase: GoogleService-Info.plist не настроен или отсутствует CLIENT_ID")
            warning = String(localized: "Firebase не настроен в сборке. Проверьте GoogleService-Info.plist.")
            return
        }
        let actualBundleID = Bundle.main.bundleIdentifier ?? ""
        if actualBundleID != config.bundleID {
            record("Firebase: Bundle ID отличается от настроек сборки")
        }

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        guard let controller = keyWindow?.rootViewController else {
            record("Google Sign-In: не найден rootViewController")
            warning = String(localized: "Не удалось открыть окно Google. Повторите вход.")
            return
        }
        var presenter = controller
        while let next = presenter.presentedViewController { presenter = next }

        record("Google/Firebase: запуск входа")
        run {
            let google = GIDSignIn.sharedInstance
            google.configuration = GIDConfiguration(clientID: id)
            let result: GIDSignInResult
            do {
                result = try await google.signIn(withPresenting: presenter)
            } catch {
                let ns = error as NSError
                if ns.code == -5 {
                    self.record("Google Sign-In: отменено пользователем")
                    return
                }
                self.record("Google Sign-In: ошибка, код \(ns.code)")
                throw ApiError.networkError(String(localized: "Не удалось войти через Google. Проверьте подключение и повторите вход."))
            }
            guard let token = result.user.idToken?.tokenString, !token.isEmpty else {
                self.record("Google Sign-In: отсутствует idToken")
                google.signOut()
                throw ApiError.invalidResponse
            }
            self.record("Google Sign-In: токен получен, вход в Firebase")
            let credential = GoogleAuthProvider.credential(
                withIDToken: token,
                accessToken: result.user.accessToken.tokenString
            )
            var linked = false
            defer {
                if linkToken != nil && !linked { self.clearGoogle() }
            }
            do {
                if let linkToken {
                    guard self.signedIn, Vault.token == linkToken else { throw ApiError.stale }
                }
                let session = try await Auth.auth().signIn(with: credential)
                let firebase = try await session.user.getIDToken(forcingRefresh: true)
                self.record("Firebase Auth: токен получен, обмен с сервером iDrug")
                let versionCode = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 16
                var body: [String: Any] = [
                    "idToken": firebase,
                    "redirect": "ios",
                    "platform": "ios",
                    "packageName": config.bundleID,
                    "versionCode": versionCode
                ]
                if let linkToken {
                    guard self.signedIn, Vault.token == linkToken else { throw ApiError.stale }
                    body["linkExisting"] = true
                }
                let data = try await ApiClient.shared.request(
                    path: "/auth/firebase",
                    method: "POST",
                    body: JSONSerialization.data(withJSONObject: body),
                    token: linkToken
                )
                if let linkToken {
                    // Verify against the original session. Never adopt another account's JWT.
                    try await self.refreshLinkedAccounts(linkToken)
                    guard self.profile.links.google, let address = session.user.email,
                          self.profile.links.email.caseInsensitiveCompare(address) == .orderedSame else {
                        throw ApiError.networkError(String(localized: "Привязка Google не подтверждена. Проверьте профиль."))
                    }
                    linked = true
                    return
                }
                guard let jwt = SessionExchange.token(data) else {
                    self.record("Backend /auth/firebase: ответ без JWT")
                    throw ApiError.invalidResponse
                }
                try await self.refresh(jwt)
                if !self.profile.links.google {
                    var next = self.profile
                    next.links.google = true
                    self.applyProfile(next)
                }
                self.record("Firebase: вход в аккаунт iDrug выполнен")
            } catch {
                if !self.signedIn { self.clearGoogle() }
                // SDK descriptions can contain account data or a callback URL.
                self.record("Firebase: ошибка, код \((error as NSError).code)")
                if error is ApiError || error is SubscriptionError || error is CancellationError { throw error }
                throw ApiError.networkError(String(localized: "Не удалось войти через Google. Проверьте подключение и повторите вход."))
            }
        }
    }

    func googleCallback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased().hasPrefix("com.googleusercontent.apps.") == true else { return false }
        AppDelegate.configureFirebaseIfNeeded()
        guard let id = FirebaseApp.app()?.options.clientID,
              let scheme = url.scheme?.lowercased(),
              scheme == id.split(separator: ".").reversed().joined(separator: ".").lowercased() else {
            return false
        }
        return GIDSignIn.sharedInstance.handle(url)
    }

    func clearGoogle() {
        // A restored login can be signed out before any Google UI has been shown.
        AppDelegate.configureFirebaseIfNeeded()
        if FirebaseApp.app() != nil {
            GIDSignIn.sharedInstance.signOut()
            try? Auth.auth().signOut()
        }
    }
}
