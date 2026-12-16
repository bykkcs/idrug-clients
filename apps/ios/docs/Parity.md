# Соответствие Android

| Эталон | Сценарий | iOS | Проверка |
|---|---|---|---|
| ConnectionScreen.kt | Список, выбор, избранное, статус, счётчики | SwiftUI и NETunnelProviderManager | Нужен iPhone |
| XrayConfigurationBuilder.kt, XrayTunnelCore.kt | Передача IP | Xray с одним выходом Direct, туннель IPv4 и IPv6 | Нужен стенд |
| IDrugExpressiveTheme.kt | Светлая и тёмная темы | Системный список или сетка, зелёный акцент и Liquid Glass в iOS 26 | Нужна визуальная сверка |
| NativeGoogleAuth.kt | Вход | Google Sign-In и Firebase, резервный вход Safari | Не проверено |
| AccountRepository.kt | Подписка, устройства, продление | API iDRUG | Нужен тестовый аккаунт |
| RoutingScreen.kt | Исключения и правила | В Beta 2 удалены. Подключение одно для всех приложений | XCTest для фильтра импорта |
| SettingsScreen.kt | DNS, оформление | Системная тема, DNS сервера | Не проверено |
| XrayShareLink.kt | Ссылки и подписки | Swift, WireGuard и AmneziaWG, совместимые узлы Clash и sing-box | XCTest |
| SupportRepository.kt | Переписка | Чат из каждой вкладки, гостевая сессия или аккаунт | XCTest для форматов ответа, живая доставка требует проверки |
