import AuthenticationServices
import UIKit

extension Client {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? UIWindow()
    }

    func login(safari: Bool = false) {
        guard !busy, !loginActive else { return }
        let flow = Loopback()
        loginActive = true
        loginFlow = flow
        flow.onFinish = { [weak self, weak flow] jwt in
            guard let self, let flow, self.loginFlow === flow else { return }
            self.cancelLogin()
            guard let jwt else {
                self.warning = String(localized: "Время входа истекло или возврат отменён. Повторите вход.")
                return
            }
            self.run { try await self.refresh(jwt) }
        }
        do {
            try flow.start { [weak self, weak flow] url in
                guard let self, let flow, self.loginFlow === flow else { return }
                if safari {
                    self.safariURL = url
                    return
                }
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "idrug") { [weak self, weak flow] callback, _ in
                    Task { @MainActor in
                        guard let self, let flow, self.loginFlow === flow else { return }
                        if let callback { flow.open(callback) }
                        if self.loginActive {
                            self.cancelLogin()
                            if callback != nil {
                                self.warning = String(localized: "Не удалось подтвердить возврат от iDrug.")
                            }
                        }
                    }
                }
                session.prefersEphemeralWebBrowserSession = false
                session.presentationContextProvider = self
                self.auth = session
                if !session.start() {
                    self.auth = nil
                    self.safariURL = url
                }
            }
        } catch {
            cancelLogin()
            warning = String(localized: "Не удалось подготовить вход в приложение.")
        }
    }

    func handleURL(_ url: URL) { loginFlow?.open(url) }

    func cancelLogin() {
        loginFlow?.cancel()
        loginFlow = nil
        auth?.cancel()
        auth = nil
        loginActive = false
        safariURL = nil
    }
}
