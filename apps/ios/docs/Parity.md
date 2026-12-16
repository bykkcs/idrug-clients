# Соответствие Android

| Эталон | Сценарий | iOS | Проверка |
|---|---|---|---|
| ConnectionScreen.kt | Список, выбор, избранное, статус, счётчики | SwiftUI и NETunnelProviderManager | Нужен iPhone |
| XrayConfigurationBuilder.kt, XrayTunnelCore.kt | Передача IP | Встроенная библиотека Xray, один выход, без Smart | Нужен стенд |
| IDrugExpressiveTheme.kt | Светлая и тёмная темы | Зелёная палитра, сетка из двух столбцов, нативная панель Liquid Glass | Нужна визуальная сверка |
| NativeGoogleAuth.kt | Вход | Возврат по loopback и idrug, веб-вход Google | Не проверено |
| AccountRepository.kt | Подписка, устройства, продление | API iDRUG | Нужен тестовый аккаунт |
| RoutingScreen.kt | Исключения и правила | Полный туннель, per-app нет | Не проверено |
| SettingsScreen.kt | DNS, оформление | Системная тема, DNS сервера | Не проверено |
| XrayShareLink.kt | Ссылки и подписки | Общие Swift парсеры, без AWG и Clash | XCTest |
