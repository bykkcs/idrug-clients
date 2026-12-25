import Foundation

extension Client {
    func userMessage(_ error: Error) -> String {
        switch error {
        case let api as ApiError:
            switch api {
            case .networkError(let message):
                // HWID and subscription guidance are local strings, unrelated to the raw HTTP response.
                if SubscriptionIdentity.messages.contains(message) || Self.localMessages.contains(message) {
                    return message
                }
                return String(localized: "Не удалось выполнить запрос. Проверьте подключение и повторите попытку.")
            case .serverError(let code):
                return String(localized: "Сервер вернул ошибку HTTP \(code.formatted(.number.grouping(.never))).")
            default:
                return NSLocalizedString(api.localizedDescription, comment: "Account or request error")
            }
        case SubscriptionEditError.duplicate:
            return String(localized: "Эта ссылка уже добавлена.")
        case SubscriptionEditError.stale:
            return String(localized: "Список изменился. Повторите действие.")
        case SubscriptionEditError.invalid:
            return String(localized: "Проверьте название или ссылку подписки.")
        case let subscription as SubscriptionError:
            return NSLocalizedString(subscription.localizedDescription, comment: "Subscription error")
        default:
            return String(localized: "Не удалось выполнить операцию. Повторите попытку.")
        }
    }

    private static let localMessages: Set<String> = [
        String(localized: "Не удалось получить доступ к HWID. Разблокируйте iPhone и повторите попытку."),
        String(localized: "Привязка Google не подтверждена. Проверьте профиль."),
        String(localized: "На iPhone осталась подписка предыдущего аккаунта. Выйдите из него в профиле и повторите вход."),
        String(localized: "Не удалось войти через Google. Проверьте подключение и повторите вход."),
        String(localized: "Не удалось прочитать сохранённые профили"),
        String(localized: "Сначала проверьте состояние VPN и отключитесь."),
        String(localized: "iOS не удалила профиль VPN. Проверьте настройки и повторите попытку."),
        String(localized: "В аккаунте нет доступной ссылки подписки."),
        String(localized: "Для обновления подписки отключите VPN."),
        String(localized: "Подписка закончилась. Продлите её в профиле и обновите подписку. Сохранённые локации не изменены."),
        String(localized: "Дождитесь завершения операции VPN.")
    ]
}
