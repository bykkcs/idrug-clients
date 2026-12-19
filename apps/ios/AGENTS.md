# iDrug Connections для iOS

Сначала прочитайте [правила Design Kit](../../docs/VPN-Design-Kit/AGENTS.md), [руководство](../../docs/VPN-Design-Kit/IOS_DESIGN_GUIDE.md), [приёмку](../../docs/VPN-Design-Kit/IMPLEMENTATION_CHECKLIST.md) и [контракт проекта](docs/LIQUID_GLASS_SPEC.md). Пример из Examples остаётся за пределами целей сборки.

- Сверяйте ветку и незавершённые правки. Источник целей и схемы — project.yml. Параметры внешней сборки находятся в ../../codemagic.yaml. Проверяйте символы SDK и версию ОС отдельно. Сохраняйте доступность приложения с iOS 16, LiveVPN с 16.1.
- Системные TabView, NavigationStack, List, Form и toolbar отвечают за навигацию. Стекло применяйте к управлению на iOS 26+. Сохраняйте системные альтернативы и читаемость с настройками доступности. Проверяйте переносы, VoiceOver и размеры касания от 44 pt.
- Источник состояния — Client и соединение NetworkExtension. Различайте загрузку, отсутствие конфигурации, ошибки и подтверждённое подключение. Не подменяйте активный сервер выбранным. Повторно сверяйте статус при возврате в приложение.
- Размещайте экраны в App/Features, общее оформление в App/DesignSystem, сценарии в App/Application, переносимые правила в App/Domain, сетевые и системные адаптеры в App/Infrastructure. Файлы Profile.swift, Direct.swift и Contracts.swift в App явно перечислены в ios-portable.yml. Подробности и замеры в [описании архитектуры](../../docs/ios-redesign/ARCHITECTURE_2026-12-20.md).
- Проверяйте все подкаталоги App. В Linux локально запускайте python3 Scripts/check-architecture.py, python3 Scripts/check-native-ui.py и bash Scripts/test-portable.sh. Синтаксический разбор не проверяет типы Apple SDK.
- Не добавляйте UI в PacketTunnel. В задачах дизайна сохраняйте Core, маршрутизацию, подпись, авторизацию, политику HWID и оплату. Учитывайте память расширения отдельно от приложения. В отчётах и тестовых данных исключите секреты.
- Проверьте Scripts/check-native-ui.py, Swift parse и применимые тесты. Для устройства используйте [матрицу](../../docs/VPN-Design-Kit/QA.csv). Отделяйте статические результаты от проверки на iPhone. Публикация и CI требуют команды владельца.
