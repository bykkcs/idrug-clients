# Соответствие Android

| Эталон | Сценарий | iOS | Проверка |
|---|---|---|---|
| ConnectionScreen.kt | Список, выбор, избранное, статус, счётчики | SwiftUI и NETunnelProviderManager | Нужен iPhone |
| XrayConfigurationBuilder.kt, XrayTunnelCore.kt | Передача IP | Встроенная библиотека Xray, несколько выходов, Smart и балансировка | Нужен стенд |
| IDrugExpressiveTheme.kt | Светлая и тёмная темы | Зелёная палитра, сетка из двух столбцов, нативная панель Liquid Glass | Нужна визуальная сверка |
| NativeGoogleAuth.kt | Вход | Google Sign-In и Firebase, резервный вход Safari | Не проверено |
| AccountRepository.kt | Подписка, устройства, продление | API iDRUG | Нужен тестовый аккаунт |
| RoutingScreen.kt | Исключения и правила | Правила Xray по доменам, без per-app | Не проверено |
| SettingsScreen.kt | DNS, оформление | Системная тема, DNS сервера | Не проверено |
| XrayShareLink.kt | Ссылки и подписки | Swift, WireGuard и AmneziaWG, совместимые узлы Clash и sing-box | XCTest |
