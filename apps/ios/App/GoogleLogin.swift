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
        if Bundle.main.url(forResource: "GoogleService-Info", withExtension: "plist") != nil {
            FirebaseApp.configure()
            Analytics.setAnalyticsCollectionEnabled(UserDefaults.standard.bool(forKey: "analytics"))
        }
        return true
    }

    static func changeAnalytics(_ enabled: Bool) {
        if FirebaseApp.app() != nil {
            Analytics.setAnalyticsCollectionEnabled(enabled)
        }
    }
}

extension Client {
    func renewFirebaseSessionToken() async throws -> String? {
        guard let app = FirebaseApp.app(),
              let user = Auth.auth().currentUser else { return nil }
        let firebaseToken = try await user.getIDToken(forcingRefresh: true)
        let bundleId = app.options.bundleID
        let versionCode = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 7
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
        return SessionExchange.token(data)
    }

    func googleLogin() {
        guard !busy, !loginActive else { return }
        guard let config = FirebaseApp.app()?.options,
              let id = config.clientID,
              config.bundleID == Bundle.main.bundleIdentifier else {
            warning = "Настройки Google не совпадают с Bundle ID. При подписи сохраните pw.idrug.connections."
            return
        }
        guard let controller = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController else {
            warning = "Не удалось открыть окно Google. Повторите вход."
            return
        }
        var presenter = controller
        while let next = presenter.presentedViewController { presenter = next }

        run {
            let google = GIDSignIn.sharedInstance
            google.configuration = GIDConfiguration(clientID: id)
            let result: GIDSignInResult
            do {
                result = try await google.signIn(withPresenting: presenter)
            } catch {
                if (error as NSError).code == -5 { return }
                throw ApiError.networkError("Google · ошибка входа \((error as NSError).code)")
            }
            guard let token = result.user.idToken?.tokenString else {
                throw ApiError.invalidResponse
            }
            let credential = GoogleAuthProvider.credential(
                withIDToken: token,
                accessToken: result.user.accessToken.tokenString
            )
            do {
                let session = try await Auth.auth().signIn(with: credential)
                let firebase = try await session.user.getIDToken(forcingRefresh: true)
                let versionCode = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 7
                let body: [String: Any] = [
                    "idToken": firebase,
                    "redirect": "ios",
                    "platform": "ios",
                    "packageName": config.bundleID,
                    "versionCode": versionCode
                ]
                let data = try await ApiClient.shared.request(
                    path: "/auth/firebase",
                    method: "POST",
                    body: JSONSerialization.data(withJSONObject: body)
                )
                guard let jwt = SessionExchange.token(data) else {
                    throw ApiError.invalidResponse
                }
                try await self.refresh(jwt)
                self.google = true
            } catch {
                if !self.signedIn { self.clearGoogle() }
                if error is ApiError || error is SubscriptionError { throw error }
                throw ApiError.networkError("Firebase · ошибка авторизации \((error as NSError).code)")
            }
        }
    }

    func googleCallback(_ url: URL) -> Bool {
        guard let id = FirebaseApp.app()?.options.clientID,
              url.scheme == id.split(separator: ".").reversed().joined(separator: ".") else { return false }
        return GIDSignIn.sharedInstance.handle(url)
    }

    func clearGoogle() {
        if FirebaseApp.app() != nil {
            GIDSignIn.sharedInstance.signOut()
            try? Auth.auth().signOut()
        }
    }
}
