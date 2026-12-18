# Соответствие функциональности и гайдлайнам Apple HIG

| Область | Реализация iOS 1.0.0 | Статус проверки |
|---|---|---|
| Дизайн и навигация | Нативный Apple HIG + iOS 26 Liquid Glass (`GlassEffectContainer`, `.glassEffect`, `.glassProminent`, семантические цвета Apple, авто-тема) | SwiftUI + UI тесты |
| Главный экран VPN | Интерактивная сфера Liquid Glass, капсула живой телеметрии, переключение сервера в 1 касание без ручного отключения, параллельный замер задержки | Нужна приёмка на iPhone |
| Smart-профили (`🧠`) и Direct (`🍏`) | Поддержка `idrug-full-profiles` v1, перехват DNS порт 53 (`idrug-dns-out`), route-only TLS/HTTP/QUIC sniffing, лимит `observatory >= 180s`, замер памяти PacketTunnel | Go тест памяти + XCTest |
| WireGuard и AmneziaWG | Поддержка, защита от IPv6 blackhole для IPv4-туннелей, обновление сокета `BindUpdate` при смене Wi-Fi ↔ LTE | XCTest + нужен стенд |
| Авторизация | Google Sign-In + Firebase Auth (с автообновлением токена при 401), браузерный вход через `ASWebAuthenticationSession` (`idrug://auth` и loopback) | XCTest контрактов |
| Аккаунт и тариф | Статус подписки, управление устройствами, реферальная программа, промокоды и продление | Нужен тестовый аккаунт |
| Хранение и системный VPN | AES-GCM + LZFSE в `Application Support` (миграция из Keychain), запуск из Настроек iOS через `providerConfiguration`, `PrivacyInfo.xcprivacy` | Проверено архитектурно |
| Поддержка | Чат в стиле Apple Сообщений с панелью ввода Liquid Glass, гостевая сессия и авторизованный режим | XCTest форматов ответа |
| Маршруты сайтов | Правила профиля, прямые домены и принудительный VPN для Xray. Выбора приложений нет | Требуется проверка выходов на устройстве |
| Live Activity | Таймер VPN на экране блокировки и в Dynamic Island | Нужен iPhone |
| Импорт QR | Распознавание одной фотографии через Vision, подтверждение перед импортом | Нужна проверка на устройстве |
